# Container apps (Endurain, Reitti, OpenClaw, OpenTodo, openNutrition, copyparty) plus the
# host-side databases they use. Each app is its own compose project from
# ./<app>.yaml, run by its own app-<app>.service, so apps can be restarted
# independently: systemctl restart app-openclaw. PostgreSQL itself is
# configured in ../configuration.nix; this module only adds the databases,
# roles and network access the containers need.
#
# Databases are not containers: PostgreSQL and Redis run on the host and are
# managed by NixOS. Containers reach them via host.docker.internal, which is
# the gateway of the "apps" network (172.30.0.1, bridge br-apps). That network
# is created by docker-apps-network.service, not by compose, and shared by
# all projects (containers find each other by service name on it).
#
# Images are pinned to a version tag plus digest. To update, bump both.
# openclaw is built locally on top of its pinned image, see there.
{ config, pkgs, lib, ... }:

let
  docker = "${config.virtualisation.docker.package}/bin/docker";

  # Compose projects and the units each one needs besides Docker and the
  # apps network. `after` only orders; `requires` also stops the app when
  # the dependency fails.
  apps = {
    endurain = {
      after = [ "postgresql.service" "redis-endurain.service" ];
      requires = [ "apps-db-setup.service" ];
    };
    reitti = {
      after = [ "postgresql.service" "redis-reitti.service" ];
      requires = [ "apps-db-setup.service" ];
    };
    openclaw = {
      after = [ "searx.service" "app-opentodo.service" ];
      requires = [ "openclaw-secrets.service" ];
    };
    opentodo = { };
    opennutrition = {
      after = [ "postgresql.service" ];
      requires = [ "apps-db-setup.service" ];
    };
    copyparty-openclaw = { };
  };

  # Values the compose files interpolate. Served via /etc like the compose
  # files, so a change reloads the apps (`up -d` only recreates the affected
  # containers) instead of restarting them.
  domain = config.networking.domain;
  composeEnv = pkgs.writeText "compose.env" ''
    OPENTODO_HOST=https://todo.${domain}
    OPENNUTRITION_HOST=https://nutrition.${domain}
    ENDURAIN_HOST=https://endurain.${domain}
    MATRIX_HOMESERVER=https://matrix.${domain}
    MATRIX_USER_ID=@openclaw:${domain}
    OPENCLAW_OWNER_MXID=@sibbo:${domain}
    COPYPARTY_CONFIG=${./copyparty.conf}
    OPENCLAW_CONFIG=${./openclaw.json}
    HOMEASSISTANT_MCP_URL=https://home.${domain}/api/mcp
  '';
  psql = "${config.services.postgresql.package}/bin/psql";

  # The "apps" Docker network. Its gateway is the host address containers
  # use to reach PostgreSQL and Redis (host.docker.internal in the compose files).
  network = {
    name = "apps";
    bridge = "br-apps";
    subnet = "172.30.0.0/24";
    gateway = "172.30.0.1";
  };

  redisPorts = {
    endurain = 6380;
    reitti = 6381;
  };

  # Database roles and the env file variable each app reads its password from.
  # Role and database have the same name, so ensureDBOwnership works.
  dbRoles = {
    endurain = "DB_PASSWORD";
    reitti = "POSTGIS_PASSWORD";
    # Rewritten below: openNutrition only reads a complete DATABASE_URL.
    opennutrition = "OPENNUTRITION_DB_PASSWORD";
  };
  dbNames = builtins.attrNames dbRoles;

  setPassword = role: envVar: ''
    if [ ! -s ${role}-db-password ]; then
      ${pkgs.openssl}/bin/openssl rand -hex 32 > ${role}-db-password
    fi
    password="$(cat ${role}-db-password)"
    printf '%s=%s\n' ${envVar} "$password" > ${role}-db.env
    # Via stdin, so the password does not show up in the process list.
    echo "ALTER ROLE \"${role}\" WITH PASSWORD '$password';" | ${psql} -v ON_ERROR_STOP=1
  '';
