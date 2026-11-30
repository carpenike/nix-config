{ config, pkgs, lib, ... }:

let
  serviceEnabled =
    (config.modules.services.postgresql.enable or false)
    || (config.services.postgresql.enable or false);
  postgresqlDataDir = config.services.postgresql.dataDir;
  postgresqlPackage = config.services.postgresql.finalPackage;
  hardenedServiceConfig = {
    ProtectSystem = "full";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    LockPersonality = true;
    RestrictSUIDSGID = true;
    RestrictRealtime = true;
    KeyringMode = "private";
    UMask = "0077";
    CapabilityBoundingSet = "";
    SystemCallArchitectures = "native";
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    MemoryDenyWriteExecute = true;
  };

  # Restart policy for pgBackRest backup units.
  #
  # WORKAROUND (2026-05-08): pgBackRest occasionally hits transient NFS
  # write/sync coherency errors against /mnt/nas-postgresql, observed as:
  #   ERROR [073]: unable to sync missing path '.../pg_dynshmem'
  #   ERROR [061]: unable to remove path '.../base/<oid>': Directory not empty
  # These are intermittent (~once a week per pgBackRest's main-backup.log,
  # 22 lifetime [073] occurrences). Without a restart policy, a single failure
  # wipes out the entire daily full backup until 02:00 the next night, which
  # was triggering PgBackRestFullBackupStale alerts.
  #
  # Settings rationale:
  #   Restart=on-failure   - retry on any non-zero exit (NFS error class)
  #   RestartSec=15min     - long enough for transient NFS issues to clear,
  #                          short enough to recover within the same backup window
  #   StartLimitBurst=3    - cap retries to 3 per StartLimitIntervalSec window
  #   StartLimitIntervalSec=2h - if 3 retries fail in 2h, surface the failure
  #                              instead of looping forever (the OnFailure
  #                              alerts and PgBackRestFullBackupStale will fire)
  #
  # Tracked in docs/workarounds.md.
  retryPolicy = {
    Restart = "on-failure";
    RestartSec = "15min";
    StartLimitBurst = 3;
    StartLimitIntervalSec = "2h";
  };

  # Low CPU priority: forge's i9-9900K has little thermal headroom, and these
  # jobs should yield to interactive services rather than compete with them.
  backupResourceConfig = {
    CPUWeight = 20;
    CPUSchedulingPolicy = "batch";
    IOWeight = 50;
    MemoryHigh = "1G";
    MemoryMax = "2G";
    Nice = 10;
    TimeoutStartSec = "8h";
  };

  expireResourceConfig = backupResourceConfig // {
    TimeoutStartSec = "12h";
  };

  backupLockScript = ''
    BACKUP_LOCK="/run/postgresql/pgbackrest-backup.lock"
    exec 9>"$BACKUP_LOCK"
    echo "[$(date -Iseconds)] Waiting for exclusive pgBackRest backup lock..."
    ${pkgs.util-linux}/bin/flock 9
  '';

  restoreDrillRoot = "/var/lib/postgresql/.restore-drill";

  mkRestoreDrillService = repo:
    let
      repoString = toString repo;
      serviceName = "pgbackrest-restore-drill-repo${repoString}";
      restoreRoot = "${restoreDrillRoot}/repo${repoString}";
      metricsFile = "/var/lib/node_exporter/textfile_collector/${serviceName}.prom";
      socketDir = "/run/${serviceName}";
    in
    {
      description = "Disposable pgBackRest restore drill from repo${repoString}";
      after = [ "pgbackrest-config-generator.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "pgbackrest-config-generator.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.jq pkgs.util-linux ];
      unitConfig.RequiresMountsFor = [ restoreDrillRoot ] ++ lib.optionals (repo == 1) [ "/mnt/nas-postgresql" ];
      serviceConfig = hardenedServiceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        RuntimeDirectory = serviceName;
        RuntimeDirectoryMode = "0700";
        ProtectSystem = "strict";
        ReadWritePaths = [
          restoreDrillRoot
          "/run/postgresql"
          "/var/lib/node_exporter/textfile_collector"
          "/var/lib/pgbackrest/spool"
          "/var/log/pgbackrest"
        ];
        CPUWeight = 25;
        IOWeight = 25;
        MemoryHigh = "2G";
        MemoryMax = "4G";
        Nice = 10;
        TimeoutStartSec = "8h";
        TimeoutStopSec = "5m";
        IPAddressDeny = [ "169.254.169.254" ];
      };
      script = ''
        set -euo pipefail

        repo="${repoString}"
        restore_root="${restoreRoot}"
        pgdata="$restore_root/pgdata"
        socket_dir="${socketDir}"
        postgres_log="$socket_dir/postgresql.log"
        metrics_file="${metricsFile}"
        port=55432
        start_epoch=$(date +%s)
        backup_label="unknown"
        backup_stop_epoch=0
        server_version_num=0
        database_count=0

        safe_remove_restore_root() {
          if [[ "$restore_root" != "${restoreRoot}" ]]; then
            echo "Refusing to remove unexpected restore path: $restore_root" >&2
            return 1
          fi
          rm -rf -- "$restore_root"
        }

        write_metrics() {
          local status="$1"
          local end_epoch="$2"
          local duration="$3"
          local last_success=0
          local metrics_temp="$metrics_file.tmp.$$"

          if [[ -r "$metrics_file" ]]; then
            last_success=$(awk '/^pgbackrest_restore_drill_last_success_timestamp_seconds/ {print $2}' "$metrics_file" | tail -n 1)
          fi
          [[ "$last_success" =~ ^[0-9]+$ ]] || last_success=0
          if (( status == 1 )); then
            last_success="$end_epoch"
          fi

          {
            echo "# HELP pgbackrest_restore_drill_status Result of the latest restore drill (1=success, 0=failure)."
            echo "# TYPE pgbackrest_restore_drill_status gauge"
            echo "pgbackrest_restore_drill_status{repo=\"$repo\"} $status"
            echo "# HELP pgbackrest_restore_drill_duration_seconds Duration of the latest restore drill."
            echo "# TYPE pgbackrest_restore_drill_duration_seconds gauge"
            echo "pgbackrest_restore_drill_duration_seconds{repo=\"$repo\"} $duration"
            echo "# HELP pgbackrest_restore_drill_last_attempt_timestamp_seconds Timestamp of the latest restore drill attempt."
            echo "# TYPE pgbackrest_restore_drill_last_attempt_timestamp_seconds gauge"
            echo "pgbackrest_restore_drill_last_attempt_timestamp_seconds{repo=\"$repo\"} $end_epoch"
            echo "# HELP pgbackrest_restore_drill_last_success_timestamp_seconds Timestamp of the latest successful restore drill."
            echo "# TYPE pgbackrest_restore_drill_last_success_timestamp_seconds gauge"
            echo "pgbackrest_restore_drill_last_success_timestamp_seconds{repo=\"$repo\"} $last_success"
            echo "# HELP pgbackrest_restore_drill_backup_timestamp_seconds Completion timestamp of the backup validated by the latest drill."
            echo "# TYPE pgbackrest_restore_drill_backup_timestamp_seconds gauge"
            echo "pgbackrest_restore_drill_backup_timestamp_seconds{repo=\"$repo\"} $backup_stop_epoch"
            echo "# HELP pgbackrest_restore_drill_server_version_num PostgreSQL server version validated by the latest drill."
            echo "# TYPE pgbackrest_restore_drill_server_version_num gauge"
            echo "pgbackrest_restore_drill_server_version_num{repo=\"$repo\"} $server_version_num"
            echo "# HELP pgbackrest_restore_drill_database_count Connectable databases validated by the latest drill."
            echo "# TYPE pgbackrest_restore_drill_database_count gauge"
            echo "pgbackrest_restore_drill_database_count{repo=\"$repo\"} $database_count"
          } > "$metrics_temp"

          chmod 0644 "$metrics_temp" || return 1
          mv -f "$metrics_temp" "$metrics_file" || return 1
        }

        cleanup() {
          local exit_code=$?
          local cleanup_failed=0
          local end_epoch
          local duration
          local status=0

          trap - EXIT INT TERM
          set +e

          if [[ -d "$pgdata" ]] && pg_ctl -D "$pgdata" status >/dev/null 2>&1; then
            echo "[$(date -Iseconds)] Stopping disposable PostgreSQL instance..."
            if ! pg_ctl -D "$pgdata" -m fast -t 120 stop; then
              pg_ctl -D "$pgdata" -m immediate -t 60 stop || cleanup_failed=1
            fi
          fi

          safe_remove_restore_root || cleanup_failed=1

          if (( exit_code == 0 && cleanup_failed != 0 )); then
            exit_code=1
          fi

          end_epoch=$(date +%s)
          duration=$((end_epoch - start_epoch))
          if (( exit_code == 0 )); then
            status=1
          fi
          write_metrics "$status" "$end_epoch" "$duration" || exit_code=1

          if (( exit_code == 0 )); then
            echo "[$(date -Iseconds)] Repo$repo restore drill passed in ''${duration}s"
          else
            echo "[$(date -Iseconds)] Repo$repo restore drill failed after ''${duration}s" >&2
          fi
          exit "$exit_code"
        }

        trap cleanup EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM

        ${backupLockScript}

        if [[ -d "$pgdata" ]] && pg_ctl -D "$pgdata" status >/dev/null 2>&1; then
          echo "A previous drill PostgreSQL instance is still running from $pgdata" >&2
          exit 1
        fi

        safe_remove_restore_root
        install -d -m 0700 "$restore_root" "$pgdata"

        backup_json=$(pgbackrest --stanza=main --repo="$repo" --output=json info)
        backup_label=$(jq -er '.[0].backup[-1].label' <<< "$backup_json")
        backup_size=$(jq -er '.[0].backup[-1].info.size' <<< "$backup_json")
        backup_stop_epoch=$(jq -er '.[0].backup[-1].timestamp.stop' <<< "$backup_json")
        available_bytes=$(df -B1 --output=avail "$restore_root" | tail -n 1 | tr -d ' ')
        required_bytes=$((backup_size + backup_size / 4 + 1073741824))

        if (( available_bytes < required_bytes )); then
          echo "Insufficient scratch capacity: need $required_bytes bytes, have $available_bytes" >&2
          exit 1
        fi

        echo "[$(date -Iseconds)] Restoring $backup_label from repo$repo into $pgdata..."
        pgbackrest \
          --stanza=main \
          --repo="$repo" \
          --pg1-path="$pgdata" \
          --archive-mode=off \
          --process-max=2 \
          --log-level-console=info \
          restore

        grep -F -- "--repo=$repo" "$pgdata/postgresql.auto.conf" >/dev/null
        grep -Eq "^[[:space:]]*archive_mode[[:space:]]*=[[:space:]]*'?off'?" "$pgdata/postgresql.auto.conf"

        postgres_options="-c listen_addresses= -c port=$port -c unix_socket_directories='$socket_dir' -c hba_file='$pgdata/pg_hba.conf' -c ident_file='$pgdata/pg_ident.conf' -c archive_mode=off -c ssl=off -c logging_collector=off -c log_destination=stderr -c shared_buffers=256MB -c default_transaction_read_only=on"

        echo "[$(date -Iseconds)] Starting isolated PostgreSQL recovery..."
        if ! pg_ctl -D "$pgdata" -l "$postgres_log" -t 1800 -o "$postgres_options" start; then
          tail -n 100 "$postgres_log" >&2 || true
          exit 1
        fi

        recovery_deadline=$((SECONDS + 1800))
        while true; do
          in_recovery=$(psql -X -h "$socket_dir" -p "$port" -U postgres -d template1 -Atqc 'SELECT pg_is_in_recovery()' 2>/dev/null || true)
          if [[ "$in_recovery" == "f" ]]; then
            break
          fi
          if (( SECONDS >= recovery_deadline )); then
            echo "PostgreSQL did not complete archive recovery within 1800 seconds" >&2
            tail -n 100 "$postgres_log" >&2 || true
            exit 1
          fi
          sleep 5
        done

        server_version_num=$(psql -X -h "$socket_dir" -p "$port" -U postgres -d template1 -Atqc 'SHOW server_version_num')
        if (( server_version_num < 170000 || server_version_num >= 180000 )); then
          echo "Unexpected restored PostgreSQL version: $server_version_num" >&2
          exit 1
        fi

        mapfile -t databases < <(
          psql -X -h "$socket_dir" -p "$port" -U postgres -d template1 -Atqc \
            'SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY datname'
        )
        database_count="''${#databases[@]}"
        if (( database_count == 0 )); then
          echo "No connectable non-template databases found in restored cluster" >&2
          exit 1
        fi

        for database in "''${databases[@]}"; do
          echo "[$(date -Iseconds)] Validating database: $database"
          psql -X -v ON_ERROR_STOP=1 -h "$socket_dir" -p "$port" -U postgres -d "$database" \
            -Atqc 'SELECT count(*) FROM pg_catalog.pg_class' >/dev/null
        done

        echo "[$(date -Iseconds)] Validated PostgreSQL $server_version_num, $database_count databases, backup $backup_label"
      '';
    };
