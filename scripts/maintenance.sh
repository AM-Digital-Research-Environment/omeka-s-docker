#!/usr/bin/env bash
# Housekeeping for a running site: old visitor sessions and large log files.
#
# Usage: bash scripts/maintenance.sh [--dry-run] [--session-days N] [--log-max-mb N]
# Cron:  30 2 * * * cd /path/to/omeka-s-docker && bash scripts/maintenance.sh
#
# Sessions: Omeka stores a database row for every visit, crawlers included, and
# keeps it for 14 days (OMEKA_SESSION_LIFETIME). This deletes the ones nobody
# is signed in with once they are N days old (default 1). Sessions of signed-in
# users are left to expire by themselves, so no one is logged out. Deleted in
# small batches, so the site stays responsive. The freed space is reused by
# MySQL; the file itself shrinks only with OPTIMIZE TABLE (docs/DB_TUNING.md).
#
# Logs: Omeka never rotates logs/application.log. Past N MB (default 20) it is
# renamed to application.log.1 and the older ones move up; four are kept.

set -Eeuo pipefail

dry_run=false
session_days=1
log_max_mb=20
while (($#)); do
    case "$1" in
        --dry-run) dry_run=true ;;
        --session-days) session_days="${2:-}"; shift ;;
        --log-max-mb) log_max_mb="${2:-}"; shift ;;
        -h|--help) sed -n '2,5s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift || true
done
for value in "$session_days" "$log_max_mb"; do
    [[ "$value" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "--session-days and --log-max-mb take a whole number above 0." >&2; exit 2; }
done

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Runs the SQL on standard input. The password is read inside the container,
# never here (as in backup.sh).
# shellcheck disable=SC2016 # expanded by the container's shell, not here
sql() {
    docker compose exec -T db sh -eu -c '
        MYSQL_PWD="${MYSQL_PASSWORD:-}"
        if [ -n "${MYSQL_PASSWORD_FILE:-}" ]; then MYSQL_PWD="$(cat "$MYSQL_PASSWORD_FILE")"; fi
        export MYSQL_PWD
        exec mysql -h 127.0.0.1 -u"$MYSQL_USER" -N "$MYSQL_DATABASE"'
}

# Laminas keeps the signed-in user under this name in the session data.
where="modified < UNIX_TIMESTAMP() - $((session_days * 86400)) AND data NOT LIKE '%Laminas_Auth%'"

# A new Omeka S 4.3 site indexes only `id`, so "the oldest 5000" would sort the
# whole table for every batch, and runs out of /tmp on a large one. This walks the primary key
# once instead, 5000 rows at a time. READ COMMITTED releases the locks of the
# rows a batch looks at but keeps.
delete_sessions() {
    local rows="$1" i
    echo "SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;"
    echo "SET @deleted = 0, @from = (SELECT MIN(id) FROM session);"
    for ((i = 0; i <= rows / 5000; i++)); do
        echo "SET @to = (SELECT id FROM session WHERE id >= @from ORDER BY id LIMIT 5000, 1);"
        echo "DELETE FROM session WHERE id >= @from AND (@to IS NULL OR id < @to) AND $where;"
        echo "SET @deleted = @deleted + ROW_COUNT(), @from = @to;"
    done
    echo "SELECT @deleted;"
}

if [[ "$dry_run" == true ]]; then
    echo "Sessions that would be deleted: $(sql <<< "SELECT COUNT(*) FROM session WHERE $where")"
else
    rows="$(sql <<< "SELECT COUNT(*) FROM session")"
    [[ "$rows" =~ ^[0-9]+$ ]] || { echo "Unexpected answer from MySQL: $rows" >&2; exit 1; }
    deleted="$(delete_sessions "$rows" | sql)"
    echo "Deleted $deleted anonymous session(s) older than $session_days day(s)."
fi

# Omeka opens the log anew for each request, so renaming it is safe; a request
# in progress finishes writing to the renamed file.
docker compose exec -T php sh -eu -c '
    log=/var/www/html/logs/application.log
    size=0
    [ ! -f "$log" ] || size=$(($(wc -c < "$log") / 1048576))
    if [ "$size" -lt "$1" ]; then
        echo "application.log is ${size} MB: not rotated."
    elif [ "$2" = true ]; then
        echo "application.log is ${size} MB: would be rotated."
    else
        for n in 3 2 1; do
            [ ! -f "$log.$n" ] || mv -f "$log.$n" "$log.$((n + 1))"
        done
        mv "$log" "$log.1"
        echo "Rotated application.log (${size} MB)."
    fi' sh "$log_max_mb" "$dry_run" </dev/null
