#!/bin/bash
# Backup Omeka S Docker instance (database + persistent data + sideload)
# Usage: bash scripts/backup.sh [--quiesce] [--keep N] [backup-directory]
# Example: bash scripts/backup.sh
# Example: bash scripts/backup.sh --keep 7
# Example: bash scripts/backup.sh /tmp/omeka-backup
#
# By default containers stay running; --quiesce stops web/PHP temporarily.
#
# --keep N (or BACKUP_KEEP=N, in the environment or in .env) prunes older
# snapshots after a successful run, keeping the N newest. Default 0 = keep
# everything. Each
# snapshot is a FULL copy of the database and media, so an unpruned backups/
# directory grows without limit; prefer this over an `rm -rf` in cron. Where a
# deduplicating archiver (borg, restic) already holds the history off-host,
# --keep 1 keeps just the latest staging copy.
#
# BACKUP_ON_FAILURE / BACKUP_ON_SUCCESS (in the environment, so on the cron
# line) are shell commands run at the end, with BACKUP_DIR set. A nightly
# backup that fails otherwise only says so in a log nobody reads:
#   BACKUP_ON_FAILURE='echo "backup failed on $(hostname)" | mail -s Backup me@example.org'
#   BACKUP_ON_SUCCESS='curl -fsS https://hc-ping.example/uuid'   # dead-man switch
#
# Database snapshot consistency relies on InnoDB tables and mysqldump's
# --single-transaction: with InnoDB, mysqldump opens
# one transaction with a consistent snapshot (START TRANSACTION WITH CONSISTENT
# SNAPSHOT) and dumps a single point-in-time view via MVCC while the live site
# keeps reading and writing. No global lock is taken, so writers are never
# blocked. See https://dev.mysql.com/doc/refman/8.0/en/mysqldump.html
#
# THE ONE CAVEAT: --single-transaction is only isolated from DML, not DDL. A
# concurrent ALTER/CREATE/DROP/RENAME/TRUNCATE TABLE during the dump can corrupt
# it. Omeka issues DDL only when modules are installed/upgraded (or during a
# core upgrade), never during normal browsing/editing. So: do not run a module
# install/update or an Omeka upgrade while this backup runs. Routine traffic is
# safe for the SQL snapshot. File uploads/replacements/deletions can race the
# later media archive; pause editing and jobs for a strictly matched backup.
#
# Creates a timestamped directory with:
#   - omeka_db.sql       MySQL database dump
#   - BACKUP_FORMAT      Version/layout marker
#   - omeka_media.tar.gz Omeka uploaded media (immutable layout)
#   - omeka_logs.tar.gz  Omeka logs (immutable layout, if present)
#   - omeka_modules.tar.gz Admin-managed modules (default layout)
#   - omeka_themes.tar.gz  Admin-managed themes (default layout)
#   Search indexes are derived state and must be regenerated after recovery.
#   - sideload.tar.gz    Sideload directory (if non-empty)
#   - .env               Environment file copy
#   - secrets/<name>     Secret files, when compose.secrets.yml is active
#   - caddy_data.tar.gz  Caddy's certificates and ACME account key, when
#                        compose.tls.yml is active
#   - matomo_db.sql      Matomo's database (visits, reports, users, sites),
#                        when compose.analytics.yml is active
#   - matomo_data.tar.gz Matomo's config.ini.php (database password, salt) and
#                        settings, likewise; without its caches and GeoIP files
#   - local.config.php   Read-only Omeka deployment configuration

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# Runs the operator's hook without letting it change the backup's exit status.
notify() {
    local status="$1" hook="${BACKUP_ON_SUCCESS:-}"
    (( status == 0 )) || hook="${BACKUP_ON_FAILURE:-}"
    [[ -n "$hook" ]] || return 0
    BACKUP_DIR="${BACKUP_DIR:-}" BACKUP_STATUS="$status" bash -c "$hook" \
        || echo "WARNING: the BACKUP_ON_* command failed." >&2
}
trap 'notify $?' EXIT
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR=""
QUIESCE=false
# Retention comes from --keep, else BACKUP_KEEP in the environment, else
# BACKUP_KEEP in .env. The .env fallback is here because that file is where
# operators expect to configure this deployment; Compose does not pass it to a
# plain script, so read it the same way scripts/update-omeka.sh reads
# OMEKA_VERSION. Default 0 = keep everything.
KEEP="${BACKUP_KEEP:-}"
if [[ -z "$KEEP" && -f "$PROJECT_DIR/.env" ]]; then
    KEEP="$(sed -nE 's/^[[:space:]]*BACKUP_KEEP=[[:space:]]*"?([^"#[:space:]]*)"?.*$/\1/p' \
        "$PROJECT_DIR/.env" | tail -n 1)"
fi
KEEP="${KEEP:-0}"
expect_keep=false
for arg in "$@"; do
    if [[ "$expect_keep" == true ]]; then
        KEEP="$arg"
        expect_keep=false
        continue
    fi
    case "$arg" in
        --quiesce) QUIESCE=true ;;
        --keep) expect_keep=true ;;
        --keep=*) KEEP="${arg#--keep=}" ;;
        -h|--help) trap - EXIT; echo "Usage: scripts/backup.sh [--quiesce] [--keep N] [backup-directory]"; exit 0 ;;
        -*) echo "Unknown option: $arg" >&2; exit 2 ;;
        *) [[ -z "$BACKUP_DIR" ]] || { echo "Only one backup directory is allowed." >&2; exit 2; }; BACKUP_DIR="$arg" ;;
    esac
