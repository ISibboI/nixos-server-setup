"""Decides when the server's Forgejo Actions runner may fetch a job.

See ../ci-gate.nix. Reads Forgejo's database and never writes to it. Written for
Forgejo 15 (routers/api/actions/runner/runner.go, models/actions/task.go).
"""
import gzip
import http.client
import json
import logging
import os
import select
import socket
import socketserver
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler

log = logging.getLogger("ci-gate")


# --- Protobuf, just enough for four small messages ---------------------------

def varint(n):
    out = bytearray()
    while n > 0x7F:
        out.append(n & 0x7F | 0x80)
        n >>= 7
    out.append(n)
    return bytes(out)


def read_varint(buf, pos):
    result = shift = 0
    while True:
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, pos
        shift += 7


def fields(buf):
    """Yields (field number, value) of a message; skips fixed-width fields."""
    pos = 0
    while pos < len(buf):
        key, pos = read_varint(buf, pos)
        wire = key & 7
        if wire == 0:
            value, pos = read_varint(buf, pos)
        elif wire == 2:
            size, pos = read_varint(buf, pos)
            if pos + size > len(buf):
                raise ValueError("truncated message")
            value, pos = buf[pos:pos + size], pos + size
        elif wire in (1, 5):
            pos += 8 if wire == 1 else 4
            continue
        else:
            raise ValueError(f"unexpected wire type {wire}")
        yield key >> 3, value


def single_task_request(handle):
    """FetchSingleTaskRequest{tasks_version: 0, handle}"""
    raw = handle.encode()
    return b"\x12" + varint(len(raw)) + raw


def to_fetch_task_response(body):
    """FetchSingleTaskResponse -> (FetchTaskResponse, task id or None).

    The tasks version is left out on purpose: the runner would remember it and
    not ask again for jobs that the gate held back.
    """
    task = next((v for k, v in fields(body) if k == 2 and isinstance(v, bytes)), None)
    if task is None:
        return b"", None
    task_id = next((v for k, v in fields(task) if k == 1), None)
    return b"\x0a" + varint(len(task)) + task, task_id


# --- Database ----------------------------------------------------------------

class Database:
    """One read-only connection, reopened after errors."""

    def __init__(self, dsn):
        self.dsn = dsn
        self.conn = None

    def transaction(self, work):
        import psycopg
        for attempt in (1, 2):
            try:
                if self.conn is None or self.conn.closed:
                    self.conn = psycopg.connect(self.dsn, connect_timeout=5, client_encoding="utf8")
                    self.conn.execute("SET default_transaction_read_only = on")
                    self.conn.execute("SET statement_timeout = '5s'")
                    self.conn.commit()
                with self.conn.transaction():
                    return work(self.conn)
            except psycopg.OperationalError:
                if self.conn is not None:
                    self.conn.close()
                self.conn = None
                if attempt == 2:
                    raise


# Status 5 is waiting, 6 running, 7 blocked (models/actions/status.go).
# A job that waits for an older run of its concurrency group can't be fetched
# by anybody (getConcurrencyCondition in models/actions/task.go).
WAITING_JOBS = """
SELECT j.id, j.repo_id, j.runs_on, j.handle
FROM action_run_job j JOIN action_run r ON r.id = j.run_id
WHERE j.status = 5 AND j.task_id = 0
  AND (coalesce(r.concurrency_group, '') = '' OR coalesce(r.concurrency_type, 0) <> 1
    OR NOT EXISTS (
      SELECT 1 FROM action_run o
      WHERE o.id <> r.id AND o.repo_id = r.repo_id
        AND o.concurrency_group = r.concurrency_group
        AND (o.status = 6 OR o.status IN (5, 7) AND o."index" < r."index")))
ORDER BY j.updated, j.id
"""


class Runner:
    def __init__(self, row):
        self.id, self.repo_id, self.owner_id, labels, self.last_online = row
        self.labels = set(json.loads(labels or "[]"))

    def can_run(self, job):
        runs_on = set(job["runs_on"])
        return bool(runs_on) and runs_on <= self.labels \
            and self.repo_id in (0, job["repo_id"])


def read_state(conn, server_uuid, desktop_uuid, now):
    """What the gate needs to know, in one snapshot."""
    def runner(runner_uuid):
        row = conn.execute(
            "SELECT id, coalesce(repo_id, 0), coalesce(owner_id, 0), agent_labels, last_online"
            " FROM action_runner WHERE uuid = %s AND coalesce(deleted, 0) = 0",
            (runner_uuid,)).fetchone()
        return Runner(row) if row else None

    state = {"server": runner(server_uuid), "desktop": runner(desktop_uuid), "jobs": [],
             "desktop_busy": 0, "desktop_last_task": 0}
    state["jobs"] = [
        {"id": i, "repo_id": repo, "runs_on": json.loads(runs_on or "null") or [], "handle": handle}
        for i, repo, runs_on, handle in conn.execute(WAITING_JOBS)]
    if state["desktop"]:
        # Lost jobs stay "running" for a while; they don't fill a slot.
        busy, last = conn.execute(
            "SELECT count(*) FILTER (WHERE status = 6 AND updated > %s), coalesce(max(id), 0)"
            " FROM action_task WHERE runner_id = %s",
            (now - 60, state["desktop"].id)).fetchone()
        state["desktop_busy"], state["desktop_last_task"] = busy, last
    return state


