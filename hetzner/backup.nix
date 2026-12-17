{ lib, pkgs, ... }:
let
  sources = [
    "/home/syncthing:syncthing"
    "/syncthing_shared:syncthing_shared"
    "/var/lib/immich:immich"
    "/var/lib/nextcloud:nextcloud"
    "/var/lib/hass/backups:hass"
    "/var/lib/jellyfin:jellyfin"
    "/var/lib/private/actual:actual"
    "/var/lib/navidrome:navidrome"
    "/var/lib/reitti:reitti"
    "/var/lib/endurain:endurain"
    "/var/lib/audiobookshelf:audiobookshelf"
    "/var/lib/openclaw:openclaw"
    "/var/lib/opennutrition:opennutrition"
  ];

  # backup-daily and backup-daily-postgres pause a running duperemove: its
  # dedupe calls hold btrfs locks, and together with the daily rsync that
  # stalled the disk for hours (2026-12-13). A stopped process keeps its
  # state and continues where it was once resumed.
  systemctl = "${pkgs.systemd}/bin/systemctl";
  pauseDuperemove = "-${systemctl} kill --signal=SIGSTOP backup-duperemove.service";
  resumeDuperemove = "-${systemctl} kill --signal=SIGCONT backup-duperemove.service";
  # backup-daily-postgres runs (and resumes duperemove) only after a
  # successful backup-daily, so a failed one resumes it itself.
  resumeDuperemoveOnFailure = pkgs.writeShellScript "resume-duperemove-on-failure" ''
    if [ "$SERVICE_RESULT" != success ]; then
      ${systemctl} kill --signal=SIGCONT backup-duperemove.service || true
    fi
  '';