done
[[ "$expect_keep" != true ]] || { echo "--keep requires a number." >&2; exit 2; }
# Validate before doing any work: a typo here decides what gets deleted.
[[ "$KEEP" =~ ^[0-9]+$ ]] || { echo "--keep must be a non-negative integer, got: $KEEP" >&2; exit 2; }
# Normalise to base 10: bash arithmetic reads a leading zero as octal, so an
# innocent-looking "--keep 08" would otherwise abort with "value too great for
# base" part-way through the run.
KEEP=$((10#$KEEP))

# Pruning only ever applies to this script's own default location and naming.
# An explicit destination (scripts/update-omeka.sh passes backups/pre-omeka-*,
# an operator may pass /tmp or an external mount) is never pruned, and never
# counts toward the retention total.
DEFAULT_LAYOUT=false
[[ -n "$BACKUP_DIR" ]] || DEFAULT_LAYOUT=true
BACKUP_DIR="${BACKUP_DIR:-$PROJECT_DIR/backups/$TIMESTAMP}"
if [[ "$KEEP" != 0 && "$DEFAULT_LAYOUT" != true ]]; then
    echo "ERROR: --keep applies only to the default backups/ location; refusing" >&2
    echo "       to prune alongside an explicit backup directory." >&2
    exit 2
fi
# tar and file checks run in a throwaway Alpine container. The pinned release is
# the Dockerfile's, so that Dependabot's update there covers this one as well.
HELPER_IMAGE="$(sed -nE 's/^FROM (alpine:[^[:space:]]+@sha256:[0-9a-f]{64}) AS toolfetcher$/\1/p' "$PROJECT_DIR/Dockerfile")"
[[ -n "$HELPER_IMAGE" ]] || { echo "ERROR: no pinned 'FROM alpine:... AS toolfetcher' line in $PROJECT_DIR/Dockerfile." >&2; exit 1; }
# Prefix for each shell run in the db container. The database password is
# read there, from the container's own configuration: MYSQL_PASSWORD_FILE
# when compose.secrets.yml is active, MYSQL_PASSWORD otherwise. It never
# passes through this script or its arguments.
# shellcheck disable=SC2016 # expanded by the container's shell, not here
DB_PASSWORD_SH='pw="${MYSQL_PASSWORD:-}"; if [ -n "${MYSQL_PASSWORD_FILE:-}" ]; then pw="$(cat "$MYSQL_PASSWORD_FILE")"; fi; '

# Resolve compose project name and volume prefix
COMPOSE_CONFIG="$(cd "$PROJECT_DIR" && docker compose config --format json)"
COMPOSE_PROJECT="$(python3 "$SCRIPT_DIR/compose-settings.py" project <<< "$COMPOSE_CONFIG")"
volume_for() { python3 "$SCRIPT_DIR/compose-settings.py" volume "$@" <<< "$COMPOSE_CONFIG"; }
MEDIA_VOLUME="$(volume_for php /var/www/html/files)"
LOGS_VOLUME="$(volume_for php /var/www/html/logs)"
MODULES_VOLUME="$(volume_for php /var/www/html/modules)"
THEMES_VOLUME="$(volume_for php /var/www/html/themes)"
# Empty unless compose.tls.yml (the bundled Caddy) is part of this stack.
CADDY_VOLUME="$(volume_for caddy /data)"
# Empty unless compose.analytics.yml (Matomo) is part of this stack.
MATOMO_DATA_VOLUME="$(volume_for matomo /var/lib/matomo)"
[[ -n "$MEDIA_VOLUME" && -n "$LOGS_VOLUME" ]] || { echo "Media/logs mounts are required." >&2; exit 1; }

echo "==> Omeka S Backup (quiesce=$QUIESCE)"
echo "    Project:   $PROJECT_DIR"
echo "    Compose:   $COMPOSE_PROJECT"
echo "    Backup to: $BACKUP_DIR"
echo ""

mkdir -p "$BACKUP_DIR"
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
if [ -n "$(ls -A "$BACKUP_DIR")" ]; then
    echo "ERROR: Backup directory must be empty: $BACKUP_DIR" >&2
    exit 1
fi
chmod 700 "$BACKUP_DIR"
# An interrupted backup must never be mistaken for an old, unchecked archive.
touch "$BACKUP_DIR/BACKUP_INCOMPLETE"

# Refuse to back up a media volume that isn't the one this database belongs to.
# The marker is what distinguishes real media storage from a freshly created,
# empty volume — without this check a backup could silently capture nothing.
if ! docker volume inspect "$MEDIA_VOLUME" >/dev/null 2>&1; then
    echo "ERROR: Media volume $MEDIA_VOLUME was not found." >&2
    exit 1
fi
if ! docker run --rm -v "$MEDIA_VOLUME":/data:ro "$HELPER_IMAGE" \
    test -f /data/.immutable-layout-v1; then
    echo "ERROR: $MEDIA_VOLUME carries no layout marker — it is empty, or it is" >&2
    echo "       not the media volume this deployment uses. Refusing to write a" >&2
    echo "       backup that would appear complete while holding no media." >&2
    exit 1
fi
# restore.sh still reads layout=legacy archives written before August 2026.
printf 'omeka-docker-backup-v2\nlayout=immutable\n' > "$BACKUP_DIR/BACKUP_FORMAT"
echo "    Layout:    immutable"

# Opt-in maintenance window: only restart services this script actually stops.
# This also stops background jobs inside PHP. External writers must be paused
# by the operator. No Docker pause is used: in-flight writes finish on shutdown.
STOPPED_SERVICES=()
resume_services() {
    local status=$?
    trap - EXIT
    if ((${#STOPPED_SERVICES[@]})); then
        (cd "$PROJECT_DIR" && docker compose start "${STOPPED_SERVICES[@]}") || status=1
    fi
    notify "$status"
    exit "$status"
}
trap resume_services EXIT
if [[ "$QUIESCE" == true ]]; then
    running="$(cd "$PROJECT_DIR" && docker compose ps --status running --format '{{.Service}}')"
    for service in web php; do
        if grep -Fxq "$service" <<< "$running"; then
            STOPPED_SERVICES+=("$service")
        fi
    done
    if ((${#STOPPED_SERVICES[@]})); then
        (cd "$PROJECT_DIR" && docker compose stop "${STOPPED_SERVICES[@]}")
    fi
fi

# --- 1. Make sure the database is up for the dump ---
# We never stop it; just confirm it is running and reachable.
if ! (cd "$PROJECT_DIR" && docker compose ps --status running --format '{{.Service}}' 2>/dev/null | grep -qx 'db'); then
    echo "==> Starting database for dump..."
    (cd "$PROJECT_DIR" && docker compose up -d db)
fi
echo "==> Waiting for database to be reachable..."
TRIES=0
until (cd "$PROJECT_DIR" && docker compose exec -T db sh -eu -c \
    "$DB_PASSWORD_SH"'exec mysql -h 127.0.0.1 -u"$MYSQL_USER" -p"$pw" "$MYSQL_DATABASE" -e "SELECT 1"' >/dev/null 2>&1); do
    TRIES=$((TRIES + 1))
    if [ "$TRIES" -ge 30 ]; then
        echo "ERROR: Database did not become ready."
        exit 1
    fi
    sleep 2
done

# --- 2. Database dump (live, consistent, no lock) ---
echo "==> Dumping MySQL database (live, --single-transaction)..."
# --single-transaction : consistent InnoDB snapshot without locking writers.
# --set-gtid-purged=OFF : skip the consistent-GTID snapshot, which on MySQL 8.4+
#   requires the global RELOAD/FLUSH_TABLES privilege (a FLUSH TABLES WITH READ
#   LOCK). The unprivileged "omeka" user doesn't have it, and GTID purge info is
#   irrelevant for a single-server backup/restore, so turning it off is safe.
# --routines --triggers : include stored programs and triggers.
# --no-tablespaces : the "omeka" user lacks the PROCESS privilege CREATE
#   TABLESPACE statements would need on restore.
# --skip-masking-policies : MySQL 9.2 added masking policies to the default
#   dump, and reading them needs SELECT on the mysql schema, which the "omeka"
#   user does not have. Without this, every dump prints a scary "SELECT command
#   denied ... column_masking_policy" error. Omeka defines no masking policies,
#   so there is nothing to lose. The option does not exist before 9.2, so ask
#   this mysqldump whether it knows the flag rather than assuming a version.
MYSQLDUMP_EXTRA_OPTS=""
if (cd "$PROJECT_DIR" && docker compose exec -T db mysqldump --help 2>/dev/null) \
    | grep -- '--skip-masking-policies\|--masking-policies' >/dev/null; then
    MYSQLDUMP_EXTRA_OPTS="--skip-masking-policies"
fi
# The `session` table is dumped without its rows. Omeka stores a session for
# every visit, crawlers included, so on a public site they are hundreds of
# thousands of rows that expire within days; a restore only logs people out.
# The structure comes first, so the file still ends with the main dump's
# completion marker, which is checked below.
(cd "$PROJECT_DIR" && docker compose exec -T db sh -eu -c "$DB_PASSWORD_SH"'
    set -- $1 --set-gtid-purged=OFF --no-tablespaces -u"$MYSQL_USER" -p"$pw"
    if [ "$(mysql -h 127.0.0.1 -u"$MYSQL_USER" -p"$pw" -N -e "SHOW TABLES LIKE \"session\"" "$MYSQL_DATABASE")" = session ]; then
        mysqldump "$@" --no-data "$MYSQL_DATABASE" session
    fi
    exec mysqldump "$@" \
        --single-transaction --routines --triggers \
        --ignore-table="$MYSQL_DATABASE.session" \
        "$MYSQL_DATABASE"
' sh "$MYSQLDUMP_EXTRA_OPTS") > "$BACKUP_DIR/omeka_db.sql"
if [ ! -s "$BACKUP_DIR/omeka_db.sql" ]; then
    echo "ERROR: Database dump is empty." >&2
    exit 1
fi
# mysqldump can report a per-object error, skip that object and still exit 0, so
# a non-empty file is not proof of a whole dump. It writes this trailer only
# after the last statement, which a truncated or aborted dump never reaches.
if ! tail -c 200 "$BACKUP_DIR/omeka_db.sql" | grep -q '^-- Dump completed'; then
    echo "ERROR: Database dump is truncated (no completion marker)." >&2
    exit 1
fi
echo "    Database: $(du -h "$BACKUP_DIR/omeka_db.sql" | cut -f1)"

# --- 3. Omeka persistent filesystem data (live) ---
echo "==> Backing up Omeka media volume (live)..."
docker run --rm \
    -v "$MEDIA_VOLUME":/data:ro \
    -v "$BACKUP_DIR":/backup \
    "$HELPER_IMAGE" tar czf /backup/omeka_media.tar.gz -C /data .
echo "    Media:    $(du -h "$BACKUP_DIR/omeka_media.tar.gz" | cut -f1)"

if docker volume inspect "$LOGS_VOLUME" >/dev/null 2>&1; then
    echo "==> Backing up Omeka logs volume (live)..."
    docker run --rm \
        -v "$LOGS_VOLUME":/data:ro \
        -v "$BACKUP_DIR":/backup \
        "$HELPER_IMAGE" tar czf /backup/omeka_logs.tar.gz -C /data .
fi

# --- 3b. Module/theme volumes (default layout, live) ---
# These volumes hold the admin-managed modules and themes. Deployments using
# compose.immutable.yml keep both in the image instead, so this is skipped.
# The caveat above applies doubly here: do not install/update modules or
# themes while the backup runs.
for name in omeka_modules omeka_themes; do
    if [[ "$name" == omeka_modules ]]; then VOLUME="$MODULES_VOLUME"; else VOLUME="$THEMES_VOLUME"; fi
    if [[ -n "$VOLUME" ]] && docker volume inspect "$VOLUME" > /dev/null 2>&1; then
        echo "==> Backing up ${name} volume (live)..."
        docker run --rm \
            -v "$VOLUME":/data:ro \
            -v "$BACKUP_DIR":/backup \
            "$HELPER_IMAGE" tar czf "/backup/${name}.tar.gz" -C /data .
        echo "    ${name}: $(du -h "$BACKUP_DIR/${name}.tar.gz" | cut -f1)"
    fi
done

# --- 3c. Caddy certificates (compose.tls.yml only, live) ---
# Certificates can always be issued again, so this is not about losing data:
# a restore onto a new host without them makes Caddy request fresh ones at
# once, and a few such restores in a week run into Let's Encrypt's limit of
# five identical certificates per week, leaving the site without HTTPS for
# days. The volume also holds the ACME account key. A renewal racing this
# live copy can leave one certificate half-written; Caddy then simply
# obtains it again after a restore.
if [[ -n "$CADDY_VOLUME" ]] && docker volume inspect "$CADDY_VOLUME" > /dev/null 2>&1; then
    echo "==> Backing up Caddy certificates (caddy_data, live)..."
    docker run --rm \
        -v "$CADDY_VOLUME":/data:ro \
        -v "$BACKUP_DIR":/backup \
        "$HELPER_IMAGE" tar czf /backup/caddy_data.tar.gz -C /data .
fi

# --- 3d. Matomo analytics (compose.analytics.yml only, live) ---
# The database with mysqldump --single-transaction, like Omeka's, so visitors
# keep being counted during the dump; and Matomo's own directory, whose
# config.ini.php holds the salt that its stored tokens and anonymized IDs
# depend on. Its caches (tmp/) and the GeoIP databases (re-downloaded by
# Matomo) are left out. Skipped with a warning when the services are not
# running: Omeka's own backup must not depend on its analytics.
if [[ -n "$MATOMO_DATA_VOLUME" ]]; then
    running="$(cd "$PROJECT_DIR" && docker compose ps --status running --format '{{.Service}}')"
    if grep -Fxq matomo-db <<< "$running"; then
        echo "==> Dumping Matomo's database (live, --single-transaction)..."
        (cd "$PROJECT_DIR" && docker compose exec -T matomo-db sh -eu -c '
            exec mysqldump -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" \
                --single-transaction --set-gtid-purged=OFF --no-tablespaces --skip-masking-policies \
                "$MYSQL_DATABASE"
        ') > "$BACKUP_DIR/matomo_db.sql"
        if ! grep -q '^-- Dump completed' < <(tail -c 200 "$BACKUP_DIR/matomo_db.sql"); then
            echo "ERROR: Matomo's database dump is incomplete." >&2
            exit 1
        fi
        echo "    matomo_db: $(du -h "$BACKUP_DIR/matomo_db.sql" | cut -f1)"
    else
        echo "WARNING: matomo-db is not running; Matomo's statistics are NOT in this backup." >&2
    fi
    if docker volume inspect "$MATOMO_DATA_VOLUME" > /dev/null 2>&1; then
        echo "==> Archiving Matomo's configuration..."
        docker run --rm \
            -v "$MATOMO_DATA_VOLUME":/data:ro \
            -v "$BACKUP_DIR":/backup \
            "$HELPER_IMAGE" tar czf /backup/matomo_data.tar.gz -C /data \
                --exclude ./tmp --exclude './misc/*.mmdb' .
    fi
fi

# --- 4. Search is derived state ---
# A live tar of Typesense's database is not a supported snapshot. Re-index from
# Omeka after disaster recovery instead of presenting it as a reliable backup.
echo "==> Search index omitted; regenerate it from Omeka after recovery."

# --- 5. Sideload directory ---
if [ -d "$PROJECT_DIR/sideload" ] && [ "$(ls -A "$PROJECT_DIR/sideload" 2>/dev/null)" ]; then
    echo "==> Backing up sideload directory..."
    tar czf "$BACKUP_DIR/sideload.tar.gz" -C "$PROJECT_DIR/sideload" .
    echo "    Sideload: $(du -h "$BACKUP_DIR/sideload.tar.gz" | cut -f1)"
else
    echo "==> Sideload directory is empty, skipping."
fi

# --- 6. Copy .env ---
if [ -f "$PROJECT_DIR/.env" ]; then
    cp "$PROJECT_DIR/.env" "$BACKUP_DIR/.env"
    chmod 600 "$BACKUP_DIR/.env"
    echo "==> Copied .env"
fi

# --- 6b. Secret files (compose.secrets.yml) ---
# Under the secrets overlay the credentials live in files outside .env; a
# backup without them could not be restored (OMEKA_SECRET_KEY in particular
# must match the encrypted values in the database). Same care as .env: 0600
# copies in a 0700 directory. Absent in the default, .env-based setup.
SECRET_LINES="$(python3 "$SCRIPT_DIR/compose-settings.py" secrets <<< "$COMPOSE_CONFIG")"
if [[ -n "$SECRET_LINES" ]]; then
    mkdir -m 700 "$BACKUP_DIR/secrets"
    while IFS=$'\t' read -r secret_name secret_path; do
        if [[ ! -f "$secret_path" ]]; then
            echo "ERROR: Secret file for $secret_name is missing: $secret_path" >&2
            exit 1
        fi
        cp "$secret_path" "$BACKUP_DIR/secrets/$secret_name"
        chmod 600 "$BACKUP_DIR/secrets/$secret_name"
    done <<< "$SECRET_LINES"
    echo "==> Copied secret files ($(wc -l <<< "$SECRET_LINES") from compose.secrets.yml)"
fi

LOCAL_CONFIG_SOURCE="$(cd "$PROJECT_DIR" && docker compose config --format json \
    | python3 -c '
import json, sys
config = json.load(sys.stdin)
for mount in config["services"]["php"].get("volumes", []):
    if mount.get("target") == "/var/www/html/config/local.config.php":
        print(mount.get("source", ""))
        break
')"
if [ -z "$LOCAL_CONFIG_SOURCE" ] || [ ! -f "$LOCAL_CONFIG_SOURCE" ]; then
    echo "ERROR: Cannot resolve the mounted Omeka local.config.php." >&2
    exit 1
fi
cp "$LOCAL_CONFIG_SOURCE" "$BACKUP_DIR/local.config.php"
chmod 600 "$BACKUP_DIR/local.config.php"
echo "==> Copied local.config.php"

# --- 7. Record image provenance when containers exist ---
if (cd "$PROJECT_DIR" && docker compose images --format json) > "$BACKUP_DIR/images.json" 2>/dev/null \
    && [ -s "$BACKUP_DIR/images.json" ]; then
    echo "==> Recorded container image provenance"
else
    rm -f "$BACKUP_DIR/images.json"
fi

# --- 8. Integrity manifest ---
# This detects interrupted transfers and accidental corruption. It is not an
# authenticity signature: store the backup off-host and encrypt it separately.
CHECKSUM_FILES=(BACKUP_FORMAT omeka_db.sql)
for file in omeka_media.tar.gz omeka_logs.tar.gz omeka_modules.tar.gz omeka_themes.tar.gz caddy_data.tar.gz matomo_db.sql matomo_data.tar.gz typesense_data.tar.gz sideload.tar.gz .env local.config.php images.json; do
    [ ! -f "$BACKUP_DIR/$file" ] || CHECKSUM_FILES+=("$file")
done
for file in "$BACKUP_DIR"/secrets/*; do
    [ ! -f "$file" ] || CHECKSUM_FILES+=("secrets/${file##*/}")
done
(cd "$BACKUP_DIR" && sha256sum "${CHECKSUM_FILES[@]}" > SHA256SUMS)

rm "$BACKUP_DIR/BACKUP_INCOMPLETE"
echo "==> Wrote SHA256SUMS"

# --- 9. Retention ---
# Deliberately last: nothing is deleted until the snapshot above is complete
# and checksummed, so a failed run can never cost us an older good copy.
# Where an incremental archiver (borg/restic) holds the real history off-host,
# --keep 1 leaves just the newest staging copy here.
if [[ "$KEEP" != 0 ]]; then
    echo ""
    echo "==> Pruning old backups (keeping the $KEEP newest)..."
    # Match only this script's own timestamp naming, never the parent and never
    # an operator's differently-named directory. Timestamps sort
    # lexicographically in chronological order, so a reverse name sort is a
    # newest-first list.
    mapfile -t SNAPSHOTS < <(
        find "$PROJECT_DIR/backups" -mindepth 1 -maxdepth 1 -type d \
            -name '20[0-9][0-9][0-1][0-9][0-3][0-9]-[0-2][0-9][0-5][0-9][0-5][0-9]' \
            -printf '%f\n' 2>/dev/null | sort -r
    )
    pruned=0
    complete_kept=0
    for name in "${SNAPSHOTS[@]}"; do
        candidate="$PROJECT_DIR/backups/$name"
        # Unfinished directories do not count toward the retention total: an
        # abandoned one must not push a good backup out of the window. A recent
        # one may belong to a concurrent run or be worth a look, so it stays;
        # after two days it is only disk space, up to a full backup's worth.
        if [[ -e "$candidate/BACKUP_INCOMPLETE" ]]; then
            if [[ -n "$(find "$candidate/BACKUP_INCOMPLETE" -mmin +2880)" ]]; then
                rm -rf -- "$candidate"
                echo "    pruned $name (never finished)"
                pruned=$((pruned + 1))
            else
                echo "    kept   $name (unfinished; pruned once it is two days old)"
            fi
            continue
        fi
        if (( complete_kept < KEEP )); then
            complete_kept=$((complete_kept + 1))
            continue
        fi
        # Never touch the snapshot just written, whatever the arithmetic says.
        [[ "$candidate" != "$BACKUP_DIR" ]] || continue
        rm -rf -- "$candidate"
        echo "    pruned $name"
        pruned=$((pruned + 1))
    done
    (( pruned )) || echo "    nothing to prune"
fi

echo ""
echo "==> Backup complete: $BACKUP_DIR"
ls -lhA "$BACKUP_DIR"
echo ""
echo "To migrate, copy this directory to the new server and run:"
echo "  bash scripts/restore.sh <backup-directory>"