# --- Decision ----------------------------------------------------------------

OPEN, CLOSED, NEED_CORES = "open", "closed", "need cores"


class Policy:
    """Desktop first. decide() returns (decision, job, reason)."""

    def __init__(self, desktop_capacity, offline_after, stall_after):
        self.desktop_capacity = desktop_capacity
        self.offline_after = offline_after
        self.stall_after = stall_after
        self.stall_since = None     # a job waits although the desktop has a free slot
        self.stalled_at_task = None  # the desktop doesn't fetch; its newest task then

    def decide(self, state, now):
        server, desktop = state["server"], state["desktop"]
        if desktop is None or now - desktop.last_online > self.offline_after:
            self.stall_since = self.stalled_at_task = None
            return OPEN, None, "desktop offline or paused"
        jobs = [j for j in state["jobs"] if server and server.can_run(j)]
        if not jobs:
            self.stall_since = None
            return CLOSED, None, "no job waiting"
        for job in jobs:
            if not desktop.can_run(job):
                return OPEN, None, "a waiting job can't run on the desktop"

        if self.stalled_at_task is not None:
            if state["desktop_last_task"] == self.stalled_at_task:
                return OPEN, None, "desktop online, but not fetching (pausing?)"
            self.stalled_at_task = None

        if state["desktop_busy"] >= self.desktop_capacity:
            self.stall_since = None
            return NEED_CORES, jobs[0], "desktop full"

        key = state["desktop_last_task"]
        if self.stall_since is None or self.stall_since[1] != key:
            self.stall_since = (now, key)
        elif now - self.stall_since[0] >= self.stall_after:
            self.stalled_at_task, self.stall_since = key, None
            return OPEN, None, "desktop online, but not fetching (pausing?)"
        return CLOSED, None, "desktop has a free slot"


# --- Core reservations in the agents' ledger ---------------------------------

class Reservation:
    """Cores in the ledger of the agents' container, held by a process in it.

    `cores run` starts its command in the background, where stdin is /dev/null,
    so the pipe is passed as fd 3. When this process ends or dies, the pipe
    closes, `cat` ends and `cores` gives the cores back.
    """

    def __init__(self, docker, container, user, cores, name):
        inner = "echo reserved; exec cat <&3 >/dev/null"
        self.proc = subprocess.Popen(
            [docker, "exec", "-i", "-u", user, container, "bash", "-c",
             f'exec 3<&0; exec cores run {cores} --name "$0" -- bash -c {json.dumps(inner)}', name],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

    def wait(self, timeout):
        ready, _, _ = select.select([self.proc.stdout], [], [], timeout)
        return bool(ready) and self.proc.stdout.readline().strip() == b"reserved"

    def alive(self):
        return self.proc.poll() is None

    def release(self):
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        # If it still waited for cores, it ends as soon as it gets them.
        threading.Thread(target=self.proc.wait, daemon=True).start()


class Ledger:
    def __init__(self, docker, container, user, cores):
        self.docker, self.container, self.user, self.cores = docker, container, user, cores

    def free(self):
        try:
            out = subprocess.run(
                [self.docker, "exec", "-u", self.user, self.container, "cores", "free"],
                capture_output=True, timeout=8, check=True).stdout
            return int(out)
        except (subprocess.SubprocessError, OSError, ValueError) as err:
            log.warning("can't read the core ledger: %s", err)
            return 0

    def start(self, name):
        return Reservation(self.docker, self.container, self.user, self.cores, name)

    def try_reserve(self, name):
        if self.free() < self.cores:
            return None
        reservation = self.start(name)
        if reservation.wait(4):
            return reservation
        reservation.release()
        return None


# --- Gate: an HTTP server behind nginx, for FetchTask of the server's runner --

class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("localhost", timeout=timeout)
        self.unix_path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.unix_path)


SERVICE = "/api/actions/runner.v1.RunnerService/"
HOP_HEADERS = {"connection", "keep-alive", "transfer-encoding", "content-length", "te",
               "trailer", "upgrade", "proxy-connection"}


def call_forgejo(sock_path, method, headers, body, plain):
    """POSTs to the runner API. plain: ask for an uncompressed answer."""
    skip = HOP_HEADERS | ({"accept-encoding", "content-encoding"} if plain else set())
    out = {k: v for k, v in headers.items() if k.lower() not in skip}
    if plain:
        out["Accept-Encoding"] = "identity"
    conn = UnixHTTPConnection(sock_path, timeout=25)
    try:
        conn.request("POST", SERVICE + method, body=body, headers=out)
        resp = conn.getresponse()
        data = resp.read()
        if plain and resp.getheader("Content-Encoding") == "gzip":
            data = gzip.decompress(data)
        kept = [(k, v) for k, v in resp.getheaders() if k.lower() not in HOP_HEADERS
                and not (plain and k.lower() == "content-encoding")]
        return resp.status, kept, data
    finally:
        conn.close()


