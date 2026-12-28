#!/usr/bin/env bash
# Rebuild and deploy the matching immutable PHP/nginx code images, with the
# current OS security updates; with --all, every image this stack builds here.

set -Eeuo pipefail

all=false
refresh=false
pull=false
start=true

usage() {
    cat <<'EOF'
Usage: scripts/rebuild-code.sh [--all] [--refresh] [--pull] [--no-start]

Every run applies the current security updates of the images' operating systems.

  --all       Also rebuild and restart the other images built here: database,
              search, HTTPS, statistics, a deployment overlay's own. The
              database restarts, so the site is down for about a minute.
  --refresh   Invalidate module/theme download layers (for floating refs).
  --pull      Refresh Dockerfile base images before building.
  --no-start  Build the images without replacing running containers.
EOF
}

while (($#)); do
    case "$1" in
        --all) all=true ;;
        --refresh) refresh=true ;;
        --pull) pull=true ;;
        --no-start) start=false ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/.."

command -v docker >/dev/null 2>&1 || { echo "docker is required" >&2; exit 1; }
docker compose version >/dev/null

# By default modules/ and themes/ live on Docker volumes that shadow whatever
# this rebuild bakes; compose.immutable.yml drops them back into the image.
compose_config="$(docker compose config --format json 2>/dev/null || true)"
layout="$(python3 scripts/compose-settings.py extension-layout <<< "$compose_config" 2>/dev/null || true)"
source="$(python3 scripts/compose-settings.py image-source <<< "$compose_config" 2>/dev/null || true)"
if [[ "$layout" == volume ]]; then
    echo "NOTE: modules and themes are admin-managed on Docker volumes, which shadow"
    echo "      the image content built here. This rebuild updates Omeka core, PHP,"
    echo "      and nginx — but NOT modules/themes. Manage those in the admin UI"
    echo "      (EasyAdmin), or live in the container:"
    echo "        docker compose exec php omeka-s-cli module:download <module>"
    echo "      To make them image content instead, layer compose.immutable.yml."
fi

if [[ "$refresh" == true ]]; then
    OMEKA_ASSET_REFRESH="$(date -u +%Y%m%dT%H%M%SZ)"
    export OMEKA_ASSET_REFRESH
fi

# Docker reuses the layer that installs OS updates for as long as its inputs
# stay the same, so the date is one of them (ARG in every Dockerfile here).
export OS_PACKAGE_REFRESH="${OS_PACKAGE_REFRESH:-$(date -u +%Y-%m-%d)}"

build_args=()
[[ "$pull" == true ]] && build_args+=(--pull)

# What to build here, and what to restart afterwards.
if [[ "$all" == true ]]; then
    # Not images built from a remote repository (amira-mcp): those have their
    # own version and update script.
    local_builds="$(python3 scripts/compose-settings.py local-builds <<< "$compose_config")"
    mapfile -t builds < <(printf '%s' "$local_builds")
elif [[ "$source" == pull ]]; then
    builds=()
else
    builds=(php web)
fi
services=("${builds[@]}")

if [[ "$source" == pull ]]; then
    echo "Pulling the published images (compose.images.yml)..."
    docker compose pull php web db
    services=(php web db "${builds[@]}")
fi
if ((${#builds[@]} > 0)); then
    echo "Building ${builds[*]}..."
    docker compose build "${build_args[@]}" "${builds[@]}"
fi

if [[ "$start" != true ]]; then
    echo "Images ready. Running services were not changed."
    exit 0
fi

echo "Replacing application containers while preserving database and media volumes..."
web_before="$(docker compose ps -q web 2>/dev/null || true)"
docker compose up -d "${services[@]}"
# Compose recreates web only when its image or service definition changed. Its
# configuration is mostly mounted templates (nginx.conf, the overlays'
# location files) that the entrypoint renders at start, so an edit to one
# alone left nginx running the old configuration. Restart a web container
# that survived the `up` so the rendered configuration always matches the
# checkout.
web_after="$(docker compose ps -q web)"
if [[ -n "$web_before" && "$web_before" == "$web_after" ]]; then
    echo "Restarting web to apply its mounted configuration..."
    docker compose restart web
fi

deadline=$((SECONDS + 600))
for service in "${services[@]}"; do
    while :; do
        container_id="$(docker compose ps -q "$service")"
        # An overlay's service may have no health check; running is all it says.
        status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container_id" 2>/dev/null || echo unknown)"
        [[ "$status" == healthy || "$status" == running ]] && break
        if ((SECONDS > deadline)); then
            echo "Timed out waiting for $service (last status: $status)." >&2
            docker compose ps >&2 || true
            exit 1
        fi
        sleep 5
    done
    echo "  $service: healthy"
done

echo "Immutable code deployment complete. Database and media volumes were retained."
