{ config, pkgs, ... }:
let
  disk = "/dev/disk/by-id/wwn-0x5000c500f740fcf0";
  localBackupIO = {
    IOReadBandwidthMax = "${disk} 8M";
    IOWriteBandwidthMax = "${disk} 6M";
    IOReadIOPSMax = "${disk} 30";
    IOWriteIOPSMax = "${disk} 20";
  };
in {
  systemd.timers."backup-daily" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      Unit = "backup-daily.service";
    };
  };
  
  systemd.timers."backup-weekly" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      Persistent = true;
      Unit = "backup-weekly.service";
    };
  };
  
  systemd.timers."backup-monthly" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
      Unit = "backup-monthly.service";
    };
  };
  
  systemd.timers."backup-yearly" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "yearly";
      Persistent = true;
      Unit = "backup-yearly.service";
    };
  };

  systemd.timers."backup-prune" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      Unit = "backup-prune.service";
    };
  };

  systemd.services."backup-daily" = {
    script = ''
      set -euo pipefail
      readonly remote="${config.networking.domain}"
      # Read the completed-snapshot pointer exactly once. Every subsequent
      # remote operation uses the resulting immutable dated path.
      snapshot=$(${pkgs.openssh}/bin/ssh "$remote" readlink -e -- /backup/latest)
      if [[ ! "$snapshot" =~ ^/backup/daily/([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
        echo "Remote latest pointer did not resolve to a dated snapshot" >&2
        exit 1
      fi
      date_name=''${BASH_REMATCH[1]}
      base=/backup/daily
      dest="$base/$date_name"
      mkdir -p "$base"
      if [[ -f "$dest/.local-pull-complete" ]]; then
        echo "Already pulled $date_name"
        exit 0
      fi

      # Start with an empty destination for --link-dest. Reusing an
      # interrupted tree can change metadata shared with an older snapshot.
      work=/backup/incomplete-local-pull
      rm -rf -- "$work"
      mkdir "$work"
      link_args=()
      for prior in "$base"/????-??-??; do
        if [[ -d "$prior" && "$prior" < "$dest" ]]; then
          link_args=(--link-dest="$prior")
        fi
      done
      # Older deployments wrote directly into dated directories. Verify
      # those in place once before marking them complete.
      if [[ -d "$dest" ]]; then
        work="$dest"
      fi
      echo "Pulling $remote:$snapshot into $dest"
      ${pkgs.rsync}/bin/rsync -a --stats --delete --exclude=/.local-pull-complete \
        -e ${pkgs.openssh}/bin/ssh "''${link_args[@]}" "$remote:$snapshot/" "$work/"
      touch "$work/.local-pull-complete"
      if [[ "$work" != "$dest" ]]; then
        mv -T "$work" "$dest"
      fi
    '';
    serviceConfig = localBackupIO // {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.services."backup-weekly" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      ${pkgs.coreutils}/bin/mkdir -p "/backup/daily"
      readonly DATE="$(${pkgs.coreutils}/bin/date '+%G-%V')"
      readonly BACKUP_DIR="/backup/weekly/$DATE"
      readonly SOURCE_SUBDIR="$(${pkgs.coreutils}/bin/ls -t /backup/daily | ${pkgs.gnugrep}/bin/grep -v 'latest' | sed '6q;d')"
      readonly SOURCE_DIR="/backup/daily/$SOURCE_SUBDIR"

      if [ -n "$SOURCE_SUBDIR" ]; then
        ${pkgs.coreutils}/bin/mkdir -p "/backup/weekly"
        ${pkgs.coreutils}/bin/cp -al "$SOURCE_DIR" "$BACKUP_DIR"
      else
        echo "Skipping weekly backup as there are not enough daily backups yet"
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.services."backup-monthly" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      ${pkgs.coreutils}/bin/mkdir -p "/backup/weekly"
      readonly DATE="$(${pkgs.coreutils}/bin/date '+%Y-%m')"
      readonly BACKUP_DIR="/backup/monthly/$DATE"
      readonly SOURCE_SUBDIR="$(${pkgs.coreutils}/bin/ls -t /backup/weekly | ${pkgs.gnugrep}/bin/grep -v 'latest' | sed '4q;d')"
      readonly SOURCE_DIR="/backup/weekly/$SOURCE_SUBDIR"

      if [ -n "$SOURCE_SUBDIR" ]; then
        ${pkgs.coreutils}/bin/mkdir -p "/backup/monthly"
        ${pkgs.coreutils}/bin/cp -al "$SOURCE_DIR" "$BACKUP_DIR"
      else
        echo "Skipping monthly backup as there are not enough weekly backups yet"
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.services."backup-yearly" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      ${pkgs.coreutils}/bin/mkdir -p "/backup/monthly"
      readonly DATE="$(${pkgs.coreutils}/bin/date '+%Y')"
      readonly BACKUP_DIR="/backup/yearly/$DATE"
      readonly SOURCE_SUBDIR="$(${pkgs.coreutils}/bin/ls -t /backup/monthly | ${pkgs.gnugrep}/bin/grep -v 'latest' | sed '12q;d')"
      readonly SOURCE_DIR="/backup/monthly/$SOURCE_SUBDIR"

      if [ -n "$SOURCE_SUBDIR" ]; then
        ${pkgs.coreutils}/bin/mkdir -p "/backup/yearly"
        ${pkgs.coreutils}/bin/cp -al "$SOURCE_DIR" "$BACKUP_DIR"
      else
        echo "Skipping yearly backup as there are not enough monthly backups yet"
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
    unitConfig = {
      OnSuccess = "backup-duperemove.service";
    };
  };

  systemd.services."backup-prune" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      readonly BACKUP_DIR="/backup"
      ${pkgs.coreutils}/bin/mkdir -p "/backup/daily" "/backup/weekly" "/backup/monthly"

      # Remove daily backups after one week
      ${pkgs.coreutils}/bin/ls -t /backup/daily | ${pkgs.coreutils}/bin/tail -n +8 | ${pkgs.findutils}/bin/xargs -Iä ${pkgs.coreutils}/bin/rm -rf /backup/daily/ä

      # Remove weekly backups after six weeks
      ${pkgs.coreutils}/bin/ls -t /backup/weekly | ${pkgs.coreutils}/bin/tail -n +7 | ${pkgs.findutils}/bin/xargs -Iä ${pkgs.coreutils}/bin/rm -rf /backup/weekly/ä

      # Remove monthly backups after fourteen months
      ${pkgs.coreutils}/bin/ls -t /backup/monthly | ${pkgs.coreutils}/bin/tail -n +15 | ${pkgs.findutils}/bin/xargs -Iä ${pkgs.coreutils}/bin/rm -rf /backup/monthly/ä

      # Never remove yearly backups
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  systemd.services."backup-duperemove" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail
      
      echo "Running duperemove"
      ${pkgs.coreutils}/bin/nice -n 10 ${pkgs.duperemove}/bin/duperemove -rhd --hashfile /backup/duperemove_hashfile /backup/yearly
    '';
    serviceConfig = localBackupIO // {
      Type = "oneshot";
      User = "root";
    };
  };
}