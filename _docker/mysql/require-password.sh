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
esac
exec docker-entrypoint.sh "$@"
