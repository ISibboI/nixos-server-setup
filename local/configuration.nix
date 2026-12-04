{ config, pkgs, radd, nixpkgs-fish, ... }:
let
  # fish 4.9.3 crashes with SIGILL on this CPU (Athlon II, no SSE4.1) when
  # saving history, so use 4.8.1 until a fixed version lands.
  fish = nixpkgs-fish.legacyPackages.${pkgs.stdenv.hostPlatform.system}.fish;
  # Store secrets in a separate file.
  secrets = builtins.getFlake "path:/root/secrets?lastModified=1762182077&narHash=sha256-7ybOHj2mT01nlESLNMYbA3XfF9K3P7P37kWoB2CEPBc%3D";
  # Secrets that only services use are generated on the machine (root-only).
  raddMqttPasswordFile = "/var/lib/secrets/radd-mqtt-password";
in {
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
      # Backup scripts.
      ./backup.nix
      # Home assistant automations.
      ./home-assistant.nix
      # Radd
      radd.nixosModules.default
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
  users.defaultUserShell = fish;

  programs.fish.enable = true;
  programs.fish.package = fish;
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
    lm_sensors
    direnv

    # Fish stuff
    fishPlugins.done
    fishPlugins.fzf-fish
    fishPlugins.forgit
    fishPlugins.hydro
    fzf
    fishPlugins.grc
    grc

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

  # Use GRUB2 as the boot loader.
  # We don't use systemd-boot because Hetzner uses BIOS legacy boot.
  boot.loader.systemd-boot.enable = false;
  boot.loader.grub = {
    enable = true;
    efiSupport = false;
    devices = [ "/dev/sda" ];
  };

  networking.hostName = "local";
  networking.domain = secrets.networking.domain;
  networking.nameservers = [ "8.8.8.8" "1.1.1.1" ];

  # No root password.
  # Since we don't allow password authentication for SSH, that should be fine for installation.
  # For security reasons, still set one after installation.
  users.users.root.initialPassword = "";
  users.users.root.openssh.authorizedKeys.keys = secrets.users.users.root.openssh.authorizedKeys.keys;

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

  # Compressed swap in RAM. The server has only 2 GB of RAM, and swapping to the HDD is very slow.
  # zram gets a higher priority than the disk swap partition, so it is used first.
  zramSwap.enable = true;

  # Webserver
  services.nginx = {
    enable = true;

    # Use recommended settings, except for security
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
    recommendedProxySettings = true;

    # Add virtual hosts:
    virtualHosts = {
      # Syncthing
      "syncthing.local.${config.networking.domain}" = {
        basicAuthFile = "/var/www/.htpasswd";
        enableACME = false;
        forceSSL = false;
        root = "/var/www";
        locations."/".extraConfig = ''
          proxy_pass http://127.0.0.1:8384;
          proxy_set_header Host localhost;
        '';
      };
    };
  };

  # Syncthing
  services.syncthing = {
    enable = true;
    user = "syncthing";
    dataDir = "/home/syncthing";    # Default folder for new synced folders
    openDefaultPorts = true;
    overrideDevices = false;
    overrideFolders = false;
  };

  # Home assistant
  services.home-assistant = {
    enable = true;
    extraComponents = [
      # Components required to complete the onboarding
      "esphome"
      "met"
      "radio_browser"
      "wiz"
      "mqtt"
      # Recommended for fast zlib compression
      # https://www.home-assistant.io/integrations/isal
      "isal"
      "zha"
      "roborock"
      # MCP server at /api/mcp for OpenClaw (Astra) on hetzner. Added once
      # in the UI (Devices & services > Model Context Protocol Server); it
      # only exposes entities exposed to Assist.
      "mcp_server"
    ];
    extraPackages = python3Packages: with python3Packages; [
      aiogithubapi
    ];
    config = {
      # Includes dependencies for a basic setup
      # https://www.home-assistant.io/integrations/default_config/
      default_config = {};
      # The http block (server_host ::1, trusted_proxies ::1, use_x_forwarded_for)
      # was migrated by HA 2026.11 into /var/lib/hass/.storage/http and is now
      # managed via Settings > System > Network. YAML http: is ignored.
    };
  };

  # Make home assistant accessible from remote server.
  systemd.services."home-assistant-reverse-tunnel" = {
    enable = true;
    description = "ssh tunnel to hetzner";
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      # NOTE: you MUST start ssh *without!* the -f (forking) switch, 
      # so that systemd can monitor it and detect when the tunnel goes down
      Type = "simple";
      # forward *local* port 8123 to port 8123 on the remote host
      ExecStart = "${pkgs.openssh}/bin/ssh root@${config.networking.domain} -o ServerAliveInterval=60 -o ExitOnForwardFailure=yes -N -T -R 8123:localhost:8123";
      # send an exit signal to the SSH master process that controls the tunnel
      ExecStop = "${pkgs.openssh}/bin/ssh arh -O exit -R 8123:localhost:8123";
      # see: https://www.freedesktop.org/software/systemd/man/systemd.service.html#TimeoutStartSec=
      TimeoutStartSec = 10;
      TimeoutStopSec = 10;
      Restart = "always";
      RestartSec = 10;

      # TODO: set the user name here; root will be used if unset
      # make sure the user has the correct ssh key or otherwise 
      # explicitly pass the key with `ssh -i /path/to/key/id_rsa   
      User = "root";
    };
    unitConfig = {
      Wants = "network-online.target";
      After = "network-online.target";
      StartLimitIntervalSec = 5;
      StartLimitBurst = 1;
    };
  };

  # Mosquitto
  services.mosquitto = {
    enable = true;
    listeners = [{
      address = "192.168.1.111";
      port = 1883;
      users = {
        raspi = {
          acl = [ "readwrite #" ];
          hashedPassword = "$7$101$eRA3nAXKFSAPYbm0$gt9pocgo51qwefZnE7fFbhBwvDgLMLT34PW73PyphK8Vnn6ExymMtf2kRdHEa1YBxmQXqkiwVjv/ZbyCm58fsA==";
        };
        hass = {
          acl = [ "readwrite #" ];
          hashedPassword = "$7$101$ODbExqxsFHIzL7hP$XJiyJujMJMN5JsdLoRs/VnHBiX/S8sDh2EMLJJn0dupbzbUs3y7bD8xWDria4bjQIXICDlV4C8WBI6GDP6cQAg==";
        };
        # radd runs on this host, so its password is generated locally
        # (see radd-mqtt-password below) and nobody needs to know it.
        radd = {
          acl = [ "readwrite #" ];
          passwordFile = raddMqttPasswordFile;
        };
      };
    }];
  };

  # Generate the radd MQTT password once; it survives rebuilds and reboots.
  systemd.services.radd-mqtt-password = {
    description = "Generate the MQTT password for radd";
    before = [ "mosquitto.service" "radd.service" ];
    requiredBy = [ "mosquitto.service" "radd.service" ];
    unitConfig.ConditionPathExists = "!${raddMqttPasswordFile}";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      UMask = "0077";
    };
    script = ''
      mkdir -p "$(dirname ${raddMqttPasswordFile})"
      ${pkgs.openssl}/bin/openssl rand -hex 32 > ${raddMqttPasswordFile}.tmp
      mv ${raddMqttPasswordFile}.tmp ${raddMqttPasswordFile}
    '';
  };

  # Radd
  services.radd = {
    enable = true;
    mqttPasswordFile = raddMqttPasswordFile;
    mqttBrokerUrl = "tcp://192.168.1.111:1883";
  };
  # radd exits if it cannot reach the MQTT broker, so start it after mosquitto,
  # and retry slowly enough that a short broker restart doesn't hit the start limit.
  systemd.services.radd = {
    after = [ "mosquitto.service" ];
    wants = [ "mosquitto.service" ];
    serviceConfig.RestartSec = 5;
  };

  # Firewall
  networking.firewall.allowedTCPPorts = [ 53 80 443 1883 ];
  networking.firewall.allowedUDPPorts = [ 53 ];

  # This value determines the NixOS release with which your system is to be
  # compatible, in order to avoid breaking some software such as database
  # servers. You should change this only after NixOS release notes say you
  # should.
  system.stateVersion = secrets.system.stateVersion; # Did you read the comment?
}
