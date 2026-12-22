# CI scratch disk, and the Docker daemon that runs the Forgejo Actions jobs on it.
#
# Everything CI writes (job containers and their volumes, the job image, the
# runner's action and cache-server caches) lives on /srv/ci:
#
#   ext4 (no journal, discard)   /srv/ci
#    └ dm-writecache "ci-disk"   write cache in RAM: /dev/ram0 (brd), 10 GiB
#       └ loop device            sparse file /var/lib/ci-disk/backing.img, up to 100 GiB
#
# - A sync only has to reach the RAM cache, so fsync-heavy CI work (dpkg, git,
#   Docker's own bookkeeping) no longer waits for the HDDs.
# - Blocks go to the file on disk when the cache is over 90 % full (oldest
#   first, down to 80 %), and after 24 hours at the latest (the kernel's
#   maximum for this setting).
# - Deleted files are discarded: their blocks leave the cache without being
#   written, and the sparse file shrinks again (the file is NOCOW, so btrfs
#   punches real holes).
# - Reads of blocks that are no longer cached come from the file, through the
#   kernel's normal page cache.
# - ci-disk-reclaim (hourly) gives the RAM disk's memory back once the cache
#   holds nothing anymore, e.g. 24 hours after the last CI job.
# - Scratch only: a sync is not durable here. The disk is recreated empty at
#   every boot and deleted at shutdown; CI rebuilds its image and caches.
#
# docker-ci is a second Docker daemon, separate from the apps' daemon, with its
# own socket (/run/docker-ci.sock, group docker-ci) and all its storage on
# /srv/ci. It does not manage the firewall (two daemons that do remove each
# other's rules); forgejo-runner.nix adds the NAT rule the CI network needs. Its
# default bridge is its own (docker-ci0): with --bridge=none, dockerd would
# delete the host's docker0, which belongs to the apps' daemon.
{ config, pkgs, lib, ... }:

let
  ramGiB = 10;
  diskGiB = 100;
  # The kernel's maximum for dm-writecache's max_age is 24 hours.
  maxAgeHours = 24;

  stateDir = "/var/lib/ci-disk";
  backingFile = "${stateDir}/backing.img";
  mountPoint = "/srv/ci";
  dmName = "ci-disk";
  ramDev = "/dev/ram0";
  socket = "/run/docker-ci.sock";

  # Default bridge of the CI daemon. Unused by jobs (they run in the "ci"
  # network, see forgejo-runner.nix), but dockerd needs one.
  # Also used by `docker build` (ci-image), which needs internet access.
  defaultBridge = {
    name = "docker-ci0";
    address = "172.31.1.1/24";
    subnet = "172.31.1.0/24";
  };

  tools = with pkgs; [ coreutils findutils util-linux kmod lvm2 e2fsprogs gnugrep ];

  # writecache <s = block device mode> <origin> <cache> <block size> <#args> <args>
  writecacheTable = loop: lib.concatStringsSep " " [
    "0 $(blockdev --getsz ${loop}) writecache s ${loop} ${ramDev} 4096 6"
    "high_watermark 90 low_watermark 80"
    "max_age ${toString (maxAgeHours * 3600 * 1000)}"
  ];

  teardown = pkgs.writeShellScript "ci-disk-teardown" ''
    set -u
    export PATH=${lib.makeBinPath tools}
    if mountpoint -q ${mountPoint}; then umount ${mountPoint}; fi
    if dmsetup info ${dmName} >/dev/null 2>&1; then dmsetup remove --retry ${dmName}; fi
    losetup -j ${backingFile} -n -O NAME | xargs -r -n1 losetup -d
    rm -f ${backingFile}
    # Give the RAM disk's memory back.
    if [ -b ${ramDev} ]; then blkdiscard -f ${ramDev}; fi
  '';
