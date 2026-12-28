#!/bin/sh
# Refuses to start without a database password. MySQL's own entrypoint would
# initialise the data volume without the Omeka user instead, and that volume
# would have to be deleted to try again.
#
# Checked here because Compose cannot: a ${VAR:?} inside another variable's
# default fails before Compose 5.1 even when the outer variable is set.
case "${MYSQL_PASSWORD:-}" in
    compose.secrets.yml-is-not-loaded*)
        echo "ERROR: SECRETS_DIR is set but compose.secrets.yml is not in COMPOSE_FILE. Add it, or remove SECRETS_DIR and set MYSQL_PASSWORD in .env." >&2
        exit 1 ;;
    "")
        if [ -z "${MYSQL_PASSWORD_FILE:-}" ]; then
            echo "ERROR: You must set MYSQL_PASSWORD in .env." >&2
            exit 1
        fi ;;
    # What .env.example held up to v2.15.1, published with it. A new site must
    # not start with it; one that already did keeps working.
    your_secure_mysql_password_here)
        if [ ! -d /var/lib/mysql/mysql ]; then
            echo "ERROR: MYSQL_PASSWORD in .env is still the published sample. Set your own, for example the output of: openssl rand -hex 24" >&2
            exit 1
        fi
        echo "WARNING: MYSQL_PASSWORD is the published sample. To change it, see docs/CONFIGURATION.md#changing-the-database-password." >&2 ;;
esac
exec docker-entrypoint.sh "$@"
