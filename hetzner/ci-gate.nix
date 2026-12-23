# Second Forgejo Actions runner on Sebastian's desktop: desktop first, server helps.
#
# The desktop's runner ("desktop", up to 3 jobs) only gets jobs of the
# repository voxel-castle-defender. It uses the job image that forgejo-runner.nix
# pushes to the registry. Its setup lives on the desktop, in
# ~/.local/share/forgejo-ci; here is only its registration.
#
# Forgejo has no runner priorities. ci-gate therefore answers the job requests
# (FetchTask) of the server's runner; nginx sends it these, and only these:
# - desktop offline or paused (no request for 30 s, or a job waits for 30 s
#   although the desktop has a free slot): passed on to Forgejo unchanged.
# - desktop online with a free slot: "no job".
# - desktop full: one job, if 3 cores are free in the core ledger of the agents'
#   container; they stay reserved there until the job ends.
# If ci-gate is down or fails, nginx asks Forgejo directly: the server's runner
# then works as if the desktop did not exist.
#
# Jobs that run on the desktop when it crashes are lost: Forgejo sets them to
# failed 10 to 15 minutes later and doesn't restart them. That is rare; use the
# "re-run" button.
{ config, pkgs, lib, ... }:

let
  forgejo = config.services.forgejo;
  secretDir = "/var/lib/forgejo-runner-secret";
  forgejoSocket = "/run/forgejo/forgejo.sock";
  gateSocket = "/run/ci-gate/gate.sock";

  # As in forgejo-runner.nix: the first 16 characters of the secret, which are
  # not secret, and the UUID they give.
  desktopSecretPrefix = "7be0c5a92f4d1836";
  desktopUuid = "37626530-6335-6139-3266-346431383336";
  serverUuid = config.services.forgejo-runner.instances.tktie.settings.server.connections.default.uuid;

  settings = pkgs.writeText "ci-gate.json" (builtins.toJSON {
    dsn = "host=/run/postgresql dbname=${forgejo.database.name} user=${forgejo.database.user}";
    forgejo_socket = forgejoSocket;
    listen = gateSocket;
    server_uuid = serverUuid;
    desktop_uuid = desktopUuid;
    desktop_capacity = 3;
    offline_after = 30; # seconds; the desktop asks for jobs every 2
    stall_after = 30;
    docker = "${config.virtualisation.docker.package}/bin/docker";
    container = "claude-world-simulator-agent";
    container_user = "agent";
    cores = 3; # as in the runner's container options
  });
  python = pkgs.python3.withPackages (ps: [ ps.psycopg ]);
in {
  # Registers the desktop's runner with a generated secret, like the server's.
  # The desktop needs a copy of the file desktop-secret.
  systemd.services.forgejo-runner-desktop-secret = {
    description = "Shared secret for the desktop's Forgejo runner, registered with Forgejo";
    after = [ "forgejo.service" "forgejo-runner-secret.service" ];
    requires = [ "forgejo.service" "forgejo-runner-secret.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      UMask = "0077";
    };
    script = ''
      set -euo pipefail
      file=${secretDir}/desktop-secret
      if [ ! -s $file ]; then
        printf '%s%s' ${desktopSecretPrefix} "$(${pkgs.openssl}/bin/openssl rand -hex 12)" > $file.new
        mv $file.new $file
      fi
      chgrp ${forgejo.group} $file
      chmod 0640 $file
      # Idempotent. The scope limits the runner to this repository.
      ${pkgs.util-linux}/bin/runuser -u ${forgejo.user} -- \
        ${lib.getExe forgejo.package} --work-path ${forgejo.stateDir} \
        forgejo-cli actions register --name desktop --keep-labels \
        --scope sibbo/voxel-castle-defender --secret-file $file
    '';
  };

  systemd.services.ci-gate = {
    description = "Lets the server's Forgejo runner fetch jobs only when the desktop can't";
    after = [ "postgresql.service" "forgejo.service" "docker.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${python}/bin/python3 ${./ci-gate/ci_gate.py} ${settings}";
      User = forgejo.user;
      Group = forgejo.group;
      # For `docker exec` into the agents' container (core ledger).
      SupplementaryGroups = [ "docker" ];
      RuntimeDirectory = "ci-gate";
      StateDirectory = "ci-gate";
      Restart = "always";
      RestartSec = 5;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
    };
  };

  services.nginx = {
    upstreams = {
      ci-fetch-gate.servers."unix:${gateSocket}" = { };
      ci-fetch-forgejo.servers."unix:${forgejoSocket}" = { };
    };
    commonHttpConfig = ''
      map $http_x_runner_uuid $ci_fetch_upstream {
        default ci-fetch-forgejo;
        "${serverUuid}" ci-fetch-gate;
      }
    '';
    virtualHosts."forgejo.${config.networking.domain}".locations = {
      "= /api/actions/runner.v1.RunnerService/FetchTask" = {
        proxyPass = "http://$ci_fetch_upstream";
        extraConfig = ''
          proxy_connect_timeout 3s;
          proxy_read_timeout 40s;
          proxy_intercept_errors on;
          error_page 502 503 504 = @ci-fetch-forgejo;
        '';
      };
      "@ci-fetch-forgejo".proxyPass = "http://ci-fetch-forgejo";
    };
  };
}