in {
  users.groups.docker-ci = { };

  systemd.services.ci-disk = {
    description = "CI scratch disk on ${mountPoint} (RAM write cache over a sparse file)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    path = tools;
    # A restart wipes the disk and everything on it: changes here apply at the
    # next boot, or after `systemctl restart ci-disk docker-ci` by hand.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStop = teardown;
    };
    script = ''
      set -euo pipefail
      ${teardown}   # leftovers of an earlier run, if any

      modprobe brd rd_nr=1 rd_size=${toString (ramGiB * 1024 * 1024)} max_part=0
      modprobe dm_writecache

      install -d -m 0700 ${stateDir}
      chattr +C ${stateDir}   # NOCOW: hole punching really frees space
      truncate -s ${toString diskGiB}G ${backingFile}
      loop=$(losetup --find --show --direct-io=on ${backingFile})

      dmsetup create ${dmName} --table "${writecacheTable "$loop"}"
      # One inode per 64 KiB: 1.6 M inodes, enough for images, workspaces and caches.
      mkfs.ext4 -q -F -O ^has_journal -i 65536 -L ci-disk /dev/mapper/${dmName}
      install -d ${mountPoint}
      mount -o discard,noatime /dev/mapper/${dmName} ${mountPoint}

      install -d -m 0710 ${mountPoint}/docker
      # The runner's caches (forgejo-runner.nix); the runner is in group docker-ci.
      install -d -m 2770 -g docker-ci ${mountPoint}/runner
    '';
  };

  # Hourly: once the cache holds no blocks anymore (everything written to the
  # file or deleted), empty the RAM disk so its memory goes back to the system.
  # flush_on_suspend writes out anything that arrives in between, so nothing is
  # lost even then.
  systemd.services.ci-disk-reclaim = {
    description = "Release the CI scratch disk's RAM once its cache is empty";
    after = [ "ci-disk.service" ];
    requisite = [ "ci-disk.service" ];
    path = tools;
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      # start length target error total free writeback reads read_hits writes ...
      read -r -a s <<< "$(dmsetup status ${dmName})"
      if [ "''${s[3]}" != 0 ]; then echo "writecache reports an error: ''${s[3]}"; exit 1; fi
      used=$(( s[4] - s[5] ))
      if [ "$used" -gt 0 ]; then echo "cache holds $used blocks, keeping it"; exit 0; fi
      if [ "''${s[9]}" -eq 0 ]; then echo "no writes since the last reset"; exit 0; fi

      table=$(dmsetup table ${dmName})
      dmsetup message ${dmName} 0 flush_on_suspend
      dmsetup suspend ${dmName}
      trap 'dmsetup resume ${dmName}' EXIT
      blkdiscard -f ${ramDev}
      # A fresh writecache instance finds zeroed metadata and starts empty.
      dmsetup reload ${dmName} --table "$table"
      dmsetup resume ${dmName}
      trap - EXIT
      echo "RAM cache emptied, its memory is released"
    '';
  };
  systemd.timers.ci-disk-reclaim = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5m";
    };
  };

  # Internet access for the default bridge (image builds). The CI daemon runs
  # with --iptables=false, so the masquerading rule is ours, in its own chain.
  networking.firewall.extraCommands = ''
    iptables -t nat -N ci-default-nat 2>/dev/null || true
    iptables -t nat -F ci-default-nat
    iptables -t nat -A ci-default-nat -s ${defaultBridge.subnet} ! -o ${defaultBridge.name} -j MASQUERADE
    iptables -t nat -C POSTROUTING -j ci-default-nat 2>/dev/null \
      || iptables -t nat -A POSTROUTING -j ci-default-nat
  '';
  networking.firewall.extraStopCommands = ''
    iptables -t nat -D POSTROUTING -j ci-default-nat 2>/dev/null || true
  '';

  systemd.services.docker-ci = {
    description = "Docker daemon for CI jobs (storage on ${mountPoint})";
    wantedBy = [ "multi-user.target" ];
    bindsTo = [ "ci-disk.service" ];
    after = [ "ci-disk.service" "network.target" ];
    # Restarting it kills running CI jobs: changes apply at the next boot, or
    # after a restart by hand.
    restartIfChanged = false;
    path = [ pkgs.iproute2 ];
    preStart = ''
      ip link show ${defaultBridge.name} >/dev/null 2>&1 \
        || ip link add ${defaultBridge.name} type bridge
      ip addr replace ${defaultBridge.address} dev ${defaultBridge.name}
      ip link set ${defaultBridge.name} up
    '';
    serviceConfig = {
      Type = "notify";
      ExecStart = lib.concatStringsSep " " [
        "${config.virtualisation.docker.package}/bin/dockerd"
        "--host unix://${socket}"
        "--group docker-ci"
        "--data-root ${mountPoint}/docker"
        "--exec-root /run/docker-ci"
        "--pidfile /run/docker-ci/docker.pid"
        "--storage-driver overlay2"
        "--bridge ${defaultBridge.name}"
        "--iptables=false"
        "--ip6tables=false"
      ];
      ExecReload = "${pkgs.procps}/bin/kill -s HUP $MAINPID";
      # As in the NixOS docker module.
      Delegate = true;
      KillMode = "process";
      LimitNOFILE = 1048576;
      LimitNPROC = "infinity";
      LimitCORE = "infinity";
      TasksMax = "infinity";
      TimeoutStartSec = 0;
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
}
