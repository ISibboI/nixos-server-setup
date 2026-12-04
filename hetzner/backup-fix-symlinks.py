"""Make links in an rsynced daily backup portable before publishing it."""
import argparse
import ctypes
import errno
import os
import shutil
import stat
import subprocess
import tempfile
from collections import Counter
from pathlib import Path

MAX_BYTES = 1 << 30
MAX_ENTRIES = 10_000
BLOCKED = {Path(p) for p in ("/", "/nix", "/nix/store", "/home", "/backup",
                              "/proc", "/dev", "/sys", "/run")}


class Guard(Exception):
    pass


def exchange(a, b):
    # Linux renameat2 can swap a populated directory with a symlink atomically.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renameat2(-100, os.fsencode(a), -100, os.fsencode(b), 2):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))


def same_contents(a, b):
    with a.open("rb") as left, b.open("rb") as right:
        while True:
            block = left.read(131072)
            if block != right.read(131072):
                return False
            if not block:
                return True


def fail(exc):
    raise exc


class Backup:
    def __init__(self, work, previous, sources, dry):
        self.work = work.resolve(strict=True)
        self.previous = previous
        self.sources = sources
        self.dry = dry
        self.counts = Counter()

    def mapped(self, source):
        for root, name in self.sources:
            if source.is_relative_to(root):
                rel = source.relative_to(root)
                path = self.work / name / rel
                if "_nobackup" not in rel.parts and os.path.lexists(path):
                    return path
        return None

    def process(self, dest, live, logical, budget=None, parents=frozenset()):
        text = os.readlink(live if budget is not None else dest)
        try:
            target = Path(os.path.realpath(live.parent / text, strict=True))
        except OSError as exc:
            if exc.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP, errno.EACCES):
                raise
            self.record("dangling_kept", logical)
            return
        mapped = self.mapped(target)
        if mapped is not None:
            relative = os.path.relpath(mapped, logical.parent)
            if text == relative or (
                    not os.path.isabs(text)
                    and (logical.parent / text).resolve() == mapped
                    and os.path.normpath(logical.parent / text) == str(mapped)):
                self.counts["kept"] += 1
            else:
                if not self.dry:
                    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                        link = Path(tmp) / "link"
                        link.symlink_to(relative)
                        os.replace(link, dest)
                self.record("rewritten_relative", logical)
            return
        info = target.stat()
        if stat.S_ISDIR(info.st_mode):
            if budget is None:
                budget = [0, 0]
            if target in parents or target in BLOCKED or self.work.is_relative_to(target):
                raise Guard(f"directory cycle or protected root {target}")
            if self.dry:
                self.directory(target, None, logical, budget, parents)
            else:
                with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                    tree = Path(tmp) / "tree"
                    self.directory(target, tree, logical, budget, parents)
                    exchange(tree, dest)
            self.record("copied_dir", logical)
        elif stat.S_ISREG(info.st_mode):
            self.file(target, dest, logical, info, budget)
        else:
            raise Guard("special file")

    def record(self, action, logical):
        self.counts[action] += 1
        if self.dry or action == "dangling_kept":
            print(f"{action} {logical!s}")

    def directory(self, source, dest, logical, budget, parents):
        parents = parents | {source}
        if dest is not None:
            dest.mkdir()
        for child in source.iterdir():
            budget[0] += 1
            if budget[0] > MAX_ENTRIES:
                raise Guard("directory entry limit")
            path = dest / child.name if dest is not None else None
            final = logical / child.name
            mode = child.lstat().st_mode
            if stat.S_ISLNK(mode):
                if path is not None:
                    path.symlink_to(os.readlink(child))
                self.process(path, child, final, budget, parents)
            elif stat.S_ISDIR(mode):
                self.directory(child, path, final, budget, parents)
            elif stat.S_ISREG(mode):
                self.file(child, path, final, child.stat(), budget)
            else:
                raise Guard("directory contains special file")
        if dest is not None:
            shutil.chown(dest, source.stat().st_uid, source.stat().st_gid)
            shutil.copystat(source, dest)

    def file(self, source, dest, logical, info, budget):
        if budget is not None:
            budget[1] += info.st_size
            if budget[1] > MAX_BYTES:
                raise Guard("directory byte limit")
        prior = None
        if self.previous:
            candidate = self.previous / logical.relative_to(self.work)
            # A previous directory may itself have been a dangling/external link.
            if Path(os.path.realpath(candidate.parent)) == candidate.parent:
                try:
                    old = candidate.lstat()
                except (FileNotFoundError, NotADirectoryError):
                    pass
                else:
                    if (stat.S_ISREG(old.st_mode) and not os.path.samestat(old, info)
                            and (old.st_mode, old.st_uid, old.st_gid, old.st_mtime_ns, old.st_size)
                            == (info.st_mode, info.st_uid, info.st_gid, info.st_mtime_ns, info.st_size)
                            and same_contents(source, candidate)):
                        prior = candidate
        if not self.dry:
            with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                new = Path(tmp) / "file"
                if prior:
                    os.link(prior, new, follow_symlinks=False)
                else:
                    subprocess.run(["cp", "--reflink=auto", "--preserve=all", "--",
                                    source, new], check=True)
                os.replace(new, dest)
        self.record("prev_hardlinked" if prior else "copied_file", logical)

    def run(self):
        for root, name in self.sources:
            base = self.work / name
            if base.is_symlink() or not base.is_dir():
                raise ValueError(f"Invalid backup target {base}")
            for folder, dirs, files in os.walk(base, onerror=fail):
                for entry in dirs + files:
                    path = Path(folder) / entry
                    if not path.is_symlink():
                        continue
                    if entry in dirs:
                        dirs.remove(entry)
                    before = self.counts.copy()
                    try:
                        self.process(path, root / path.relative_to(base), path)
                    except (OSError, Guard, subprocess.CalledProcessError) as exc:
                        self.counts = before
                        action = "guard_skipped" if isinstance(exc, Guard) else "errors"
                        self.counts[action] += 1
                        print(f"WARNING {path}: {exc}")
        print("Symlinks:", " ".join(f"{key}={self.counts[key]}" for key in
              "kept rewritten_relative copied_file copied_dir prev_hardlinked dangling_kept guard_skipped errors".split()))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--dry-run", action="store_true")
    cli.add_argument("work", type=Path)
    cli.add_argument("previous")
    cli.add_argument("sources", nargs="+", metavar="SOURCE:NAME")
    args = cli.parse_args()
    roots = [(Path(root).resolve(strict=True), name)
             for root, name in (item.rsplit(":", 1) for item in args.sources)]
    previous = Path(args.previous).resolve(strict=True) if args.previous else None
    if previous and not (previous / ".independent").is_file():
        cli.error("previous backup lacks its independence marker")
    Backup(args.work, previous, sorted(roots, key=lambda x: -len(x[0].parts)), args.dry_run).run()
