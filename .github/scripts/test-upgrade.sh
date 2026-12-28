#!/usr/bin/env bash
# Upgrade test: installs the previous release from its tag, fills it, updates it
# to this checkout the documented way (same .env, scripts/rebuild-code.sh --all)
# and checks that everything is still there. Removes both stacks at the end.
#
# Honours SMOKE_HTTP_PORT (default 80). Needs a disposable checkout.

set -Eeuo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=.github/scripts/omeka-session.sh
. .github/scripts/omeka-session.sh

if [[ -e .env ]]; then
    echo "Refusing to run over an existing .env. Use a clean, disposable checkout." >&2
    exit 1
fi
# Exported, so it beats the directory's name in every compose call below: the
# clean-up removes volumes and must never reach another stack.
export COMPOSE_PROJECT_NAME="omeka-upgrade-${GITHUB_RUN_ID:-$$}"
port="${SMOKE_HTTP_PORT:-80}"
url="http://127.0.0.1:${port}"
new="$PWD"
old="$(mktemp -d)"
jar="$(mktemp)"

log() { printf '\n==> %s\n' "$*"; }
cleanup() {
    local status=$?
    trap - EXIT
    if ((status != 0)); then
        log "FAILURE — service state and logs:"
        docker compose ps || true
        docker compose logs --tail 150 || true
    fi
    docker compose down -v --remove-orphans >/dev/null 2>&1 || true
    rm -rf -- "$old" "$jar" "$new/.env"
    exit "$status"
}

# The newest release that is not this commit: on a release tag, the one before.
previous="$(git ls-remote --tags origin 'v*' | python3 -c '
import re, sys
tags = {}
for line in sys.stdin:  # an annotated tag has a second line, with its commit
    commit, ref = line.split()
    match = re.fullmatch(r"refs/tags/(v(\d+)\.(\d+)\.(\d+))(?:\^\{\})?", ref)
    if match:
        tags[tuple(map(int, match.groups()[1:]))] = match[1], commit
print(next((name for _, (name, commit) in sorted(tags.items(), reverse=True) if commit != sys.argv[1]), ""))
' "$(git rev-parse HEAD)")"
if [[ -z "$previous" ]]; then
    echo "No earlier release tag at origin (a fork without tags?): nothing to upgrade from."
    exit 0
fi
trap cleanup EXIT

log "Installing $previous..."
# Only when it is missing, as in CI: --depth 1 would cut off a full clone's history.
git rev-parse --quiet --verify "refs/tags/$previous" >/dev/null \
    || git fetch --quiet --depth 1 origin "refs/tags/$previous:refs/tags/$previous"
git archive "$previous" | tar -xf - -C "$old"
cat > "$old/.env" <<CONFIG
COMPOSE_PROFILES=search
MYSQL_PASSWORD=ci-upgrade-password
TYPESENSE_API_KEY=ci-typesense-key
NGINX_PORT=${port}
OMEKA_ADMIN_EMAIL=admin@example.com
OMEKA_ADMIN_USERNAME=ci-admin
OMEKA_ADMIN_PASSWORD=ci-admin-password
OMEKA_TITLE=Upgrade test
CONFIG
cp "$old/.env" "$new/.env"
(cd "$old" && docker compose up -d --build --wait --wait-timeout 900)
images() { docker compose ps -q web php db typesense | xargs docker inspect -f '{{.Image}}' | sort; }
images > "$old/images.before"

log "Filling it..."
item=$(create_site upgrade 'Written before the upgrade')
[[ "$(sign_in "$url" "$jar" admin@example.com ci-admin-password)" == "302 "*/admin ]]
docker compose exec -T php sh -c 'printf %s media-marker > files/ci-upgrade.txt'
tar -cf - -C .github/fixtures ImmutableProbe | docker compose exec -T php tar -xf - -C modules
search() {
    docker compose exec -T php curl -fsS -H 'X-TYPESENSE-API-KEY: ci-typesense-key' "$@" 2>/dev/null
}
search http://typesense:8108/collections -d '{"name":"ci","fields":[{"name":"title","type":"string"}]}' >/dev/null

log "Updating it to this checkout..."
bash scripts/rebuild-code.sh --all

log "Checking what should have survived..."
images > "$old/images.after"
if [[ -n "$(comm -12 "$old/images.before" "$old/images.after")" ]]; then
    echo "A service still runs its image of $previous" >&2
    exit 1
fi
grep -qF 'Written before the upgrade' <<< "$(curl -fsS "$url/s/upgrade/item/$item")"
echo "    content: OK"
[[ "$(docker compose exec -T php cat files/ci-upgrade.txt)" == media-marker ]]
docker compose exec -T php test -f modules/ImmutableProbe/Module.php
echo "    media and live modules: OK"
[[ "$(curl -sS -b "$jar" -o /dev/null -w '%{http_code}' "$url/admin")" == 200 ]]
echo "    a user signed in before the upgrade still is: OK"
grep -qF '"name":"ci"' <<< "$(search http://typesense:8108/collections)"
echo "    search index: OK"
if docker compose logs --no-color db typesense | grep -E '\[ERROR\]|Permission denied'; then
    echo "The database or the search service reported an error on the existing data" >&2
    exit 1
fi

log "Upgrade from $previous passed."