in {
  systemd.timers."backup-daily" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:00:00";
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

  systemd.timers."backup-duperemove" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Run on first Monday of every month at 04:30.
      OnCalendar = "Mon *-*-1..7 04:30:00";
      Persistent = true;
      Unit = "backup-duperemove.service";
    };
  };

  systemd.services."backup-daily" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      readonly SOURCE_CONFIGS=(${lib.escapeShellArgs sources})

      readonly DATE="''$(${pkgs.coreutils}/bin/date '+%Y-%m-%d')"
      readonly BACKUP_DIR="/backup/daily/$DATE"
      # Built here and moved into /backup/daily only once complete, so a
      # failed or repeated run never leaves a half-done daily backup behind.
      readonly WORK_DIR="/backup/incomplete/$DATE"

      # Unchanged files are hard-linked against the newest previous backup,
      # never against the live files: a hard link to a live file is not a
      # copy, since in-place edits of the live file would change the backup.
      # Only backups marked .independent qualify. Backups made before this
      # rule (until 2026-12) are themselves hard links to the live files.
      # Without a qualifying previous backup, a directory is seeded with
      # reflink copies of the live files instead (same btrfs filesystem): they
      # share disk blocks with the live files, but btrfs copies on write, so
      # in-place edits of a live file do not change the backup.
      PREV_DIR=""
      for NAME in $(${pkgs.coreutils}/bin/ls -r /backup/daily 2>/dev/null); do
        if [ "$NAME" != "$DATE" ] && [ -e "/backup/daily/$NAME/.independent" ]; then
          PREV_DIR="/backup/daily/$NAME"
          break
        fi
      done
      ${pkgs.coreutils}/bin/echo "Hard-linking unchanged files against: ''${PREV_DIR:-nothing, seeding with reflink copies}"

      # Leftovers of failed earlier runs.
      ${pkgs.coreutils}/bin/rm -rf /backup/incomplete
      ${pkgs.coreutils}/bin/mkdir -p "$WORK_DIR"

      # Rsync
      for SOURCE_CONFIG in "''${SOURCE_CONFIGS[@]}"; do
        readarray -d ":" -t SOURCE_TARGET <<< "$SOURCE_CONFIG"
        SOURCE_DIR=''${SOURCE_TARGET[0]}
        TARGET_DIR=$(echo "''${SOURCE_TARGET[1]}" | ${pkgs.findutils}/bin/xargs)
        ${pkgs.coreutils}/bin/echo "Backing up $SOURCE_DIR to $TARGET_DIR"

        LINK_ARGS=()
        if [ -n "$PREV_DIR" ] && [ -d "$PREV_DIR/$TARGET_DIR" ]; then
          LINK_ARGS=(--link-dest "$PREV_DIR/$TARGET_DIR/")
        else
          ${pkgs.coreutils}/bin/echo "Seeding $TARGET_DIR with reflink copies"
          # Files may change or vanish meanwhile; rsync below fixes that up.
          ${pkgs.coreutils}/bin/cp -a --reflink=always "''${SOURCE_DIR}/." "''${WORK_DIR}/''${TARGET_DIR}/" || true
        fi

        set +e
        ${pkgs.rsync}/bin/rsync -a --exclude "_nobackup" --delete --delete-excluded "''${LINK_ARGS[@]}" "''${SOURCE_DIR}/" "''${WORK_DIR}/''${TARGET_DIR}"
        RET=$?
        set -e

        if [ $RET -eq 24 ]; then
          RET=0
        fi
        if [ $RET -ne 0 ]; then
          ${pkgs.coreutils}/bin/echo "rsync failed with exit code $RET"
          exit $RET
        fi
      done

      ${pkgs.python3}/bin/python3 ${./backup-fix-symlinks.py} "$WORK_DIR" "$PREV_DIR" "''${SOURCE_CONFIGS[@]}"
      ${pkgs.coreutils}/bin/touch "$WORK_DIR/.independent"
      ${pkgs.coreutils}/bin/rm -rf "$BACKUP_DIR"
      ${pkgs.coreutils}/bin/mv "$WORK_DIR" "$BACKUP_DIR"

      # Prepare postgres folder
      ${pkgs.coreutils}/bin/mkdir -p "''${BACKUP_DIR}/postgres"
      ${pkgs.coreutils}/bin/chown postgres:postgres "''${BACKUP_DIR}/postgres"
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStartPre = pauseDuperemove;
      ExecStopPost = resumeDuperemoveOnFailure;
    };
    unitConfig = {
      OnSuccess = "backup-daily-postgres.service";
    };
  };

  systemd.services."backup-daily-postgres" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      readonly BACKUP_DIR=$(${pkgs.coreutils}/bin/ls "/backup/daily" | ${pkgs.coreutils}/bin/tail -n 1 | xargs -Iä ${pkgs.coreutils}/bin/echo -n /backup/daily/ä)
      ${pkgs.postgresql}/bin/pg_dumpall | ${pkgs.coreutils}/bin/split -b 2G --filter='${pkgs.gzip}/bin/gzip > $FILE.gz' - "''${BACKUP_DIR}/postgres/pg_dumpall.sql."
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      # "+": run as root, since User= is postgres.
      ExecStopPost = "+${resumeDuperemove}";
    };
    unitConfig = {
      OnSuccess = "backup-daily-move-latest.service";
    };
  };

  systemd.services."backup-daily-move-latest" = {
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      readonly BACKUP_DIR=$(${pkgs.coreutils}/bin/ls "/backup/daily" | ${pkgs.coreutils}/bin/tail -n 1 | xargs -Iä ${pkgs.coreutils}/bin/echo -n /backup/daily/ä)

      # Move latest pointer
      ${pkgs.coreutils}/bin/rm -f "/backup/latest"
      ${pkgs.coreutils}/bin/ln -s "''${BACKUP_DIR}" "/backup/latest"
    '';
    serviceConfig = {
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

  # Deduplicates only what is new: whole files whose content changed since
  # the previous monthly backup (everything else is a hard link of a file
  # deduplicated before), matched against the files hashed in earlier runs.
  # The first run, with no hash file yet, hashes the newest monthly backup in
  # full; each yearly backup is hashed in full once. Yearly backups are never
  # pruned, so their hashes keep old content matchable after the monthly
  # backups it was first hashed in are pruned. Only whole-file duplicates are
  # found (only_whole_files): far cheaper than block matching, and copied or
  # renamed files are what backups gain from.
  systemd.services."backup-duperemove" = {
    # A rebuild must not kill a dedupe run that may take hours.
    restartIfChanged = false;
    script = ''
      set -eu
      set -o errexit
      set -o nounset
      set -o pipefail

      # Started while a daily backup runs, it would not be paused.
      while ${systemctl} is-active --quiet backup-daily.service \
        || ${systemctl} is-active --quiet backup-daily-postgres.service; do
        ${pkgs.coreutils}/bin/sleep 60
      done

      readonly STATE_DIR="/backup/duperemove"
      readonly HASHFILE="$STATE_DIR/hashes.sqlite"
      readonly LIST="$STATE_DIR/files.txt"
      ${pkgs.coreutils}/bin/mkdir -p "$STATE_DIR"

      if [ ! -e "$HASHFILE" ]; then
        # The done-markers below describe what the hash file holds.
        ${pkgs.coreutils}/bin/rm -f "$STATE_DIR/done-monthly" "$STATE_DIR/done-yearly"
      fi
      ${pkgs.coreutils}/bin/touch "$STATE_DIR/done-yearly"

      MONTHLIES=()
      if [ -d /backup/monthly ]; then
        readarray -t MONTHLIES < <(${pkgs.coreutils}/bin/ls /backup/monthly | ${pkgs.coreutils}/bin/sort)
      fi
      SELECT_ARGS=()
      NEWEST=""
      if [ ''${#MONTHLIES[@]} -gt 0 ]; then
        NEWEST="''${MONTHLIES[-1]}"
        DONE="$(${pkgs.coreutils}/bin/cat "$STATE_DIR/done-monthly" 2>/dev/null || true)"
        if [ "$DONE" = "$NEWEST" ]; then
          echo "Monthly backup $NEWEST already deduplicated"
        elif [ ''${#MONTHLIES[@]} -gt 1 ] && [ "$DONE" = "''${MONTHLIES[-2]}" ]; then
          echo "Monthly backup $NEWEST: files changed since ''${MONTHLIES[-2]}"
          SELECT_ARGS+=(--new "/backup/monthly/$NEWEST" --prev "/backup/monthly/''${MONTHLIES[-2]}")
        else
          # First run, or a monthly backup was missed: its changes are
          # not in the hash file, so the newest one is hashed in full.
          echo "Monthly backup $NEWEST: all files"
          SELECT_ARGS+=(--full "/backup/monthly/$NEWEST")
        fi
      fi

      NEW_YEARLIES=()
      for DIR in /backup/yearly/*; do
        [ -d "$DIR" ] || continue
        if ! ${pkgs.gnugrep}/bin/grep -qxF "$DIR" "$STATE_DIR/done-yearly"; then
          echo "Yearly backup $DIR: all files"
          SELECT_ARGS+=(--full "$DIR")
          NEW_YEARLIES+=("$DIR")
        fi
      done

      if [ ''${#SELECT_ARGS[@]} -eq 0 ]; then
        echo "Nothing new to deduplicate"
        exit 0
      fi

      ${pkgs.python3}/bin/python3 ${./duperemove-select.py} "''${SELECT_ARGS[@]}" > "$LIST"
      echo "Running duperemove"
      ${pkgs.coreutils}/bin/nice -n 10 ${pkgs.duperemove}/bin/duperemove -dh \
        --dedupe-options=only_whole_files --hashfile "$HASHFILE" - < "$LIST"

      [ -z "$NEWEST" ] || echo "$NEWEST" > "$STATE_DIR/done-monthly"
      if [ ''${#NEW_YEARLIES[@]} -gt 0 ]; then
        printf '%s\n' "''${NEW_YEARLIES[@]}" >> "$STATE_DIR/done-yearly"
      fi
      ${pkgs.coreutils}/bin/rm -f "$LIST"
    '';
    serviceConfig = {
      # No I/O bandwidth or IOPS cap: capped at 30 read IOPS, the dedupe
      # phase managed about 90 duplicate groups an hour, since every dedupe
      # call waits on the cap while holding btrfs locks. Uncapped (tested
      # 2026-12-16) it did 1,000-2,000 groups a minute while btrfs commits
      # stayed under 10 s and other services waited on I/O mostly under 5%
      # of the time. nice (also lowering its I/O priority) and the pause
      # during the daily backup keep it out of the way.
      Type = "oneshot";
      User = "root";
    };
  };
}