in
{
  # pgBackRest - PostgreSQL Backup & Recovery
  # Replaces custom pg-backup-scripts with industry-standard tooling
  environment.systemPackages = [ pkgs.pgbackrest pkgs.acl ];

  # pgBackRest configuration
  # Industry-standard dual-repository setup with full PITR capability on both repos
  #
  # WAL archiving strategy:
  # - Repo1 (NFS): Fast local backups + continuous WAL archiving
  #   * 7-day retention
  #   * Point-in-Time Recovery (PITR) capable
  #   * Primary recovery source (fastest)
  #
  # - Repo2 (Cloudflare R2): Offsite DR + continuous WAL archiving
  #   * Weekly full (Sunday 03:00) + daily incremental, 2 fulls kept
  #   * WAL kept back to the 7th-newest backup (about 7 days of PITR);
  #     older backups stay restorable to their end point
  #   * Was a daily full with 7 kept; nas-1 (repo1) is the primary copy, so
  #     the offsite copy only needs to survive losing the house (2026-11-30)
  #   * Point-in-Time Recovery (PITR) capable
  #   * Geographic redundancy
  #   * Cost-effective (R2 has zero egress fees)
  #
  # Archive-async with local spool ensures WAL archiving continues even if repos are temporarily unavailable
  # Single unified pgBackRest configuration for both repositories
  # - Repo1 (NFS): Primary for fast local recovery with PITR
  # - Repo2 (R2/S3): Offsite DR with full PITR capability
  #
  # CRITICAL: R2 credentials MUST be in the config file for archive_command to work
  # The PostgreSQL archiver process reads /etc/pgbackrest.conf and does NOT have
  # access to environment variables set in backup scripts or systemd services.
  # To keep a single source of truth, all runtime services now rely solely on the
  # generated /etc/pgbackrest.conf and never export AWS credentials directly.
  #
  # We generate this config file from a template that includes placeholders,
  # then use a systemd service to substitute the actual credentials at runtime.
  # Weekly pgBackRest check jobs and async spool metrics provide early warnings
  # when repositories degrade or the archive queue begins to grow.
  environment.etc."pgbackrest.conf.template".text = ''
      [global]
      # Repo1 (NFS) - Primary for WAL archiving and local backups
      repo1-path=/mnt/nas-postgresql/pgbackrest
      repo1-retention-full=7
    repo1-retention-archive=7

      # Repo2 (Cloudflare R2) - Offsite DR with PITR capability
      # Now includes WAL archiving for complete offsite PITR
      repo2-type=s3
      repo2-path=/forge-pgbackrest
      repo2-s3-bucket=${config.my.r2.bucket}
      repo2-s3-endpoint=${config.my.r2.endpoint}
      repo2-s3-region=auto
      repo2-s3-uri-style=path
      repo2-retention-full=2
      repo2-retention-archive-type=incr
      repo2-retention-archive=7
      # Credentials are allowlisted through envsubst at runtime.
      repo2-s3-key=$AWS_ACCESS_KEY_ID
      repo2-s3-key-secret=$AWS_SECRET_ACCESS_KEY

      # Global archive settings (apply to all repositories with archiving enabled)
      # Archive async with local spool to decouple DB availability from repos
      # If repos are down, archive_command succeeds by writing to local spool
      # Background process flushes to repos when they are available
      archive-async=y
      spool-path=/var/lib/pgbackrest/spool
      # About 40 hours at forge's observed average WAL generation rate.
      archive-push-queue-max=17179869184

      # Other global settings
      process-max=2
      log-level-console=info
      log-level-file=detail
      start-fast=y
      delta=y
      compress-type=lz4
      compress-level=3
      # Increase I/O timeout for NFS repository operations (default 60s)
      # Helps with occasional NFS stale handle/timing issues during expire
      io-timeout=300

      [main]
      pg1-path=${postgresqlDataDir}
      pg1-port=5432
      pg1-user=postgres
  '';

  # Service to generate pgbackrest.conf with actual credentials from SOPS
  # Runs before PostgreSQL and preseed to ensure all pgBackRest operations have valid config
  systemd.services.pgbackrest-config-generator = {
    description = "Generate pgBackRest configuration with R2 credentials";
    wantedBy = [ "multi-user.target" ];
    before = [ "postgresql.service" "postgresql-preseed.service" ];
    restartTriggers = [ config.environment.etc."pgbackrest.conf.template".source ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      EnvironmentFile = config.sops.secrets."restic/r2-prod-env".path;
      ExecStart = pkgs.writeShellScript "generate-pgbackrest-conf" ''
        set -euo pipefail

        if [[ -z "$AWS_ACCESS_KEY_ID" || -z "$AWS_SECRET_ACCESS_KEY" ]]; then
          echo "R2 credentials are missing" >&2
          exit 1
        fi

        temp_config="$(${pkgs.coreutils}/bin/mktemp /etc/.pgbackrest.conf.XXXXXX)"
        trap '${pkgs.coreutils}/bin/rm -f "$temp_config"' EXIT

        ${pkgs.gettext}/bin/envsubst '$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY' \
          < /etc/pgbackrest.conf.template \
          > "$temp_config"

        # Set secure permissions (postgres user needs to read this)
        ${pkgs.coreutils}/bin/chmod 640 "$temp_config"
        ${pkgs.coreutils}/bin/chown postgres:postgres "$temp_config"
        ${pkgs.coreutils}/bin/mv -f "$temp_config" /etc/pgbackrest.conf
        trap - EXIT

        if ${pkgs.gnugrep}/bin/grep -q '\$AWS_' /etc/pgbackrest.conf; then
          echo "Generated pgBackRest configuration contains unsubstituted credential placeholders" >&2
          exit 1
        fi
        ${pkgs.util-linux}/bin/runuser -u postgres -- ${pkgs.coreutils}/bin/test -r /etc/pgbackrest.conf

        echo "Generated /etc/pgbackrest.conf with R2 credentials"
      '';
    };
  };

  # Declaratively manage pgBackRest repository directory and metrics file
  # Format: Type, Path, Mode, User, Group, Age, Argument
  # This ensures directories/files exist on boot with correct ownership/permissions
  systemd.tmpfiles.rules = [
    "d /mnt/nas-postgresql/pgbackrest 0750 postgres postgres - -"
    # Create local spool directory for async WAL archiving
    # Critical: Allows archive_command to succeed even when NFS is down
    "d /var/lib/pgbackrest 0750 postgres postgres - -"
    "d /var/lib/pgbackrest/spool 0750 postgres postgres - -"
    # Create pgBackRest log directory
    "d /var/log/pgbackrest 0750 postgres postgres - -"
    # Create systemd journal directory with correct permissions for persistent storage
    # Mode 2755 sets setgid bit so files inherit systemd-journal group
    "d /var/log/journal 2755 root systemd-journal - -"
    # Ensure textfile_collector directory exists before creating metrics file
    # Mode 0775 allows node-exporter group members to write metrics files
    "d /var/lib/node_exporter/textfile_collector 0775 node-exporter node-exporter - -"
    # Create metrics file at boot with correct ownership so postgres user can write to it
    # and node-exporter group can read it. Type "f" creates the file if it doesn't exist.
    "f /var/lib/node_exporter/textfile_collector/pgbackrest.prom 0644 postgres node-exporter - -"
    # Create metrics file for the post-preseed service
    "f /var/lib/node_exporter/textfile_collector/postgresql_postpreseed.prom 0644 postgres node-exporter - -"
    "d ${restoreDrillRoot} 0700 postgres postgres - -"
    "f /run/postgresql/pgbackrest-backup.lock 0600 postgres postgres - -"
    "f /var/lib/node_exporter/textfile_collector/pgbackrest-restore-drill-repo1.prom 0644 postgres node-exporter - -"
    "f /var/lib/node_exporter/textfile_collector/pgbackrest-restore-drill-repo2.prom 0644 postgres node-exporter - -"
    # Note: /var/lib/postgresql directory created by zfs-service-datasets.service with proper ownership
  ];

  # pgBackRest systemd services
  # Note: repo2 configuration defined in top-level let block as repo2Flags and repo2EnvVars
  systemd.services = {
    # Stanza creation (runs once at setup)
    pgbackrest-stanza-create = {
      description = "pgBackRest stanza initialization";
      after = [ "postgresql-readiness-wait.service" "postgresql-preseed.service" ];
      wants = [ "postgresql-readiness-wait.service" "postgresql-preseed.service" ];
      requires = [ "postgresql-readiness-wait.service" "postgresql-preseed.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage ];
      serviceConfig = hardenedServiceConfig // backupResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        RemainAfterExit = true;
      };
      # Add NFS mount dependency
      unitConfig = {
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
      };
      script = ''
        set -euo pipefail

        # Directory is managed by systemd.tmpfiles.rules
        # This service handles three scenarios:
        # 1. Fresh install: Creates new stanza
        # 2. After pre-seed restore: Validates existing stanza matches restored DB
        # 3. Disaster recovery: Force recreates stanza when metadata conflicts

        echo "[$(date -Iseconds)] Creating pgBackRest stanza 'main' for both repos (NFS + R2)..."

        # Surface preseed context in logs when validating restored clusters.
        if [ -f "/var/lib/postgresql/.preseed-completed" ]; then
          echo "[$(date -Iseconds)] Preseed marker detected - this is a disaster recovery scenario"
        fi

        # Try to create/upgrade stanza to handle both fresh install and disaster recovery
        echo "[$(date -Iseconds)] Attempting stanza creation for both repositories..."

        # Capture output for better error logging
        # Try creating stanza for both repos first (ideal path)
        # Repo2 configuration now in /etc/pgbackrest.conf
        if ! output=$(pgbackrest --stanza=main stanza-create 2>&1); then
          echo "[$(date -Iseconds)] Initial stanza creation for both repos failed, checking if upgrade is needed or repo2 is unavailable..."
          echo "--- pgbackrest stanza-create output ---"
          echo "$output"
          echo "---------------------------------------"

          # Check if this is a database system identifier mismatch (error 028)
          # This happens after disaster recovery when database was rebuilt but stanza exists
          if pgbackrest --stanza=main info >/dev/null 2>&1; then
            echo "[$(date -Iseconds)] Stanza exists but database mismatch detected - upgrading stanza"

            if ! upgrade_output=$(pgbackrest --stanza=main stanza-upgrade 2>&1); then
              echo "[$(date -Iseconds)] ERROR: Stanza upgrade failed"
              echo "--- pgbackrest stanza-upgrade output ---"
              echo "$upgrade_output"
              echo "------------------------------------------"
              exit 1
            fi
            echo "[$(date -Iseconds)] Stanza upgrade successful - database now matches backup metadata"
          else
            echo "[$(date -Iseconds)] CRITICAL: Failed to create the stanza for all required repositories."
            echo "[$(date -Iseconds)] WAL archiving is not fully protected. Manual intervention is required."
            echo "[$(date -Iseconds)] Check NFS and R2 connectivity, credentials, and repository metadata."
            exit 1
          fi
        else
          echo "[$(date -Iseconds)] Successfully created stanzas for both repositories"
        fi

        echo "[$(date -Iseconds)] Running final configuration check..."
        # Use info command instead of check to avoid waiting for WAL archiving
        # check command has 60s timeout waiting for WAL segments which can fail after PostgreSQL restart
        # info command just verifies stanza configuration is valid
        # Repo2 configuration now in /etc/pgbackrest.conf
        pgbackrest --stanza=main info
        echo "[$(date -Iseconds)] Stanza configuration verified successfully for both repositories"
      '';
      wantedBy = [ "multi-user.target" ];
    };

    # Post-preseed backup (creates fresh baseline after restoration)
    pgbackrest-post-preseed = {
      description = "Create fresh pgBackRest backup after pre-seed restoration";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" "network-online.target" "postgresql-preseed.service" ];
      wants = [ "postgresql.service" "network-online.target" ];
      requires = [ "postgresql.service" ];
      bindsTo = [ "postgresql.service" ]; # Stop if PostgreSQL goes down mid-run
      # Triggered by OnSuccess from postgresql-preseed instead of boot-time activation
      # This eliminates condition evaluation race and "skipped at boot" noise
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.bash pkgs.coreutils pkgs.gnugrep pkgs.jq pkgs.systemd ];

      # Only run if preseed completed but post-preseed backup hasn't been done yet
      unitConfig = {
        ConditionPathExists = [
          "/var/lib/postgresql/.preseed-completed"
          "!/var/lib/postgresql/.postpreseed-backup-done"
        ];
        # Proper NFS mount dependency for backup operations
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
        # Recovery from transient failures
        StartLimitIntervalSec = "600";
        # Initial attempt plus five retries; the sixth execution records the
        # terminal GAVE-UP state instead of being blocked by systemd first.
        StartLimitBurst = "6";
        # Trigger metrics collection on success to immediately update Prometheus
        OnSuccess = "pgbackrest-metrics.service";
      };

      serviceConfig = hardenedServiceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        RemainAfterExit = true;
        Environment = "PGHOST=/var/run/postgresql";
        # Restart on failure with proper backoff for recovery timing issues
        Restart = "on-failure";
        RestartSec = "60s";
        IPAddressDeny = [ "169.254.169.254" ];
      };

      script = ''
                #!/usr/bin/env bash
                set -euo pipefail

                # --- Structured Logging & Error Handling ---
                LOG_SERVICE_NAME="pgbackrest-post-preseed"
                METRICS_FILE="/var/lib/node_exporter/textfile_collector/postgresql_postpreseed.prom"

                log_json() {
                  local level="$1"
                  local event="$2"
                  local message="$3"
                  local details_json="''${4:-{}}"
                  printf '{"timestamp":"%s","service":"%s","level":"%s","event":"%s","message":"%s","details":%s}\n' \
                    "$(date -u --iso-8601=seconds)" \
                    "''${LOG_SERVICE_NAME}" \
                    "$level" \
                    "$event" \
                    "$message" \
                    "$details_json"
                }

                write_metrics() {
                  local status="$1"
                  local duration="$2"
                  local status_code=$([ "$status" = "success" ] && echo 1 || echo 0)
                  cat > "''${METRICS_FILE}.tmp" <<EOF
        # HELP postgresql_postpreseed_status Indicates the status of the last post-preseed backup (1 for success, 0 for failure).
        # TYPE postgresql_postpreseed_status gauge
        postgresql_postpreseed_status{stanza="main"} ''${status_code}
        # HELP postgresql_postpreseed_last_duration_seconds Duration of the last post-preseed backup in seconds.
        # TYPE postgresql_postpreseed_last_duration_seconds gauge
        postgresql_postpreseed_last_duration_seconds{stanza="main"} ''${duration}
        # HELP postgresql_postpreseed_last_completion_timestamp_seconds Timestamp of the last post-preseed backup completion.
        # TYPE postgresql_postpreseed_last_completion_timestamp_seconds gauge
        postgresql_postpreseed_last_completion_timestamp_seconds{stanza="main"} $(date +%s)
        EOF
                  mv "''${METRICS_FILE}.tmp" "$METRICS_FILE"
                }

                trap_error() {
                  local exit_code=$?
                  local line_no=$1
                  local command="$2"
                  log_json "ERROR" "script_error" "Script failed with exit code $exit_code at line $line_no: $command" \
                    "{\"exit_code\": ''${exit_code}, \"line_number\": ''${line_no}, \"command\": \"$command\"}"
                  write_metrics "failure" 0
                  exit $exit_code
                }
                trap 'trap_error $LINENO "$BASH_COMMAND"' ERR
                # --- End Helpers ---

                log_json "INFO" "postpreseed_start" "Post-preseed backup process starting."

                # Verify that pre-seed actually restored data
                if [ ! -f /var/lib/postgresql/.preseed-completed ]; then
                  log_json "ERROR" "preseed_marker_missing" "Pre-seed completion marker not found. This service should not have been triggered."
                  exit 1
                fi

                restored_from=$(grep "restored_from=" /var/lib/postgresql/.preseed-completed | cut -d= -f2)
                if [ "$restored_from" = "existing_pgdata" ]; then
                  log_json "INFO" "postpreseed_skipped" "Pre-seed marker indicates existing PGDATA was found. Skipping post-preseed backup." \
                    '{"reason":"no_restoration_occurred"}'
                  exit 0
                fi
                log_json "INFO" "preseed_marker_found" "Pre-seed marker indicates restoration from: $restored_from"

                # Wait for PostgreSQL to complete recovery and be ready for backup
                log_json "INFO" "wait_for_postgres" "Waiting for PostgreSQL to become ready..."
                if ! timeout 300 bash -c 'until pg_isready -q; do sleep 2; done'; then
                  log_json "ERROR" "postgres_timeout" "PostgreSQL did not become ready within 300 seconds."
                  exit 1
                fi
                log_json "INFO" "postgres_ready" "PostgreSQL is ready."

                # Wait for recovery completion (critical for post-restore backups)
                log_json "INFO" "wait_for_promotion" "Waiting for PostgreSQL recovery to complete..."
                TIMEOUT_SECONDS=1800  # 30 minutes - tune for worst-case WAL backlog
                INTERVAL_SECONDS=2
                deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))

                while true; do
                  # Check if this is a standby that will never promote
                  if [ -f "${postgresqlDataDir}/standby.signal" ]; then
                    log_json "ERROR" "promotion_failed" "standby.signal present - node will not promote" "{\"reason\":\"standby_configuration\"}"
                    exit 2
                  fi

                  # Separate connection check from recovery status check for clearer diagnostics
                  if ! psql -Atqc "SELECT 1;" >/dev/null 2>&1; then
                    log_json "ERROR" "connection_failed" "Cannot connect to PostgreSQL - service may not be running" "{\"reason\":\"connection_failed\"}"
                    exit 3
                  fi

                  # Check if PostgreSQL is still in recovery mode
                  in_recovery=$(psql -Atqc "SELECT pg_is_in_recovery();" 2>/dev/null)
                  if [ $? -ne 0 ]; then
                    log_json "ERROR" "query_failed" "Failed to query recovery status" "{\"reason\":\"query_failed\"}"
                    exit 3
                  fi

                  if [ "$in_recovery" = "f" ]; then
                    # Verify the database is writable (not read-only)
                    read_only=$(psql -Atqc "SHOW default_transaction_read_only;" 2>/dev/null)
                    if [ $? -ne 0 ]; then
                      log_json "ERROR" "query_failed" "Failed to query transaction mode" "{\"reason\":\"query_failed\"}"
                      exit 3
                    fi

                    if [ "$read_only" = "off" ]; then
                      log_json "INFO" "promotion_complete" "PostgreSQL recovery completed successfully" "{\"in_recovery\":false,\"read_only\":false}"
                      break
                    else
                      log_json "WARN" "promotion_partial" "Recovery complete but database is read-only" "{\"in_recovery\":false,\"read_only\":true}"
                    fi
                  else
                    log_json "INFO" "promotion_waiting" "PostgreSQL still in recovery mode" "{\"in_recovery\":true}"
                  fi

                  # Check timeout
                  if [ "$(date +%s)" -ge "$deadline" ]; then
                    # Get last WAL replay position and timeline for diagnostics
                    last_lsn=$(psql -Atqc "SELECT pg_last_wal_replay_lsn();" 2>/dev/null || echo "unknown")
                    timeline_id=$(psql -Atqc "SELECT timeline_id FROM pg_control_checkpoint();" 2>/dev/null || echo "unknown")
                    log_json "ERROR" "promotion_timeout" "Timed out waiting for PostgreSQL recovery completion" "{\"timeout_seconds\":$TIMEOUT_SECONDS,\"last_wal_replay_lsn\":\"''${last_lsn}\",\"timeline_id\":\"''${timeline_id}\",\"hint\":\"check for missing WAL files or recovery configuration issues\"}"
                    exit 1
                  fi

                  sleep "$INTERVAL_SECONDS"
                done

                # Determine current system-id
                cur_sysid="$(psql -Atqc "select system_identifier from pg_control_system()")"
                log_json "INFO" "system_id_check" "Checking for existing backups for current system-id." "{\"system_id\":\"$cur_sysid\"}"

                # Check each repository independently to ensure both have fresh backups
                # This prevents skipping repo2 if repo1 succeeds but repo2 failed previously
                INFO_JSON="$(pgbackrest --stanza=main --output=json info 2>/dev/null || echo '[]')"

                # Use single jq query to extract both repo counts efficiently
                COUNTS=$(echo "$INFO_JSON" | jq -r --arg sid "$cur_sysid" '
                  .[0] |
                  (.db |
                    map(select(.["system-id"] == ($sid | tonumber))) |
                    map({key: (.["repo-key"] | tostring), value: .id}) |
                    from_entries) as $current_db |
                  {
                    repo1: [.backup[] | select(.type == "full" and .database["repo-key"] == 1 and .database.id == $current_db["1"] and ((.error // false) == false))] | length,
                    repo2: [.backup[] | select(.type == "full" and .database["repo-key"] == 2 and .database.id == $current_db["2"] and ((.error // false) == false))] | length
                  } | "\(.repo1) \(.repo2)"
                ' 2>/dev/null || echo "0 0")

                read -r has_full_repo1 has_full_repo2 <<< "$COUNTS"

                start_time=$(date +%s)
                repo1_ok=false
                repo2_ok=false

                # Backup to repo1 if needed
                if [ "''${has_full_repo1:-0}" -gt 0 ]; then
                  log_json "INFO" "backup_repo1_skipped" "Found existing full backup for repo1 (NFS)."
                  repo1_ok=true
                else
                  log_json "INFO" "backup_repo1_start" "No full backup found for repo1; starting backup to NFS..."
                  if pgbackrest --stanza=main --type=full --repo=1 --no-expire-auto backup; then
                    log_json "INFO" "backup_repo1_complete" "Repo1 backup completed"
                    repo1_ok=true
                  else
                    log_json "ERROR" "backup_repo1_failed" "Repo1 backup failed"
                  fi
                fi

                # Backup to repo2 if needed
                if [ "''${has_full_repo2:-0}" -gt 0 ]; then
                  log_json "INFO" "backup_repo2_skipped" "Found existing full backup for repo2 (R2)."
                  repo2_ok=true
                else
                  log_json "INFO" "backup_repo2_start" "No full backup found for repo2; starting backup to R2..."
                  # Repo2 configuration (including credentials) lives in /etc/pgbackrest.conf
                  if pgbackrest --stanza=main --type=full --repo=2 --no-expire-auto backup; then
                    log_json "INFO" "backup_repo2_complete" "Repo2 backup completed"
                    repo2_ok=true
                  else
                    log_json "ERROR" "backup_repo2_failed" "Repo2 backup failed"
                  fi
                fi

                end_time=$(date +%s)
                duration=$((end_time - start_time))

                # Retry limit to prevent infinite restart loops
                MAX_RETRIES=5
                RETRY_FILE="/var/lib/postgresql/.postpreseed-retry-count"
                RETRY_LOCK="/var/lib/postgresql/.postpreseed-retry.lock"

                # Use flock for atomic retry counter operations to prevent race conditions
                (
                  flock 200  # Acquire exclusive lock on file descriptor 200

                  retries=$(cat "$RETRY_FILE" 2>/dev/null || echo 0)

                  # Only mark complete if BOTH repositories succeeded
                  if [ "$repo1_ok" = true ] && [ "$repo2_ok" = true ]; then
                    log_json "INFO" "backup_complete" "Post-preseed backup process completed successfully for both repositories." "{\"duration_seconds\":''${duration}}"
                    write_metrics "success" "''${duration}"

                    # Clean up retry counter on success
                    rm -f "$RETRY_FILE"

                    # Mark completion to prevent re-runs ONLY on full success
                    touch /var/lib/postgresql/.postpreseed-backup-done
                    log_json "INFO" "marker_created" "Completion marker created at /var/lib/postgresql/.postpreseed-backup-done"
                    log_json "INFO" "postpreseed_complete" "Post-preseed backup process finished."
                  else
                    # Check if we've exceeded retry limit
                    if [ "$retries" -ge "$MAX_RETRIES" ]; then
                      log_json "CRITICAL" "postpreseed_gave_up" "Exceeded maximum retry attempts ($MAX_RETRIES). Stopping service to prevent infinite loop." "{\"failed_repo1\":$([ "$repo1_ok" = false ] && echo true || echo false),\"failed_repo2\":$([ "$repo2_ok" = false ] && echo true || echo false)}"
                      write_metrics "failure" "''${duration}"

                      # Create marker indicating permanent failure
                      touch "/var/lib/postgresql/.postpreseed-backup-GAVE-UP"
                      echo "repo1_ok=$repo1_ok" > "/var/lib/postgresql/.postpreseed-backup-GAVE-UP"
                      echo "repo2_ok=$repo2_ok" >> "/var/lib/postgresql/.postpreseed-backup-GAVE-UP"
                      echo "retries=$retries" >> "/var/lib/postgresql/.postpreseed-backup-GAVE-UP"
                      echo "timestamp=$(date -Iseconds)" >> "/var/lib/postgresql/.postpreseed-backup-GAVE-UP"

                      rm -f "$RETRY_FILE"
                      exit 0  # Exit successfully to stop the restart loop
                    else
                      # Increment retry counter atomically
                      echo $((retries + 1)) > "$RETRY_FILE"
                      log_json "ERROR" "postpreseed_failed" "Post-preseed backup failed for one or more repositories. Retry attempt $((retries + 1))/$MAX_RETRIES." "{\"failed_repo1\":$([ "$repo1_ok" = false ] && echo true || echo false),\"failed_repo2\":$([ "$repo2_ok" = false ] && echo true || echo false)}"
                      write_metrics "failure" "''${duration}"
                      exit 1  # Exit with failure to trigger systemd restart logic
                    fi
                  fi
                ) 200>"$RETRY_LOCK"  # Redirect file descriptor 200 to lock file
      '';
    };

    # Full backup to repo1 (NFS)
    pgbackrest-full-backup = {
      description = "pgBackRest full backup to repo1 (NFS)";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" ];
      wants = [ "postgresql.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.systemd ];

      unitConfig = {
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
        # Trigger metrics collection on success to immediately update Prometheus
        OnSuccess = "pgbackrest-metrics.service";
        # Bound the auto-retries so a sustained outage surfaces as an alert
        # instead of looping forever (see retryPolicy comment above).
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // backupResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        # Self-heal transient NFS coherency errors (see retryPolicy comment above).
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}

        # Exclude hidden directories that may be created if something treats PGDATA as home
        # WORKAROUND (2026-02-02): Some process created .config/.local in PGDATA
        # These cause "unable to sync missing path" errors on NFS
        EXCLUDE_OPTS="--exclude=.config --exclude=.local"

        echo "[$(date -Iseconds)] Starting full backup to repo1 (NFS)..."
        pgbackrest --stanza=main --type=full --repo=1 --no-expire-auto $EXCLUDE_OPTS backup
        echo "[$(date -Iseconds)] Repo1 backup completed"
      '';
    };

    # Full backup to repo2 (R2), independent of the NFS mount
    pgbackrest-full-r2-backup = {
      description = "pgBackRest full backup to repo2 (R2)";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" "network-online.target" ];
      wants = [ "postgresql.service" "network-online.target" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.systemd ];

      unitConfig = {
        OnSuccess = "pgbackrest-metrics.service";
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // backupResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}
        EXCLUDE_OPTS="--exclude=.config --exclude=.local"

        echo "[$(date -Iseconds)] Starting full backup to repo2 (R2)..."
        pgbackrest --stanza=main --type=full --repo=2 --no-expire-auto $EXCLUDE_OPTS backup
        echo "[$(date -Iseconds)] Repo2 backup completed"
      '';
    };

    # Incremental backup
    pgbackrest-incr-backup = {
      description = "pgBackRest incremental backup";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" ];
      wants = [ "postgresql.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.systemd ];

      unitConfig = {
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
        # Trigger metrics collection on success to immediately update Prometheus
        OnSuccess = "pgbackrest-metrics.service";
        # Bound the auto-retries so a sustained outage surfaces as an alert
        # instead of looping forever (see retryPolicy comment above).
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // backupResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        # Self-heal transient NFS coherency errors (see retryPolicy comment above).
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}

        # Exclude hidden directories that may be created if something treats PGDATA as home
        EXCLUDE_OPTS="--exclude=.config --exclude=.local"

        echo "[$(date -Iseconds)] Starting incremental backup to repo1 (NFS)..."
        pgbackrest --stanza=main --type=incr --repo=1 --no-expire-auto $EXCLUDE_OPTS backup
        echo "[$(date -Iseconds)] Repo1 incremental backup completed"

        # Note: R2 incrementals run on a separate daily schedule to control storage growth
        # Hourly incrementals to R2 caused ~81GB/day upload and ~3TB accumulated storage
      '';
    };

    # Daily incremental backup to R2 only (offsite DR)
    # Separated from hourly NFS incrementals to control R2 storage costs
    pgbackrest-incr-r2-backup = {
      description = "pgBackRest daily incremental backup to R2";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" ];
      wants = [ "postgresql.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.systemd ];

      unitConfig = {
        OnSuccess = "pgbackrest-metrics.service";
        # Bound the auto-retries so a sustained outage surfaces as an alert
        # instead of looping forever (see retryPolicy comment above).
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // backupResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        # Self-heal transient NFS coherency errors (see retryPolicy comment above).
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}
        EXCLUDE_OPTS="--exclude=.config --exclude=.local"

        echo "[$(date -Iseconds)] Starting daily incremental backup to repo2 (R2)..."
        pgbackrest --stanza=main --type=incr --repo=2 --no-expire-auto $EXCLUDE_OPTS backup
        echo "[$(date -Iseconds)] R2 incremental backup completed"
      '';
    };

    pgbackrest-expire-repo1 = {
      description = "Expire pgBackRest backups in repo1 (NFS)";
      after = [ "pgbackrest-config-generator.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "pgbackrest-config-generator.service" ];
      path = [ pkgs.pgbackrest pkgs.systemd ];
      unitConfig = {
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
        OnSuccess = "pgbackrest-metrics.service";
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // expireResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}
        pgbackrest --stanza=main --repo=1 expire
      '';
    };

    pgbackrest-expire-repo2 = {
      description = "Expire pgBackRest backups in repo2 (R2)";
      after = [ "pgbackrest-config-generator.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "pgbackrest-config-generator.service" ];
      path = [ pkgs.pgbackrest pkgs.systemd ];
      unitConfig = {
        OnSuccess = "pgbackrest-metrics.service";
        StartLimitBurst = retryPolicy.StartLimitBurst;
        StartLimitIntervalSec = retryPolicy.StartLimitIntervalSec;
      };
      serviceConfig = hardenedServiceConfig // expireResourceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
        Restart = retryPolicy.Restart;
        RestartSec = retryPolicy.RestartSec;
      };
      script = ''
        set -euo pipefail
        ${backupLockScript}
        pgbackrest --stanza=main --repo=2 expire
      '';
    };

    pgbackrest-check = {
      description = "pgBackRest repository health check";
      after = [ "postgresql.service" "pgbackrest-stanza-create.service" ];
      wants = [ "postgresql.service" "pgbackrest-stanza-create.service" ];
      path = [ pkgs.pgbackrest postgresqlPackage pkgs.systemd ];
      unitConfig = {
        RequiresMountsFor = [ "/mnt/nas-postgresql" ];
        OnSuccess = "pgbackrest-metrics.service";
      };
      serviceConfig = hardenedServiceConfig // {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        IPAddressDeny = [ "169.254.169.254" ];
      };
      script = ''
        set -euo pipefail

        pgbackrest --stanza=main check --log-level-console=info
      '';
    };

    pgbackrest-restore-drill-repo1 = mkRestoreDrillService 1;
    pgbackrest-restore-drill-repo2 = mkRestoreDrillService 2;

    # Differential backup
    # Differential backups removed - simplified to daily full + hourly incremental (NFS)
    # R2 gets a weekly full + daily incremental to control storage costs
    # Retention: repo1 7 daily fulls; repo2 2 weekly fulls
  };

  # pgBackRest backup timers
  systemd.timers = {
    pgbackrest-full-backup = {
      description = "pgBackRest repo1 full backup timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "02:00"; # Daily at 2 AM
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    pgbackrest-full-r2-backup = {
      description = "pgBackRest repo2 weekly full backup timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "Sun 03:00";
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    pgbackrest-incr-backup = {
      description = "pgBackRest incremental backup timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Every hour at :40-:45, not on the hour. At HH:00-HH:05 this used
        # to coincide with sanoid's hourly snapshot/prune run and a
        # quarter-hourly syncoid batch, pushing the CPU above 95 C. :40 falls
        # in the gap after the :30 syncoid batch (whose jobs are spread over
        # :30-:40). Still hourly, so the RPO is unchanged; WAL archiving
        # continues to provide PITR between incrementals.
        OnCalendar = "*:40";
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };

    pgbackrest-check = {
      description = "Weekly pgBackRest repository check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "Sun 07:00";
        Persistent = true;
        RandomizedDelaySec = "10m";
      };
    };

    pgbackrest-incr-r2-backup = {
      description = "pgBackRest daily incremental backup to R2 timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "14:00"; # Daily at 2 PM (offset from full backup at 2 AM)
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    pgbackrest-expire-repo1 = {
      description = "pgBackRest repo1 expiration timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "05:00";
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    pgbackrest-expire-repo2 = {
      description = "pgBackRest repo2 expiration timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "06:00";
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    # Restore drills. The services above have existed since the drill work
    # landed, but nothing scheduled them, so they had never run outside a
    # manual `systemctl start` - a restore capability that is built but not
    # armed proves nothing. These timers arm them; the
    # `pgbackrest-restore-drill-*` alert rules below are what make a drill
    # that quietly stops running visible.
    #
    # WEEKLY, not daily, and on the weekend. A drill takes the exclusive
    # pgBackRest backup lock (see backupLockScript) for its whole run, so
    # while it works the hourly incremental waits. That is acceptable once a
    # week at a quiet hour and would not be nightly. Repo2 additionally pulls
    # a full backup back down from R2, which costs egress.
    #
    # Persistent = false, unlike every other timer in this file. Those are
    # backups: a missed run is data at risk and must catch up at boot. This is
    # a verification job with an 8h timeout that seizes the backup lock -
    # firing it automatically moments after a boot, which is exactly when the
    # host is least idle, trades a real risk for no benefit. A skipped week is
    # absorbed by the 9-day staleness threshold on the alert below.
    pgbackrest-restore-drill-repo1 = {
      description = "Weekly pgBackRest repo1 (NFS) restore drill timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Saturday, clear of the 02:00/03:00 fulls and the 05:00/06:00 expires.
        OnCalendar = "Sat 09:00";
        Persistent = false;
        RandomizedDelaySec = "30m";
      };
    };

    pgbackrest-restore-drill-repo2 = {
      description = "Weekly pgBackRest repo2 (R2) restore drill timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # A different day from repo1 so two lock-holding drills can never
        # queue behind each other, and after the Sunday 07:00 repository
        # check rather than contending with it.
        OnCalendar = "Sun 10:00";
        Persistent = false;
        RandomizedDelaySec = "30m";
      };
    };

    # Differential backup timer removed - using simplified schedule
    # NFS: daily full (2 AM) + hourly incremental. R2: weekly full (Sun 3 AM) + daily incremental (2 PM)
  };



  # General ZFS snapshot metrics exporter for all backup datasets
  # Monitors all datasets from backup.zfs.pools configuration
  # Provides comprehensive snapshot health metrics for Prometheus
  # =============================================================================
  # pgBackRest Monitoring Metrics (REVISED)
  # =============================================================================
  # NOTE: ZFS snapshot metrics have been moved to infrastructure/storage.nix
  # for proper co-location (ZFS snapshot monitoring belongs with ZFS lifecycle management)

  systemd.services.pgbackrest-metrics = {
    description = "Collect pgBackRest backup metrics for Prometheus";
    path = [ pkgs.jq pkgs.coreutils pkgs.pgbackrest postgresqlPackage pkgs.findutils pkgs.gawk ];
    serviceConfig = hardenedServiceConfig // {
      Type = "oneshot";
      User = "postgres";
      Group = "postgres";
      # Block access to EC2 metadata service to prevent timeout
      IPAddressDeny = [ "169.254.169.254" ];
    };
    environment = {
      # Repository metadata for metrics labels
      # Use METRICS_ prefix to avoid pgBackRest interpreting these as config options
      METRICS_REPO1_NAME = "NFS";
      METRICS_REPO1_LOCATION = "nas-1";
      METRICS_REPO2_NAME = "R2";
      METRICS_REPO2_LOCATION = "offsite";
    };
    script = ''
            set -euo pipefail

            METRICS_FILE="/var/lib/node_exporter/textfile_collector/pgbackrest.prom"
            METRICS_TEMP="''${METRICS_FILE}.tmp"
            ARCHIVE_STATUS_DIR="${postgresqlDataDir}/pg_wal/archive_status"

            if [ -d "$ARCHIVE_STATUS_DIR" ]; then
              SPOOL_FILES=$(find "$ARCHIVE_STATUS_DIR" -maxdepth 1 -type f -name '*.ready' | wc -l | awk '{print $1}')
              WAL_SEGMENT_SIZE=$(pg_controldata "${postgresqlDataDir}" | awk -F: '/Bytes per WAL segment/ {gsub(/[[:space:]]/, "", $2); print $2}')
              SPOOL_BYTES=$((SPOOL_FILES * WAL_SEGMENT_SIZE))
            else
              SPOOL_BYTES=0
              SPOOL_FILES=0
            fi

            # Run pgbackrest info, capturing JSON. Timeout prevents hangs on network issues.
            # All configuration (including repo2 S3 credentials) is read from /etc/pgbackrest.conf
            # which is generated by pgbackrest-config-generator.service
            INFO_JSON=$(timeout 300s pgbackrest --stanza=main --output=json info 2>&1 || true)

            # Exit gracefully if command fails or returns empty/invalid JSON
            if ! echo "$INFO_JSON" | jq -e '.[0].name == "main"' > /dev/null; then
              echo "Failed to get valid pgBackRest info. Writing failure metric." >&2
              echo "Raw output from pgbackrest:" >&2
              echo "$INFO_JSON" >&2
              cat > "$METRICS_TEMP" <<EOF
      # HELP pgbackrest_scrape_success Indicates if the pgBackRest info scrape was successful.
      # TYPE pgbackrest_scrape_success gauge
      pgbackrest_scrape_success{stanza="main"} 0
            # HELP pgbackrest_scrape_timestamp_seconds Timestamp of the last pgBackRest metrics attempt.
            # TYPE pgbackrest_scrape_timestamp_seconds gauge
            pgbackrest_scrape_timestamp_seconds{stanza="main"} $(date +%s)
          # HELP pgbackrest_spool_queue_bytes Size of the archive async spool queue pending upload.
          # TYPE pgbackrest_spool_queue_bytes gauge
          pgbackrest_spool_queue_bytes{stanza="main"} $SPOOL_BYTES
          # HELP pgbackrest_spool_queue_files Number of WAL files waiting in the archive async spool queue.
          # TYPE pgbackrest_spool_queue_files gauge
          pgbackrest_spool_queue_files{stanza="main"} $SPOOL_FILES
      EOF
              mv "$METRICS_TEMP" "$METRICS_FILE"
              exit 0 # Exit successfully so systemd timer doesn't mark as failed
            fi

            # Prepare metrics file
            cat > "$METRICS_TEMP" <<'EOF'
      # HELP pgbackrest_scrape_success Indicates if the pgBackRest info scrape was successful.
      # TYPE pgbackrest_scrape_success gauge
      # HELP pgbackrest_scrape_timestamp_seconds Timestamp of the last pgBackRest metrics attempt.
      # TYPE pgbackrest_scrape_timestamp_seconds gauge
      # HELP pgbackrest_repo_info Static information about pgBackRest repositories.
      # TYPE pgbackrest_repo_info gauge
      # HELP pgbackrest_stanza_status Stanza status code (0: ok, 1: warning, 2: error).
      # TYPE pgbackrest_stanza_status gauge
      # HELP pgbackrest_repo_status Repository status code (0: ok, 1: missing, 2: error).
      # TYPE pgbackrest_repo_status gauge
      # HELP pgbackrest_repo_size_bytes Size of the repository in bytes.
      # TYPE pgbackrest_repo_size_bytes gauge
      # HELP pgbackrest_backup_last_good_completion_seconds Timestamp of the last successful backup.
      # TYPE pgbackrest_backup_last_good_completion_seconds gauge
      # HELP pgbackrest_backup_last_duration_seconds Duration of the last successful backup in seconds.
      # TYPE pgbackrest_backup_last_duration_seconds gauge
      # HELP pgbackrest_backup_last_size_bytes Total size of the database for the last successful backup.
      # TYPE pgbackrest_backup_last_size_bytes gauge
      # HELP pgbackrest_backup_last_delta_bytes Amount of data backed up for the last successful backup.
      # TYPE pgbackrest_backup_last_delta_bytes gauge
      # HELP pgbackrest_current_backup_count Successful backups for the current database system ID.
      # TYPE pgbackrest_current_backup_count gauge
      # HELP pgbackrest_wal_max_lsn The last WAL segment archived, converted to decimal for graphing.
      # TYPE pgbackrest_wal_max_lsn gauge
      # HELP pgbackrest_spool_queue_bytes Size of the archive async spool queue pending upload.
      # TYPE pgbackrest_spool_queue_bytes gauge
      # HELP pgbackrest_spool_queue_files Number of WAL files waiting in the archive async spool queue.
      # TYPE pgbackrest_spool_queue_files gauge
      EOF

            echo 'pgbackrest_scrape_success{stanza="main"} 1' >> "$METRICS_TEMP"
            echo "pgbackrest_scrape_timestamp_seconds{stanza=\"main\"} $(date +%s)" >> "$METRICS_TEMP"

            # Repository info metrics with descriptive labels from environment
            echo "pgbackrest_repo_info{stanza=\"main\",repo_key=\"1\",repo_name=\"''${METRICS_REPO1_NAME:-repo1}\",repo_location=\"''${METRICS_REPO1_LOCATION:-unknown}\"} 1" >> "$METRICS_TEMP"
            echo "pgbackrest_repo_info{stanza=\"main\",repo_key=\"2\",repo_name=\"''${METRICS_REPO2_NAME:-repo2}\",repo_location=\"''${METRICS_REPO2_LOCATION:-unknown}\"} 1" >> "$METRICS_TEMP"

            STANZA_JSON=$(echo "$INFO_JSON" | jq '.[0]')

            # Stanza-level metrics
            STANZA_STATUS=$(echo "$STANZA_JSON" | jq '.status.code')
            echo "pgbackrest_stanza_status{stanza=\"main\"} $STANZA_STATUS" >> "$METRICS_TEMP"

            # WAL archive metrics
            MAX_WAL=$(echo "$STANZA_JSON" | jq -r '.archive[0].max // "0"')
            if [ "$MAX_WAL" != "0" ]; then
                # Convert WAL hex (e.g., 00000001000000000000000A) to decimal for basic progress monitoring
                MAX_WAL_DEC=$((16#''${MAX_WAL:8}))
                echo "pgbackrest_wal_max_lsn{stanza=\"main\"} $MAX_WAL_DEC" >> "$METRICS_TEMP"
            fi

            echo "pgbackrest_spool_queue_bytes{stanza=\"main\"} $SPOOL_BYTES" >> "$METRICS_TEMP"
            echo "pgbackrest_spool_queue_files{stanza=\"main\"} $SPOOL_FILES" >> "$METRICS_TEMP"

            # Per-repo and per-backup-type metrics using a single, efficient jq command
            echo "$STANZA_JSON" | jq -r '
              (.db |
                group_by(.["repo-key"]) |
                map(max_by(.id)) |
                map({key: (.["repo-key"] | tostring), value: .id}) |
                from_entries) as $current_db |
              # First emit repo status metrics for all repos
              (.repo[] |
                "pgbackrest_repo_status{stanza=\"main\",repo_key=\"\(.key)\"} \(.status.code)"
              ),
              # Emit zero as well as non-zero counts so missing current-system
              # baselines cannot disappear as absent Prometheus series.
              (range(1; 3) as $repo |
                ["full", "incr"][] as $type |
                ([.backup[] | select(
                  .database["repo-key"] == $repo and
                  .database.id == $current_db[($repo | tostring)] and
                  .type == $type and
                  ((.error // false) == false)
                )] | length) as $count |
                "pgbackrest_current_backup_count{stanza=\"main\",repo_key=\"\($repo)\",type=\"\($type)\"} \($count)"
              ),
              # Then process backups - group by repo and type to find latest of each
              ([.backup[] | select(
                .database.id == $current_db[(.database["repo-key"] | tostring)] and
                (.type | test("full|incr")) and
                ((.error // false) == false)
              )] |
                group_by(.database["repo-key"], .type)[] |
                sort_by(.timestamp.start) | .[-1] |
                (
                  "pgbackrest_backup_last_good_completion_seconds{stanza=\"main\",repo_key=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.timestamp.stop)",
                  "pgbackrest_backup_last_duration_seconds{stanza=\"main\",repo_key=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.timestamp.stop - .timestamp.start)",
                  "pgbackrest_backup_last_size_bytes{stanza=\"main\",repo_key=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.info.size)",
                  "pgbackrest_backup_last_delta_bytes{stanza=\"main\",repo_key=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.info.delta)",
                  "pgbackrest_repo_size_bytes{stanza=\"main\",repo_key=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.info.repository.size)"
                )
              )
            ' >> "$METRICS_TEMP"

            # Count failed backup manifests currently retained in repositories.
            # This is a gauge because expiration can reduce the value.
            # HELP pgbackrest_backup_failed_manifests Failed backup manifests found in the last info scrape.
            # TYPE pgbackrest_backup_failed_manifests gauge
            FAILED_COUNT=$(echo "$STANZA_JSON" | jq '
              (.db |
                group_by(.["repo-key"]) |
                map(max_by(.id)) |
                map({key: (.["repo-key"] | tostring), value: .id}) |
                from_entries) as $current_db |
              [.backup[] | select(.database.id == $current_db[(.database["repo-key"] | tostring)] and .error == true)] | length
            ')
            echo "pgbackrest_backup_failed_manifests{stanza=\"main\"} $FAILED_COUNT" >> "$METRICS_TEMP"

            # Set permissions so node_exporter can read the file
            chmod 644 "$METRICS_TEMP"

            # Atomically replace the old metrics file
            mv "$METRICS_TEMP" "$METRICS_FILE"
    '';
    after = [ "postgresql.service" "pgbackrest-stanza-create.service" "mnt-nas\\x2dpostgresql.mount" ];
    wants = [ "postgresql.service" "mnt-nas\\x2dpostgresql.mount" ];
  };

  systemd.timers.pgbackrest-metrics = {
    description = "Collect pgBackRest metrics every 15 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15"; # Every 15 minutes
      Persistent = true;
      RandomizedDelaySec = "2m";
    };
  };

  # Co-located alert rules for pgBackRest
  # Monitoring the pgBackRest backup service
  # Moved from postgresql.nix for proper co-location (service monitors itself)
  modules.alerting.rules = lib.mkIf serviceEnabled {
    # Metrics scraping failure
    "pgbackrest-metrics-scrape-failed" = {
      type = "promql";
      alertname = "PgBackRestMetricsScrapeFailure";
      expr = "pgbackrest_scrape_success == 0";
      for = "5m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "monitoring"; };
      annotations = {
        summary = "pgBackRest metrics collection failed on {{ $labels.instance }}";
        description = "Unable to scrape pgBackRest metrics. Check pgbackrest-metrics.service logs.";
      };
    };

    "pgbackrest-metrics-stale" = {
      type = "promql";
      alertname = "PgBackRestMetricsStale";
      expr = ''
        (time() - pgbackrest_scrape_timestamp_seconds > 1800)
        or on(instance)
        (
          node_systemd_unit_state{name="pgbackrest-metrics.timer",state=~"active|activating|deactivating|failed|inactive"} == 1
          unless on(instance)
          pgbackrest_scrape_timestamp_seconds
        )
      '';
      systemd.unit = "pgbackrest-metrics.timer";
      for = "10m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "monitoring"; };
      annotations = {
        summary = "pgBackRest metrics are stale on {{ $labels.instance }}";
        description = "The pgBackRest metrics timer has not completed an attempt in at least 30 minutes.";
        command = "systemctl status pgbackrest-metrics.timer pgbackrest-metrics.service";
      };
    };

    # Stanza unhealthy
    "pgbackrest-stanza-unhealthy" = {
      type = "promql";
      alertname = "PgBackRestStanzaUnhealthy";
      expr = "pgbackrest_stanza_status > 0";
      for = "5m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest stanza unhealthy on {{ $labels.instance }}";
        description = "Stanza status code: {{ $value }}. Check pgBackRest configuration and logs.";
      };
    };

    # Repository status error
    "pgbackrest-repo-error" = {
      type = "promql";
      alertname = "PgBackRestRepositoryError";
      expr = "pgbackrest_repo_status > 0";
      for = "5m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest repository error on {{ $labels.instance }}";
        description = "Repository {{ $labels.repo_key }} status code: {{ $value }}. Verify NFS mount and R2 connectivity.";
      };
    };

    # Backup job failure (immediate)
    "pgbackrest-backup-failed" = {
      type = "promql";
      alertname = "PgBackRestBackupFailed";
      expr = ''node_systemd_unit_state{name=~"pgbackrest-(full-backup|full-r2-backup|incr-backup|incr-r2-backup)[.]service",state="failed"} == 1'';
      for = "0m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest backup unit {{ $labels.name }} failed on {{ $labels.instance }}";
        description = "A pgBackRest backup unit exhausted its retry policy. Check the unit journal and repository connectivity.";
      };
    };

    "pgbackrest-expiration-failed" = {
      type = "promql";
      alertname = "PgBackRestExpirationFailed";
      expr = ''node_systemd_unit_state{name=~"pgbackrest-expire-repo(1|2)[.]service",state="failed"} == 1'';
      for = "0m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest expiration unit {{ $labels.name }} failed on {{ $labels.instance }}";
        description = "Old backups may not be cleaned up. Check the unit journal and repository connectivity.";
      };
    };

    # Preseed restore failure (disaster recovery)
    "postgresql-preseed-failed" = {
      type = "promql";
      alertname = "PostgreSQLPreseedFailed";
      expr = "postgresql_preseed_status{stanza=\"main\"} == 0";
      for = "0m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "PostgreSQL pre-seed restore failed on {{ $labels.instance }}";
        description = "The automated restore process from backup failed during disaster recovery. Manual intervention is required to bring the database online. Check postgresql-preseed.service logs with: journalctl -u postgresql-preseed.service -xe";
      };
    };

    # Post-preseed backup failure
    "postgresql-post-preseed-backup-failed" = {
      type = "promql";
      alertname = "PostgreSQLPostPreseedBackupFailed";
      expr = "postgresql_postpreseed_status{stanza=\"main\"} == 0";
      for = "0m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "PostgreSQL post-preseed backup failed on {{ $labels.instance }}";
        description = "The automated backup after a disaster recovery restore failed. The database is running but has no fresh baseline backup in one or both repositories. Check pgbackrest-post-preseed.service logs with: journalctl -u pgbackrest-post-preseed.service -xe";
      };
    };

    # Full backup stale per required repository: repo1 (daily) >27 hours,
    # repo2 (weekly, R2) >8 days
    "pgbackrest-full-backup-stale" = {
      type = "promql";
      alertname = "PgBackRestFullBackupStale";
      expr = ''(time() - pgbackrest_backup_last_good_completion_seconds{type="full",repo_key="1"} > 97200) or (time() - pgbackrest_backup_last_good_completion_seconds{type="full",repo_key="2"} > 691200)'';
      for = "1h";
      severity = "high";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest full backup stale on repo {{ $labels.repo_key }} (repo1 >27h, repo2 >8d) on {{ $labels.instance }}";
        description = "A required backup repository has no recent full backup. Check repo1 (NFS) or repo2 (R2) connectivity and the corresponding backup unit.";
      };
    };

    "pgbackrest-current-full-backup-missing" = {
      type = "promql";
      alertname = "PgBackRestCurrentFullBackupMissing";
      expr = ''pgbackrest_current_backup_count{type="full"} < 1'';
      for = "30m";
      severity = "critical";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "No full backup for the current PostgreSQL system on repo {{ $labels.repo_key }}";
        description = "The repository only contains backups for an older database system ID, or has no full baseline. Create and verify a current full backup before relying on PITR.";
      };
    };

    # Incremental backup stale (>2 hours) - repo1 only
    # Repo2 (R2) uses daily incrementals so is excluded from this hourly check
    "pgbackrest-incremental-backup-stale" = {
      type = "promql";
      alertname = "PgBackRestIncrementalBackupStale";
      expr = ''(time() - pgbackrest_backup_last_good_completion_seconds{type="incr",repo_key="1"}) > 7200'';
      for = "30m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest incremental backup is stale (>2h) on {{ $labels.instance }}";
        description = "Last incremental backup for repo {{ $labels.repo_key }} was {{ $value | humanizeDuration }} ago. Hourly incrementals should complete within 2 hours.";
      };
    };

    # WAL archiving stalled (no progress in 15 minutes while database is active)
    "pgbackrest-wal-archiving-stalled" = {
      type = "promql";
      alertname = "PgBackRestWALArchivingStalled";
      expr = "rate(pgbackrest_wal_max_lsn[15m]) == 0 and rate(pg_stat_database_xact_commit[15m]) > 0";
      for = "15m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest WAL archiving appears stalled on {{ $labels.instance }}";
        description = "No WAL progress detected in 15 minutes despite active transactions. Check archive_command and NFS mount health.";
      };
    };

    # Local spool usage high (archive-async backlog)
    "pgbackrest-spool-usage-high" = {
      type = "promql";
      alertname = "PgBackRestSpoolUsageHigh";
      expr = "pgbackrest_spool_queue_bytes > 8589934592";
      for = "10m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "backup"; };
      annotations = {
        summary = "pgBackRest spool usage high on {{ $labels.instance }}";
        description = "Archive queue exceeds 8 GiB of its 16 GiB safety limit ({{ $value | humanize1024 }}B). Check both repositories before pgBackRest drops queued WAL and breaks PITR continuity.";
      };
    };

    # ── Restore drills ────────────────────────────────────────────────
    # The drills prove the backups are RESTORABLE, which no other rule here
    # does: every alert above watches whether a backup was written, not
    # whether it can be read back. Until the timers above landed, these
    # metrics were produced by units that nothing ever ran, so the whole
    # signal was silently absent - which is why the absence rule below
    # exists alongside the staleness one.

    # Latest drill failed. The drill's cleanup trap writes status=0 on any
    # failure path, so this covers a bad restore, a corrupt backup, and a
    # disposable instance that would not start.
    "pgbackrest-restore-drill-failed" = {
      type = "promql";
      alertname = "PgBackRestRestoreDrillFailed";
      expr = "pgbackrest_restore_drill_status == 0";
      # Not 0m: a single failure can be an NFS blip or an R2 throttle, and
      # this is a weekly job, so a few minutes of settle costs nothing.
      for = "15m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "pgBackRest restore drill failed for repo {{ $labels.repo }} on {{ $labels.instance }}";
        description = "The disposable restore from repo {{ $labels.repo }} did not complete. The backups in that repository are not proven restorable. Check the drill journal before trusting PITR.";
        command = "journalctl -u pgbackrest-restore-drill-repo{{ $labels.repo }}.service -xe";
      };
    };

    # No successful drill in over 9 days. Tolerates one skipped weekly run
    # (the timers are Persistent = false, so a reboot spanning the slot skips
    # that week) but not two. Also covers the never-succeeded case: the drill
    # writes last_success=0 until its first pass, and time() - 0 is far past
    # any threshold.
    "pgbackrest-restore-drill-stale" = {
      type = "promql";
      alertname = "PgBackRestRestoreDrillStale";
      expr = "time() - pgbackrest_restore_drill_last_success_timestamp_seconds > 777600";
      for = "1h";
      severity = "medium";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "pgBackRest restore drill for repo {{ $labels.repo }} has not succeeded in over 9 days";
        description = "Restore capability from repo {{ $labels.repo }} is unproven for more than one weekly cycle. Check the drill timer and its last run.";
        command = "systemctl status pgbackrest-restore-drill-repo{{ $labels.repo }}.timer pgbackrest-restore-drill-repo{{ $labels.repo }}.service";
      };
    };

    # The metric series is gone entirely. The staleness rule above is a
    # comparison against a series, so it matches nothing when the series does
    # not exist - which is precisely the state this whole item was: drills
    # built, never run, no metric, and every dashboard green. This rule is
    # what makes "no signal" distinguishable from "good signal".
    #
    # The textfile collector files are pre-created empty by tmpfiles, so an
    # empty file exports no series rather than a zero.
    "pgbackrest-restore-drill-metrics-absent" = {
      type = "promql";
      alertname = "PgBackRestRestoreDrillMetricsAbsent";
      expr = "absent(pgbackrest_restore_drill_last_success_timestamp_seconds)";
      # Long window: node_exporter restarts and the drill's own metric
      # rewrite (temp file then rename) must not trip this.
      for = "6h";
      severity = "medium";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "pgBackRest restore drill metrics are absent on forge";
        description = "No pgbackrest_restore_drill_* series is being scraped, so neither drill has ever written metrics or the textfile collector is not reading them. Restore capability is entirely unverified.";
        command = "ls -l /var/lib/node_exporter/textfile_collector/pgbackrest-restore-drill-repo*.prom; systemctl list-timers 'pgbackrest-restore-drill-*'";
      };
    };

    # Unit-level failure, which catches what the status metric cannot: a
    # drill killed by the 8h TimeoutStartSec or by the OOM killer never runs
    # its cleanup trap, so it never writes status=0. Mirrors the
    # pgbackrest-backup-failed rule above.
    "pgbackrest-restore-drill-unit-failed" = {
      type = "promql";
      alertname = "PgBackRestRestoreDrillUnitFailed";
      expr = ''node_systemd_unit_state{name=~"pgbackrest-restore-drill-repo[12][.]service",state="failed"} == 1'';
      for = "0m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "disaster-recovery"; };
      annotations = {
        summary = "pgBackRest restore drill unit {{ $labels.name }} failed on {{ $labels.instance }}";
        description = "A restore drill unit entered the failed state. If the status metric is stale rather than 0, the run was killed before its cleanup trap could record the outcome - check for a timeout or an OOM kill, and confirm the disposable instance and its restore directory were cleaned up.";
        command = "systemctl status {{ $labels.name }}";
      };
    };

    # pgBackRest Config Generator Failure Monitoring
    pgbackrest-config-generator-failed = {
      type = "promql";
      alertname = "PgBackRestConfigGeneratorFailed";
      expr = ''node_systemd_unit_state{name="pgbackrest-config-generator.service",state="failed"} == 1'';
      systemd.unit = "pgbackrest-config-generator.service";
      for = "5m";
      severity = "high";
      labels = { service = "pgbackrest"; category = "config"; };
      annotations = {
        summary = "pgBackRest config generator failed";
        description = "The pgbackrest-config-generator.service failed to update configuration. Credentials may not be properly injected. Check systemctl status pgbackrest-config-generator.service";
        command = "systemctl status pgbackrest-config-generator.service";
      };
    };
  };
}
