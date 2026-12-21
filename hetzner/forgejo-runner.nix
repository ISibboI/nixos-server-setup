# Forgejo Actions runner for forgejo.<domain>: Linux jobs in Docker containers.
#
# - Up to 2 jobs at a time, each limited to 3 cores and 8 GiB.
# - Jobs run in the "ci" Docker network: internet access, but no connection
#   to the apps network or other containers, and from the host only the
#   ports that are open to the internet anyway, plus the cache proxy.
# - All job containers live in ci.slice, which has a low CPU weight: when the
#   server is busy, CI gets what the services and other work leave over.
# - Jobs get no Docker socket (docker_host "-") and no privileged mode.
# - The runner's cache server (actions/cache, rust-cache) is on.
# - All jobs run in one local image, tktie-ci, built from ci-image/Dockerfile:
#   node:22-bookworm plus what our jobs need. It is rebuilt when the
#   Dockerfile changes (on switch) and weekly with a fresh base image.
#
# Registration uses a shared secret, no clicking in the web UI:
# forgejo-runner-secret.service generates it once, registers it with Forgejo
# (idempotent, every boot) and the runner reads it as its token. The runner's
# UUID is derived from the secret's first 16 characters, which are therefore
# fixed here; only the remaining 24 are random and secret.
{ config, pkgs, lib, ... }:

let
  docker = "${config.virtualisation.docker.package}/bin/docker";
  forgejo = config.services.forgejo;

  # First 16 characters of the shared secret (not secret) and the UUID the
  # runner derives from them: the 16 ASCII characters taken as UUID bytes.
  secretPrefix = "1dcf338dd741e618";
  runnerUuid = "31646366-3333-3864-6437-343165363138";
  secretDir = "/var/lib/forgejo-runner-secret";

  network = {
    name = "ci";
    bridge = "br-ci";
    subnet = "172.31.0.0/24";
    gateway = "172.31.0.1";
  };
  cacheProxyPort = 4011;

  ciImage = "tktie-ci:latest";
  # Builds the job image from the Dockerfile (pulling the newest base image)
  # and removes the versions it replaced.
  buildCiImage = pkgs.writeShellScript "build-ci-image" ''
    set -euo pipefail
    ${docker} build --pull -t ${ciImage} ${./ci-image}
    ${docker} image prune -f --filter label=de.tktie.ci-image=true
  '';
  buildServiceConfig = {
    Type = "oneshot";
    ExecStart = buildCiImage;
    Nice = 10;
    IOSchedulingClass = "idle";
  };
in {
  services.forgejo-runner.instances.tktie = {
    enable = true;
    # Podman is enabled on this host for other things; jobs use Docker only.
    runtimes.podman = false;
    settings = {
      server.connections.default = {
        url = "https://forgejo.${config.networking.domain}/";
        uuid = runnerUuid;
      };
      runner = {
        capacity = 2;
        labels = [
          "ubuntu-latest:docker://${ciImage}"
          "debian-latest:docker://${ciImage}"
        ];
      };
      container = {
        network = network.name;
        privileged = false;
        docker_host = "-";
        valid_volumes = [ ];
        # The job image only exists locally; never try to pull it.
        force_pull = false;
        # Swap counts against --memory-swap, so 8g/8g means no swap on top.
        options = "--cpus=3 --memory=8g --memory-swap=8g --cgroup-parent=ci.slice";
      };
      cache = {
        enabled = true;
        # Jobs talk to the cache proxy at the CI network's gateway. Proxy and
        # cache server (random port) listen on all interfaces; the firewall
        # only lets the proxy port through, and only from the CI bridge.
        host = network.gateway;
        proxy_port = cacheProxyPort;
      };
    };
    secrets.server.connections.default.token_url = "${secretDir}/secret";
  };

  systemd.services = {
    forgejo-runner-secret = {
      description = "Shared secret for the Forgejo runner, registered with Forgejo";
      after = [ "forgejo.service" ];
      requires = [ "forgejo.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        install -d -m 0750 -o root -g ${forgejo.group} ${secretDir}
        if [ ! -s ${secretDir}/secret ]; then
          printf '%s%s' ${secretPrefix} "$(${pkgs.openssl}/bin/openssl rand -hex 12)" > ${secretDir}/secret.new
          mv ${secretDir}/secret.new ${secretDir}/secret
        fi
        chgrp ${forgejo.group} ${secretDir}/secret
        chmod 0640 ${secretDir}/secret
        # Idempotent: creates or updates the global runner "tktie".
        ${pkgs.util-linux}/bin/runuser -u ${forgejo.user} -- \
          ${lib.getExe forgejo.package} --work-path ${forgejo.stateDir} \
          forgejo-cli actions register --name tktie --secret-file ${secretDir}/secret
      '';
    };

    forgejo-runner-tktie = {
      after = [ "forgejo-runner-secret.service" "docker-ci-network.service" "ci-image.service" ];
      requires = [ "forgejo-runner-secret.service" "docker-ci-network.service" ];
      # Wants, not Requires: rebuilding the image must not restart the runner.
      wants = [ "ci-image.service" ];
    };

    # Builds the job image at boot and again whenever the Dockerfile changes.
    ci-image = {
      description = "Build the Forgejo Actions job image";
      after = [ "docker.service" "network-online.target" ];
      requires = [ "docker.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [ ./ci-image ];
      serviceConfig = buildServiceConfig // { RemainAfterExit = true; };
    };

    # Weekly rebuild with a fresh base image and packages. A separate unit,
    # because the timer can't re-run ci-image while it stays active.
    ci-image-update = {
      description = "Weekly rebuild of the Forgejo Actions job image";
      after = [ "docker.service" "network-online.target" ];
      requires = [ "docker.service" ];
      wants = [ "network-online.target" ];
      serviceConfig = buildServiceConfig;
    };

    docker-ci-network = {
      description = "Docker network for Forgejo Actions jobs";
      after = [ "docker.service" ];
      requires = [ "docker.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${docker} network inspect ${network.name} >/dev/null 2>&1 || \
          ${docker} network create --driver bridge \
            --subnet ${network.subnet} --gateway ${network.gateway} \
            -o com.docker.network.bridge.name=${network.bridge} \
            ${network.name}
      '';
    };
  };

  # Sunday morning, after the nightly backups.
  systemd.timers.ci-image-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sun 04:00";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  # Low CPU weight (default 100) and a memory ceiling for all jobs together.
  systemd.slices.ci = {
    description = "Forgejo Actions job containers";
    sliceConfig = {
      CPUWeight = 20;
      MemoryMax = "17G";
    };
  };

  # Jobs reach the cache proxy on the gateway; nothing else is opened.
  networking.firewall.interfaces.${network.bridge}.allowedTCPPorts = [ cacheProxyPort ];
}