class Gate:
    def __init__(self, cfg, db, ledger, state_file):
        self.cfg, self.db, self.ledger = cfg, db, ledger
        self.policy = Policy(cfg["desktop_capacity"], cfg["offline_after"], cfg["stall_after"])
        self.lock = threading.Lock()
        self.held = {}           # task id -> Reservation
        self.state_file = state_file
        self.last_reason = None

    # The held task ids survive a restart of the gate, their reservations don't.
    def save(self):
        tmp = self.state_file + ".new"
        with open(tmp, "w") as f:
            json.dump(sorted(self.held), f)
        os.replace(tmp, self.state_file)

    def restore(self):
        try:
            with open(self.state_file) as f:
                ids = json.load(f)
        except (OSError, ValueError):
            return
        for task_id in ids:
            log.info("task %s: reserving its cores again", task_id)
            self.held[task_id] = self.ledger.start("CI")

    def release_finished(self, db):
        with self.lock:
            if not self.held:
                return
            ids = list(self.held)
        running = {row[0] for row in db.transaction(lambda c: c.execute(
            "SELECT id FROM action_task WHERE id = ANY(%s) AND status = 6", (ids,)).fetchall())}
        with self.lock:
            for task_id in ids:
                if task_id not in running:
                    log.info("task %s finished, cores released", task_id)
                    self.held.pop(task_id).release()
                elif not self.held[task_id].alive():
                    log.warning("task %s: reservation is gone, reserving again", task_id)
                    self.held[task_id] = self.ledger.start("CI")
            self.save()

    def heartbeat(self, headers):
        """Asks for a job that doesn't exist, so Forgejo shows the runner as online."""
        status, _, _ = call_forgejo(self.cfg["forgejo_socket"], "FetchSingleTask", headers,
                                    single_task_request("ci-gate-no-job"), plain=True)
        if status != 200:
            log.warning("heartbeat: HTTP %s", status)

    def fetch(self, headers, body):
        now = time.time()
        state = self.db.transaction(lambda c: read_state(
            c, self.cfg["server_uuid"], self.cfg["desktop_uuid"], now))
        decision, job, reason = self.policy.decide(state, now)
        if reason != self.last_reason:
            log.info("%s: %s", decision, reason)
            self.last_reason = reason
        empty = (200, [("Content-Type", headers.get("Content-Type", "application/proto"))], b"")

        if decision == OPEN:
            return call_forgejo(self.cfg["forgejo_socket"], "FetchTask", headers, body, plain=False)
        if decision == CLOSED:
            self.heartbeat(headers)
            return empty

        reservation = self.ledger.try_reserve("CI")
        if reservation is None:
            self.heartbeat(headers)
            return empty
        task_id = None
        try:
            status, resp_headers, data = call_forgejo(
                self.cfg["forgejo_socket"], "FetchSingleTask", headers,
                single_task_request(job["handle"]), plain=True)
            if status != 200:
                return status, resp_headers, data
            data, task_id = to_fetch_task_response(data)
            if task_id is not None:
                log.info("task %s (job %s): desktop full, %s cores reserved on the server",
                         task_id, job["id"], self.ledger.cores)
                with self.lock:
                    self.held[task_id] = reservation
                    self.save()
            return status, resp_headers, data
        finally:
            if task_id is None:
                reservation.release()


def run_gate(cfg):
    ledger = Ledger(cfg["docker"], cfg["container"], cfg["container_user"], cfg["cores"])
    gate = Gate(cfg, Database(cfg["dsn"]), ledger, os.path.join(os.environ["STATE_DIRECTORY"], "held.json"))
    gate.restore()
    fetch_lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            try:
                if self.path != SERVICE + "FetchTask" \
                        or self.headers.get("X-Runner-Uuid") != cfg["server_uuid"]:
                    status, headers, data = 404, [], b""
                else:
                    with fetch_lock:
                        status, headers, data = gate.fetch(self.headers, body)
            except Exception:
                # nginx then asks Forgejo directly: without the gate, the
                # server's runner fetches as if it were alone.
                log.exception("fetch failed")
                status, headers, data = 503, [], b""
            self.send_response(status)
            for key, value in headers:
                self.send_header(key, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def address_string(self):
            return "nginx"

        def log_message(self, *args):
            pass

    class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
        daemon_threads = True

    def release_loop():
        db = Database(cfg["dsn"])  # its own connection: this is another thread
        while True:
            time.sleep(3)
            try:
                gate.release_finished(db)
            except Exception:
                log.exception("can't check the running tasks")

    path = cfg["listen"]
    if os.path.exists(path):
        os.unlink(path)
    server = Server(path, Handler)
    os.chmod(path, 0o666)
    threading.Thread(target=release_loop, daemon=True).start()
    log.info("gate listens on %s", path)
    server.serve_forever()


def main():
    logging.basicConfig(level=logging.INFO, format="%(message)s", stream=sys.stderr)
    with open(sys.argv[1]) as f:
        run_gate(json.load(f))


if __name__ == "__main__":
    main()