in {
  services.postgresql = {
    # Listen on localhost and the apps bridge only. The bridge address may
    # not exist yet when PostgreSQL starts (Docker creates it), which
    # ip_nonlocal_bind below allows. Access is further limited by the
    # firewall (5432 is only open on br-apps) and by pg_hba below.
    settings.listen_addresses = lib.mkForce "localhost,${network.gateway}";
    extensions = ps: [ ps.postgis ];
    ensureDatabases = dbNames;
    ensureUsers = map (name: {
      inherit name;
      ensureDBOwnership = true;
    }) dbNames;
    authentication = lib.concatMapStrings (name: ''
      host ${name} ${name} ${network.subnet} scram-sha-256
    '') dbNames;
  };

  services.redis.servers = lib.mapAttrs (name: port: {
    enable = true;
    inherit port;
    # Only reachable from the apps network (and the host itself via the socket).
    bind = network.gateway;
    # Protected mode rejects all non-loopback clients when there is no
    # password. Access is already limited by the bind address and the
    # firewall (open on br-apps only), so no password is needed.
    settings.protected-mode = "no";
  }) redisPorts;

  systemd.services = lib.mkMerge [
    {
      docker-apps-network = {
        description = "Docker network for container apps";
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

      # Passwords are generated once and kept in /var/lib/apps-secrets;
      # containers get them through the *-db.env files there.
      apps-db-setup = {
        description = "Database passwords and extensions for container apps";
        after = [ "postgresql-setup.service" ];
        requires = [ "postgresql-setup.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          StateDirectory = "apps-secrets";
          StateDirectoryMode = "0700";
          UMask = "0077";
        };
        script = ''
          set -euo pipefail
          cd /var/lib/apps-secrets
          ${lib.concatStrings (lib.mapAttrsToList setPassword dbRoles)}
          ${psql} -v ON_ERROR_STOP=1 -d reitti -c 'CREATE EXTENSION IF NOT EXISTS postgis;'
          printf 'DATABASE_URL=postgres://opennutrition:%s@host.docker.internal:5432/opennutrition\n' \
            "$(cat opennutrition-db-password)" > opennutrition-db.env
          # The app's first migration creates it too, but only a superuser may.
          ${psql} -v ON_ERROR_STOP=1 -d opennutrition -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm;'
        '';
      };

      # OpenClaw's gateway token and the password of gog's file keyring
      # (Google tokens), each generated once. Changing the keyring password
      # would make the stored Google tokens unreadable.
      openclaw-secrets = {
        description = "Generate OpenClaw gateway token, gog keyring password and HA token placeholder";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StateDirectory = "openclaw-secrets";
          StateDirectoryMode = "0700";
          UMask = "0077";
        };
        script = ''
          if [ ! -s /var/lib/openclaw-secrets/gateway.env ]; then
            echo "OPENCLAW_GATEWAY_TOKEN=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > /var/lib/openclaw-secrets/gateway.env
          fi
          if [ ! -s /var/lib/openclaw-secrets/gog.env ]; then
            echo "GOG_KEYRING_PASSWORD=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > /var/lib/openclaw-secrets/gog.env
          fi
          # Home Assistant long-lived access token, put in by hand. Until
          # then a placeholder, so the config's ''${HA_MCP_TOKEN} resolves and
          # the gateway starts (the MCP server is just unreachable).
          # Also when the token line is empty: an empty variable fails the
          # gateway's config load just like a missing one.
          if ! grep -qs '^HA_MCP_TOKEN=.' /var/lib/openclaw-secrets/homeassistant.env; then
            echo "HA_MCP_TOKEN=not-configured" > /var/lib/openclaw-secrets/homeassistant.env
          fi
        '';
      };
    }

    # One unit per compose project. The compose file is referenced via /etc
    # rather than its store path, so a changed file does not change the unit
    # (which would restart the app) but triggers a reload: `up -d` recreates
    # only the containers whose definition changed, --build rebuilds locally
    # built images (openclaw) when their Dockerfile changed. Via the docker
    # CLI rather than the standalone docker-compose, which does not find the
    # buildx plugin and falls back to the classic builder (no
    # dockerfile_inline).
    (lib.mapAttrs' (name: deps:
      let
        compose = "${docker} compose -f /etc/apps/${name}.yaml --env-file /etc/apps/compose.env";
      in lib.nameValuePair "app-${name}" {
        description = "Container app ${name} (compose project \"${name}\")";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker.service" "docker-apps-network.service" ]
          ++ (deps.after or [ ]) ++ (deps.requires or [ ]);
        requires = [ "docker.service" "docker-apps-network.service" ]
          ++ (deps.requires or [ ]);
        reloadTriggers = [ (./. + "/${name}.yaml") composeEnv ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Image pulls and builds can take a while.
          TimeoutStartSec = "15min";
          # `down` waits for each container's stop_grace_period (OpenClaw: 120 s).
          TimeoutStopSec = "5min";
          ExecStart = "${compose} up -d --build --remove-orphans";
          ExecReload = "${compose} up -d --build --remove-orphans";
          ExecStop = "${compose} down";
        };
      }) apps)

    # Redis binds to the bridge address, so the network must exist first.
    (lib.mapAttrs' (name: _: lib.nameValuePair "redis-${name}" {
      after = [ "docker-apps-network.service" ];
      requires = [ "docker-apps-network.service" ];
    }) redisPorts)
  ];

  environment.etc = lib.mapAttrs' (name: _:
    lib.nameValuePair "apps/${name}.yaml" { source = ./. + "/${name}.yaml"; }
  ) apps // {
    "apps/compose.env".source = composeEnv;
  };

  # Lets PostgreSQL bind the bridge address before Docker has created it.
  boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;

  networking.firewall.interfaces.${network.bridge}.allowedTCPPorts =
    [ config.services.postgresql.settings.port config.services.searx.settings.server.port ]
    ++ builtins.attrValues redisPorts;

  systemd.tmpfiles.rules = [
    # Endurain runs as UID 1000 inside its container.
    "d /var/lib/endurain 0750 1000 1000 -"
    "d /var/lib/endurain/data 0750 1000 1000 -"
    "d /var/lib/endurain/logs 0750 1000 1000 -"
    "d /var/lib/reitti 0750 root root -"
    "d /var/lib/reitti/data 0750 root root -"
    # nginx in the tile-cache image runs as UID 101.
    "d /var/cache/reitti-tile-cache 0750 101 101 -"
    # OpenClaw runs as UID 1000 (node) inside its container.
    "d /var/lib/openclaw 0700 1000 1000 -"
    "d /var/lib/openclaw/workspace 0700 1000 1000 -"
    # gog's GOG_HOME (OAuth client JSON, encrypted token keyring).
    "d /var/lib/openclaw/gog 0700 1000 1000 -"
    "d /var/lib/opentodo 0700 65532 65532 -"
    # openNutrition runs as UID 999 (app); meal photos users choose to keep.
    "d /var/lib/opennutrition 0700 999 999 -"
    "d /var/lib/copyparty-openclaw 0700 1000 1000 -"
  ];
}
