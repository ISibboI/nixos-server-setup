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
# - Jobs run in their own Docker daemon (docker-ci, /run/docker-ci.sock), whose
#   storage is the RAM-cached scratch disk /srv/ci, together with the runner's
#   caches; see ci-disk.nix. The apps' Docker daemon is not involved. The CI
#   daemon manages no firewall rules; the NAT rule for the CI network is here.
# - All jobs run in one local image, tktie-ci, built from ci-image/Dockerfile:
#   node:22-bookworm plus what our jobs need. It is rebuilt when the
#   Dockerfile changes (on switch) and weekly with a fresh base image. Every
#   build is pushed to Forgejo's container registry first and used here only
#   once that worked, so the desktop's runner (ci-gate.nix), which pulls it
#   from there, always has the same image.
#
# Registration uses a shared secret, no clicking in the web UI:
# forgejo-runner-secret.service generates it once, registers it with Forgejo
# (idempotent, every boot) and the runner reads it as its token. The runner's
# UUID is derived from the secret's first 16 characters, which are therefore
# fixed here; only the remaining 24 are random and secret.
{ config, pkgs, lib, ... }:

let
  docker = "${config.virtualisation.docker.package}/bin/docker";
  # The CI Docker daemon from ci-disk.nix.
  dockerHost = "unix:///run/docker-ci.sock";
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
  registry = "forgejo.${config.networking.domain}";
  registryUser = "sibbo";
  registryImage = "${registry}/${registryUser}/${ciImage}";
  # Builds the job image from the Dockerfile (pulling the newest base image),
  # pushes it to the registry and removes the versions it replaced. If the push
  # fails, both runners stay on the old image; a server that has none yet (the
  # scratch disk starts empty) uses the new one anyway.
  buildCiImage = pkgs.writeShellScript "build-ci-image" ''
    set -euo pipefail
    ${docker} build --pull -t ${registryImage} ${./ci-image}

    DOCKER_CONFIG=$(${pkgs.coreutils}/bin/mktemp -d)
    export DOCKER_CONFIG
    trap '${pkgs.coreutils}/bin/rm -rf "$DOCKER_CONFIG"' EXIT
    pushed=0
    if ${docker} login -u ${registryUser} --password-stdin ${registry} \
         < "$CREDENTIALS_DIRECTORY/registry-token" >/dev/null 2>&1 \
       && ${docker} push -q ${registryImage}; then
      pushed=1
    fi
    if [ $pushed = 1 ] || ! ${docker} image inspect ${ciImage} >/dev/null 2>&1; then
      ${docker} tag ${registryImage} ${ciImage}
    fi
    ${docker} image prune -f --filter label=de.tktie.ci-image=true
    if [ $pushed = 0 ]; then echo "could not push the image to ${registry}" >&2; exit 1; fi
  '';
  buildServiceConfig = {
    Type = "oneshot";
    ExecStart = buildCiImage;
    Nice = 10;
    IOSchedulingClass = "idle";
    Environment = "DOCKER_HOST=${dockerHost}";
    LoadCredential = "registry-token:${secretDir}/registry-token";
  };
in {
  services.forgejo-runner.instances.tktie = {
    enable = true;
    # Jobs use the CI Docker daemon (docker-ci), not the apps' Docker or the
    # host's Podman; the service settings for it are below.
    runtimes.podman = false;
    runtimes.docker = false;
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
        # The tests keep files in /dev/shm, and JACK alone fills most of the
        # default 64 MB. Only a limit: it takes RAM for what is stored in it.
        options = "--cpus=3 --memory=8g --memory-swap=8g --shm-size=512m --cgroup-parent=ci.slice";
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
      after = [
        "forgejo-runner-secret.service" "docker-ci.service"
        "docker-ci-network.service" "ci-image.service"
      ];
      requires = [ "forgejo-runner-secret.service" "docker-ci-network.service" ];
      # Stops with the CI daemon, and starts again with it.
      bindsTo = [ "docker-ci.service" ];
      wantedBy = [ "docker-ci.service" ];
      # Wants, not Requires: rebuilding the image must not restart the runner.
      wants = [ "ci-image.service" ];
      environment.DOCKER_HOST = dockerHost;
      serviceConfig = {
        SupplementaryGroups = [ "docker-ci" ];
        # Action and cache-server caches on the scratch disk (ci-disk.nix).
        BindPaths = [ "/srv/ci/runner:/var/lib/forgejo-runner/tktie/.cache" ];
      };
    };

    # Access token for pushing the job image, created once and only readable by
    # root. It can write packages, nothing else.
    ci-registry-token = {
      description = "Token for pushing the CI image to Forgejo's registry";
      after = [ "forgejo-runner-secret.service" ];
      requires = [ "forgejo-runner-secret.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        if [ ! -s ${secretDir}/registry-token ]; then
          ${pkgs.util-linux}/bin/runuser -u ${forgejo.user} -- \
            ${lib.getExe forgejo.package} --work-path ${forgejo.stateDir} \
            admin user generate-access-token --username ${registryUser} \
            --token-name "ci-image-push-$(${pkgs.coreutils}/bin/date +%s)" \
            --scopes write:package --raw > ${secretDir}/registry-token.new
          mv ${secretDir}/registry-token.new ${secretDir}/registry-token
        fi
      '';
    };

    # Builds the job image at boot and again whenever the Dockerfile changes.
    ci-image = {
      description = "Build the Forgejo Actions job image";
      after = [ "docker-ci.service" "network-online.target" "ci-registry-token.service" "nginx.service" ];
      # The scratch disk starts empty: build again whenever the CI daemon starts.
      bindsTo = [ "docker-ci.service" ];
      wants = [ "network-online.target" "ci-registry-token.service" ];
      wantedBy = [ "docker-ci.service" ];
      restartTriggers = [ ./ci-image ];
      serviceConfig = buildServiceConfig // { RemainAfterExit = true; };
    };

    # Weekly rebuild with a fresh base image and packages. A separate unit,
    # because the timer can't re-run ci-image while it stays active.
    ci-image-update = {
      description = "Weekly rebuild of the Forgejo Actions job image";
      after = [ "docker-ci.service" "network-online.target" "ci-registry-token.service" ];
      requisite = [ "docker-ci.service" ];
      wants = [ "network-online.target" "ci-registry-token.service" ];
      serviceConfig = buildServiceConfig;
    };

    docker-ci-network = {
      description = "Docker network for Forgejo Actions jobs";
      after = [ "docker-ci.service" ];
      # The scratch disk starts empty: create it whenever the CI daemon starts.
      bindsTo = [ "docker-ci.service" ];
      wantedBy = [ "docker-ci.service" ];
      environment.DOCKER_HOST = dockerHost;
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

  # Internet access for the CI network. The CI daemon runs with
  # --iptables=false, so the masquerading rule is ours, in its own chain.
  # (Forwarding itself is allowed: the FORWARD policy is ACCEPT, and the apps'
  # Docker only filters its own bridges.)
  networking.firewall.extraCommands = ''
    iptables -t nat -N ci-nat 2>/dev/null || true
    iptables -t nat -F ci-nat
    iptables -t nat -A ci-nat -s ${network.subnet} ! -o ${network.bridge} -j MASQUERADE
    iptables -t nat -C POSTROUTING -j ci-nat 2>/dev/null \
      || iptables -t nat -A POSTROUTING -j ci-nat
  '';
  networking.firewall.extraStopCommands = ''
    iptables -t nat -D POSTROUTING -j ci-nat 2>/dev/null || true
  '';
}
