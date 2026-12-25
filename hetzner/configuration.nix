{ config, pkgs, lib, ... }:

let
  # Store secrets in a separate file.
  secrets = builtins.getFlake "path:/root/secrets?lastModified=1780400207&narHash=sha256-gZOAQlDpd7z5vZNmMEeDlH04XAPKgRA3ZvIMr7JxBG0%3D";
  matrixFqdn = "matrix.${config.networking.domain}";
  matrixBaseUrl = "https://${matrixFqdn}";
  clientConfig."m.homeserver".base_url = matrixBaseUrl;
  serverConfig."m.server" = "${matrixFqdn}:443";
  mkWellKnown = data: ''
    add_header Content-Type application/json;
    add_header Access-Control-Allow-Origin *;
    return 200 '${builtins.toJSON data}';
  '';
in {
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
      # Backup scripts.
      ./backup.nix
      # Regular jobs.
      ./regular-jobs.nix
      # Container apps (Endurain, Reitti) and their databases.
      ./apps
      # Forgejo Actions runner.
      ./forgejo-runner.nix
      # Its scratch disk and Docker daemon.
      ./ci-disk.nix
      # Second runner on the desktop: desktop first, server helps.
      ./ci-gate.nix
      # Mailserver.
      (builtins.fetchTarball {
        # Pick a release version you are interested in and set its hash, e.g.
        url = "https://gitlab.com/simple-nixos-mailserver/nixos-mailserver/-/archive/51726d7b7fd94aa69829fd42749a803914cbf3b7/nixos-mailserver-51726d7b7fd94aa69829fd42749a803914cbf3b7.tar.gz";
        # To get the sha256 of the nixos-mailserver tarball, we can use the nix-prefetch-url command:
        # nix-prefetch-url "https://gitlab.com/simple-nixos-mailserver/nixos-mailserver/-/archive/main/nixos-mailserver-main.tar.gz" --unpack
        sha256 = "0449ssnpwbgfv0cyddzb8s6g641gy5xh1hd3shg32x8pv0a5qy3a";
      })
    ];

  nix = {
    settings = {
      # Enable flakes and new 'nix' command.
      experimental-features = ["nix-command" "flakes"];
      # Deduplicate and optimize nix store.
      auto-optimise-store = true;
    };

    # Automatically delete old nix store entries.
    gc = {
      automatic = true;
      dates = "monthly";
      options = "--delete-older-than 90d";
    };
  };

  users.mutableUsers = false;

  # We want to use fish instead of bash.
  users.defaultUserShell = pkgs.fish;

  programs.fish.enable = true;
  programs.git = {
    enable = true;
    config = {
      init = {
        defaultBranch = "main";
      };
      user.name = "Sebastian Schmidt";
      user.email = "isibboi@gmail.com";
    };
  };

  environment.systemPackages = with pkgs; [
    # Basics
    vim
    file
    htop
    bind
    direnv
    docker-compose

    # Fish stuff
    fishPlugins.done
    fishPlugins.fzf-fish
    fishPlugins.forgit
    fishPlugins.hydro
    fzf
    fishPlugins.grc
    grc

    # htpasswd for creating HTTP basic auth logins
    apacheHttpd

    # Image editing
    exiftool

    # Python3 for sshuttle VPN over SSH
    python3

    # Backups
    duperemove
  ];

  # Set your time zone.
  time.timeZone = "Europe/Helsinki";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";
  console = {
    font = "ter-v32n";
    keyMap = "fi";
    packages = with pkgs; [terminus_font];
  };

  virtualisation.docker = {
    enable = true;
    storageDriver = "btrfs";
  };

  # Use GRUB2 as the boot loader.
  # We don't use systemd-boot because Hetzner uses BIOS legacy boot.
  boot.loader.systemd-boot.enable = false;
  boot.loader.grub = {
    enable = true;
    efiSupport = false;
    devices = [ "/dev/sda" "/dev/sdb" ];
  };

  networking.hostName = "hetzner";
  networking.useDHCP = false;
  # Network (Hetzner uses static IP assignments, and we don't use DHCP here)
  networking.domain = secrets.domain;
  networking.interfaces.${secrets.nixos_interface} = {
    ipv4.addresses = [
      {
        address = secrets.ip_v4;
        # The prefix length is commonly, but not always, 24.
        # You should check what the prefix length is for your server
        # by inspecting the netmask in the "IPs" tab of the Hetzner UI.
        # For example, a netmask of 255.255.255.0 means prefix length 24
        # (24 leading 1s), and 255.255.255.192 means prefix length 26
        # (26 leading 1s).
        prefixLength = secrets.netmask_prefix_length;
      }
    ];
    ipv6.addresses = [
      {
        address = secrets.ip_v6;
        prefixLength = 64;
      }
    ];
  };
  networking.defaultGateway = secrets.default_gateway;
  networking.defaultGateway6 = { address = "fe80::1"; interface = secrets.nixos_interface; };

  # The mdadm RAID1s were created with 'mdadm --create ... --homehost=hetzner',
  # but the hostname for each machine may be different, and mdadm's HOMEHOST
  # setting defaults to '<system>' (using the system hostname).
  # This results mdadm considering such disks as "foreign" as opposed to
  # "local", and showing them as e.g. '/dev/md/hetzner:root0'
  # instead of '/dev/md/root0'.
  # This is mdadm's protection against accidentally putting a RAID disk
  # into the wrong machine and corrupting data by accidental sync, see
  # https://bugzilla.redhat.com/show_bug.cgi?id=606481#c14 and onward.
  # We do not worry about plugging disks into the wrong machine because
  # we will never exchange disks between machines, so we tell mdadm to
  # ignore the homehost entirely.
  #
  # MAILADDR makes mdmonitor mail an alert when an array degrades or a disk
  # fails (to the Gmail inbox that is actually read); without MAILADDR or
  # PROGRAM, mdmonitor refuses to start.
  boot.swraid.mdadmConf = ''
    HOMEHOST <ignore>
    MAILADDR isibboi@gmail.com
    MAILFROM mdmonitor@${config.networking.domain}
  '';
  boot.swraid.enable = true;

  # Swap is a RAID1 of sda3 and sdb3, so a failing disk does not take
  # swapped-out memory with it. The partitions have the "Linux RAID" GPT type,
  # so systemd-gpt-auto-generator does not activate them as plain swap.
  # nofail: do not block boot if the array cannot be assembled.
  swapDevices = [
    { device = "/dev/disk/by-label/swap"; options = [ "nofail" ]; }
  ];

  # The DNS resolver's cache (100 MB) in RAM: on the busy hard disks, reading the
  # cache file could stall for longer than kresd's 10 s watchdog, which then
  # killed the resolver. noswap because swap is on the same disks.
  fileSystems."/var/cache/knot-resolver" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "size=128M" "mode=0770" "noswap" "nosuid" "nodev" "noexec" ];
  };

  networking.nameservers = [ "8.8.8.8" "1.1.1.1" ];

  # No root password.
  # Since we don't allow password authentication for SSH, that should be fine for installation.
  # For security reasons, still set one after installation.
  users.users.root.initialPassword = "";
  # The only possibility to log in initially is this ssh key.
  users.users.root.openssh.authorizedKeys.keys = [
    secrets.root_ssh_key
  ];

  # Storage for games that the laptop and the desktop mount over SSHFS and run
  # from there, to save space on their disks. Not backed up: the games can be downloaded again.
  users.users.games = {
    isNormalUser = true;
    # Fixed UID away from 1000, which many Docker images run as (OpenClaw, ...);
    # sharing it would give this login the containers' files on the host and vice versa.
    uid = 2000;
    # Not needed: this user runs no rootless containers.
    autoSubUidGidRange = false;
    home = "/home/games";
    createHome = true;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBAQdSWKs16MSFGA0u6qfXK/fXSTBO70JH+5mjgOT+aT sibbo@sibbo-laptop"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJoGSPxbw1yLNkBnoNVxojXGMboftfwvs5TD5z6RqOj3 sibbo@sibbo-desktop"
    ];
  };
  # Keep everything under /home/games owned by games, e.g. files left from the old UID.
  systemd.tmpfiles.rules = [ "Z /home/games - games users -" ];

  services.openssh = {
    enable = true;
    # Require public key authentication for better security.
    settings.PasswordAuthentication = false;
    settings.KbdInteractiveAuthentication = false;
    settings.PermitRootLogin = "prohibit-password";
    settings.ClientAliveInterval = 60;
    settings.ClientAliveCountMax = 60;
  };

  # Monitor disk health (SMART).
  services.smartd.enable = true;

  # Don't build the NixOS manual; it makes evaluation slower and use more memory.
  documentation.nixos.enable = false;

  # Webserver
  services.nginx = {
    enable = true;

    # Use recommended settings
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    # Only allow PFS-enabled ciphers with AES256
    sslCiphers = "AES256+EECDH:AES256+EDH:!aNULL";

    # Add virtual hosts:
    virtualHosts = let
      base = locations: {
        inherit locations;

        forceSSL = true;
        enableACME = true;
        root = "/var/www";
      };
      # Explicit addresses: "localhost" makes nginx try [::1] first, which fails
      # for services that only listen on IPv4.
      proxy = port: base {
        "/".proxyPass = "http://127.0.0.1:" + toString(port);
      };
    in {
      # Define syncthing.${config.networking.domain} as reverse-proxied service on localhost:8384
      "syncthing.${config.networking.domain}" = proxy 8384 // {
        basicAuthFile = "/var/www/.htpasswd";
      };

      "matrix.${config.networking.domain}" = proxy 8008;

      # Make matrix findable from root domain
      "${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        locations."= /.well-known/matrix/server".extraConfig = mkWellKnown serverConfig;
        locations."= /.well-known/matrix/client".extraConfig = mkWellKnown clientConfig;
      };

      # Element: webinterface for matrix
      "element.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;

        root = pkgs.element-web.override {
          conf = {
            default_server_config = clientConfig; # see `clientConfig` from the snippet above.
          };
        };
      };

      # Enable ACME for nextcloud
      "nextcloud.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
      };

      # Gitlab
      "gitlab.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        locations."/".proxyPass = "http://unix:/run/gitlab/gitlab-workhorse.socket";
      };

      # Immich
      "immich.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        # Required to upload large files.
        extraConfig = ''
          proxy_read_timeout 10800s;
          proxy_send_timeout 10800s;
          send_timeout 10800s;
          client_max_body_size 0;
          proxy_request_buffering off;
          client_body_buffer_size 1024k;
        '';
        locations."/" = {
          proxyPass = "http://[::1]:2283"; # Immich listens on IPv6 only.
          proxyWebsockets = true;
        };
      };

      # Forgejo
      "forgejo.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        extraConfig = "client_max_body_size 512M;";
        locations."/".proxyPass = "http://unix:/run/forgejo/forgejo.sock";
      };

      # Home assistant
      "home.${config.networking.domain}" = {
        forceSSL = true;
        enableACME = true;
        extraConfig = ''
          proxy_buffering off;
        '';
        locations."/" = {
          proxyPass = "http://[::1]:8123";
          proxyWebsockets = true;
        };
      };

      # Changedetection.io
      "changedetection.${config.networking.domain}" = proxy 5000 // {
        basicAuthFile = "/var/www/.htpasswd";
      };

      # Cookies
      "${secrets.cookieDomain}" = proxy 8030;

      # Navidrome
      # nginx fetches each track from Navidrome as fast as it can and buffers
      # what the player hasn't taken yet. Keep that buffer in RAM (/run) instead
      # of on the hard disks, so that a busy disk doesn't interrupt playback.
      "navidrome.${config.networking.domain}" = base {
        "/" = {
          proxyPass = "http://127.0.0.1:4533";
          extraConfig = ''
            proxy_temp_path /run/nginx/navidrome-temp;
            proxy_max_temp_file_size 512m;
          '';
        };
      };

      # Reitti
      "reitti.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        # Required to upload large files.
        extraConfig = ''
          proxy_read_timeout 10800s;
          proxy_send_timeout 10800s;
          send_timeout 10800s;
          client_max_body_size 0;
          proxy_request_buffering off;
          client_body_buffer_size 1024k;
        '';
        locations."/" = {
          proxyPass = "http://127.0.0.1:4534";
          proxyWebsockets = true;
        };
      };

      # Endurain
      "endurain.${config.networking.domain}" = proxy 4535;

      # Jellyfin
      "jellyfin.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        extraConfig = ''
          client_max_body_size 100M;
        '';
        locations."/".extraConfig = ''
          # Proxy main Jellyfin traffic
          proxy_pass http://127.0.0.1:8096;
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;
          proxy_set_header X-Forwarded-Protocol $scheme;
          proxy_set_header X-Forwarded-Host $http_host;

          # Disable buffering when the nginx proxy gets very resource heavy upon streaming
          proxy_buffering off;
        '';
        locations."/socket".extraConfig = ''
          # Proxy Jellyfin Websockets traffic
          proxy_pass http://127.0.0.1:8096;
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection "upgrade";
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;
          proxy_set_header X-Forwarded-Protocol $scheme;
          proxy_set_header X-Forwarded-Host $http_host;
        '';
      };

      # Audiobookshelf
      "audiobookshelf.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www";
        extraConfig = ''
          client_max_body_size 100M;
        '';    
        locations."/" = {
          proxyPass = "http://127.0.0.1:${builtins.toString config.services.audiobookshelf.port}";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_redirect http:// $scheme://;
          '';
        };
      };

      # Game
      "game.${config.networking.domain}" = {
        enableACME = true;
        forceSSL = true;
        root = "/var/www-game";
        basicAuthFile = "/var/www-game/.htpasswd";
      };

      # Actual budget
      "actual.${config.networking.domain}" = proxy 5006;

      "todo.${config.networking.domain}" = base {
        "/" = {
          proxyPass = "http://127.0.0.1:8086";
          proxyWebsockets = true;
        };
      };

      # openNutrition (apps/opennutrition.yaml)
      "nutrition.${config.networking.domain}" = base {
        "/" = {
          proxyPass = "http://127.0.0.1:8087";
          proxyWebsockets = true;
          # Meal photos, MAX_UPLOAD_MB is 10 by default.
          extraConfig = ''
            client_max_body_size 12M;
          '';
        };
      };

      # Astra: copyparty for OpenClaw's workspace (apps/compose.yaml)
      "astra.${config.networking.domain}" = base {
        "/" = {
          proxyPass = "http://127.0.0.1:8085";
          extraConfig = ''
            proxy_set_header Authorization "";
          '';
        };
      } // {
        basicAuthFile = "/var/www/.htpasswd";
      };
    };
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = "isibboi@gmail.com";
    defaults.webroot = "/var/lib/acme/acme-challenge";
    # Nixos mailserver cert.
    certs.${config.mailserver.fqdn} = {};
  };

  # Syncthing
  services = {
    syncthing = {
        enable = true;
        user = "syncthing";
        dataDir = "/home/syncthing";    # Default folder for new synced folders
        # Only open the sync port; local discovery (21027/udp) is useless on a server.
        openDefaultPorts = false;
        overrideDevices = false;
        overrideFolders = false;
        # No LAN on a server, so disable local discovery entirely.
        settings.options.localAnnounceEnabled = false;
    };
  };

  # Matrix
  services.matrix-synapse = {
    enable = true;
    settings.server_name = config.networking.domain;
    settings.public_baseurl = matrixBaseUrl;
    settings.listeners = [
      { port = 8008;
        bind_addresses = [ "localhost" ];
        type = "http";
        tls = false;
        x_forwarded = true;
        resources = [ {
          names = [ "client" "federation" ];
          compress = true;
        } ];
      }
    ];
    # Secret for registering users via register_new_matrix_user.
    # Synapse generates this file on first start if it does not exist.
    settings.registration_shared_secret_path = "/var/lib/matrix-synapse/registration_shared_secret";
  };
  # Synapse can take minutes to start when the disk is busy. With the default
  # 90 s, systemd killed it again and again after a PostgreSQL restart
  # (2026-12-17), keeping Matrix down for 8 minutes.
  systemd.services.matrix-synapse.serviceConfig.TimeoutStartSec = "10min";

  # Nextcloud
  services.nextcloud = {
    enable = true;
    hostName = "nextcloud.${config.networking.domain}";
    package = pkgs.nextcloud35;
    https = true;
    # Create database and role locally and connect via /run/postgresql
    # with peer authentication, so no database password is needed.
    database.createLocally = true;
    config.dbtype = "pgsql";
  };

  # Mailserver
  mailserver = {
    enable = true;
    stateVersion = 3;
    fqdn = "mail.${config.networking.domain}";
    domains = [ "${config.networking.domain}" ];
    x509.useACMEHost = "${config.mailserver.fqdn}";

    # A list of all login accounts. To create the password hashes, use
    # nix-shell -p mkpasswd --run 'mkpasswd -sm bcrypt'
    accounts = {
      "sibbo@${config.networking.domain}" = {
        hashedPasswordFile = "/etc/nixos/mail-password-sibbo.txt";
        aliases = ["postmaster@${config.networking.domain}"];
      };
    };

    # Local mail to root (cron, system services) is addressed to
    # root@<fqdn>. There is no local delivery (mydestination is empty), so
    # without this it bounces. Forward it to the inbox that is actually read.
    forwards = {
      "root@${config.mailserver.fqdn}" = "isibboi@gmail.com";
    };

  };
  # Local senders are user@<fqdn>, a domain without SPF or DKIM, so Gmail
  # rejects their mail. Send it as user@<domain> instead, which passes SPF.
  services.postfix.settings.main.sender_canonical_maps =
    "regexp:${pkgs.writeText "sender-canonical" ''
      /^(.+)@${lib.escapeRegex config.mailserver.fqdn}$/ ''${1}@${config.networking.domain}
    ''}";

  # Grocy
  services.grocy = {
    enable = true;
    hostName = "grocy.${config.networking.domain}";
    settings = {
      currency = "EUR";
      culture = "en";
      calendar = {
        showWeekNumber = true;
        # 1 = Monday
        firstDayOfWeek = 1;
      };
    };
  };

  # Immich
  services.immich = {
    enable = true;
  };

  # Forgejo
  services.forgejo = {
    enable = true;
    database.type = "postgres";
    lfs.enable = true;
    settings = {
      server = {
        DOMAIN = "forgejo.${config.networking.domain}";
        ROOT_URL = "https://forgejo.${config.networking.domain}/";
        PROTOCOL = "http+unix";
      };
      actions = {
        ENABLED = true;
        DEFAULT_ACTIONS_URL = "github";
      };
      service.DISABLE_REGISTRATION = true; 
    };
  };

  # Changedetection.io
  services.changedetection-io = {
    enable = true;
    baseURL = "https://changedetection.${config.networking.domain}";
    behindProxy = true;
    webDriverSupport = true;
  };

  # Changedetection.io is unfree software, so we need to explicitly allow it.
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    "changedetection-io"
  ];

  # Navidrome
  services.navidrome = {
    enable = true;
    environmentFile = "/etc/nixos/navidrome.env";
    settings.MusicFolder = "/syncthing_shared/Music";
  };

  # Keep music playing while the server is under load. The disks use the
  # mq-deadline scheduler, which ignores IOWeight but serves the realtime I/O
  # class first. No swap, because swap is on the same busy disks.
  systemd.services.navidrome.serviceConfig = {
    CPUWeight = 1000;
    IOSchedulingClass = "realtime";
    IOSchedulingPriority = 4;
    MemorySwapMax = 0;
  };
  # All streams pass through nginx, which also holds their buffers. No higher
  # CPUWeight here: nginx is open to the internet, so a flood of requests could
  # then take CPU time from all other services.
  systemd.services.nginx.serviceConfig.MemorySwapMax = 0;

  # Jellyfin
  services.jellyfin = {
    enable = true;
  };

  # Jellyfin has no module option for its listen address; it lives in
  # network.xml in its state directory. Enforce it on every start so nginx
  # is the only way in: listen on loopback only and disable LAN discovery
  # (UDP 7359).
  systemd.services.jellyfin.preStart = lib.mkAfter ''
    networkXml=${config.services.jellyfin.configDir}/network.xml
    if [ -f "$networkXml" ]; then
      ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L \
        -u /NetworkConfiguration/AutoDiscovery -v false \
        -d /NetworkConfiguration/LocalNetworkAddresses/string \
        -s /NetworkConfiguration/LocalNetworkAddresses -t elem -n string -v 127.0.0.1 \
        "$networkXml"
    fi
  '';

  # Actual budget
  services.actual = {
    enable = true;
    settings.port = 5006;
    # Only nginx needs to reach it.
    settings.hostname = "127.0.0.1";
  };

  # Audiobookshelf
  services.audiobookshelf = {
    enable = true;
    port = 5007;
    dataDir = "audiobookshelf";
  };

  # SearXNG, the search backend for OpenClaw. It listens on the gateway of
  # the apps Docker network (see apps/default.nix), where the port is open
  # on that bridge only; ip_nonlocal_bind lets it start before Docker.
  services.searx = {
    enable = true;
    # Generated on first start by searx-secret.service, so nothing to manage.
    environmentFile = "/var/lib/searx-secret/env";
    settings = {
      use_default_settings = true;
      server = {
        bind_address = "172.30.0.1";
        port = 8890;
        secret_key = "$SEARX_SECRET_KEY";
        # The limiter blocks bot-like traffic, which is what OpenClaw is.
        limiter = false;
        image_proxy = false;
      };
      # OpenClaw uses the JSON API, which is disabled by default.
      search.formats = [ "html" "json" ];
    };
  };

  systemd.services.searx-secret = {
    description = "Generate the SearXNG secret key";
    before = [ "searx-init.service" ];
    requiredBy = [ "searx-init.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "searx-secret";
      StateDirectoryMode = "0700";
      UMask = "0077";
    };
    script = ''
      if [ ! -s /var/lib/searx-secret/env ]; then
        echo "SEARX_SECRET_KEY=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > /var/lib/searx-secret/env
      fi
    '';
  };

  # Cron
  services.cron.enable = true;

  # Postgres setup
  services.postgresql = {
    enable = true;
    # Pinned explicitly: the stateVersion default (14) was removed from nixpkgs.
    # Major upgrades need a manual pg_upgrade of /var/lib/postgresql/<version>.
    # The cluster has data checksums off, so initdb new versions with --no-data-checksums.
    package = pkgs.postgresql_18;
    # Services connect over the Unix socket with peer authentication
    # (system user == database role), so no database passwords are needed.
    # Matrix needs C collation, which ensureDatabases cannot set, so it is
    # created here on a fresh cluster. Nextcloud's database is created by
    # services.nextcloud.database.createLocally.
    initialScript = pkgs.writeText "postgres-init.sql" ''
      CREATE ROLE "matrix-synapse" WITH LOGIN;
      CREATE DATABASE "matrix-synapse" WITH OWNER "matrix-synapse"
        TEMPLATE template0
        LC_COLLATE = "C"
        LC_CTYPE = "C";
    '';
    # Home assistant
    ensureDatabases = [ "hass" ];
    ensureUsers = [{
      name = "hass";
      ensureDBOwnership = true;
    }];
  };

  # Firewall
  networking.firewall.allowedTCPPorts = [ 80 443 22000 ];
  # Syncthing sync over QUIC.
  networking.firewall.allowedUDPPorts = [ 22000 ];

  # This value determines the NixOS release with which your system is to be
  # compatible, in order to avoid breaking some software such as database
  # servers. You should change this only after NixOS release notes say you
  # should.
  system.stateVersion = secrets.system.stateVersion; # Did you read the comment?
}
