#!/usr/bin/env bash
# One safe entry point for updating configured modules and themes everywhere.

set -Eeuo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/update-extensions.sh [--dry-run] [--no-backup] [--rebuild] [--pull]

Updates module/theme release pins and the code the site runs. When the active
Compose stack keeps modules/themes on volumes, the live volumes are refreshed
in place and the images are left alone; when the code is image-managed, the
PHP and nginx images are rebuilt instead. Pending module database migrations
are applied at the end.

  --dry-run    Check pinned GitHub releases; change nothing.
  --no-backup  Skip the normal database/media/extension backup.
  --rebuild    Also rebuild the images on a volume-backed stack, so a fresh
               volume would be seeded with the new pins.
  --pull       Refresh Dockerfile base images while rebuilding (implies
               --rebuild).
EOF
}

dry_run=false
backup=true
rebuild=false
rebuild_args=()
while (($#)); do
    case "$1" in
        --dry-run) dry_run=true ;;
        --no-backup) backup=false ;;
        --rebuild) rebuild=true ;;
        --pull) rebuild=true; rebuild_args+=(--pull) ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/.."

if [[ "$dry_run" == true ]]; then
    exec bash scripts/update-module.sh --dry-run
fi

# In the default layout, persistent volumes shadow modules/themes in the image,
# so the site runs whatever the volumes hold. Detect that layout up front.
compose_config="$(docker compose config --format json)"
setting() { python3 scripts/compose-settings.py "$@" <<< "$compose_config"; }
volume_layout=false
[[ "$(setting extension-layout)" != volume ]] || volume_layout=true

# Module install/update/upgrade code runs inside omeka-s-cli and may encrypt
# or decrypt settings with OMEKA_SECRET_KEY (the Common module) or reach
# Typesense. With compose.secrets.yml, `docker compose exec` sessions see only
# the *_FILE paths, not the values the entrypoint exported to php-fpm, so load
# them for those commands exactly as the .env-based setup would provide them.
php_cli=(docker compose exec -T php)
if grep -qxE 'OMEKA_SECRET_KEY_FILE|TYPESENSE_API_KEY_FILE' <<< "$(setting php-env-names)"; then
    # shellcheck disable=SC2016 # expanded by the container's shell, not here
    php_cli+=(sh -c '
        if [ -n "${OMEKA_SECRET_KEY_FILE:-}" ]; then OMEKA_SECRET_KEY="$(cat "$OMEKA_SECRET_KEY_FILE")"; export OMEKA_SECRET_KEY; fi
        if [ -n "${TYPESENSE_API_KEY_FILE:-}" ]; then TYPESENSE_API_KEY="$(cat "$TYPESENSE_API_KEY_FILE")"; export TYPESENSE_API_KEY; fi
        exec "$@"' sh)
fi

if [[ "$backup" == true ]]; then
    echo "Backing up before extension updates..."
    bash scripts/backup.sh
fi

# This updates every pinned release manifest. A rebuild only matters where the
# image is what the site runs; on a volume-backed stack it would just reseed
# volumes that already exist, so it is skipped unless asked for. The image then
# lags the pins until the next rebuild (update-omeka.sh, rebuild-code.sh, or
# --rebuild here), which only shows if the extension volumes are recreated.
if [[ "$volume_layout" == true && "$rebuild" != true ]]; then
    bash scripts/update-module.sh --no-rebuild
else
    bash scripts/update-module.sh "${rebuild_args[@]}"
fi

if [[ "$volume_layout" != true ]]; then
    echo "Extension code is image-managed; no live volume sync is needed."
else

# Use only manifests selected by the active Compose stack. Reading deploy/*
# here would install AMIRA extensions on an unrelated, generic deployment.
mapfile -t module_manifests < <(setting manifests modules)

# The module folder a URI unpacks to, lowercased:
#   gh:owner/Omeka-S-module-Log, .../v1.7.1/DRESeo.zip, .../Common-3.4.98.zip
module_name() {
    local name="${1%/}"
    name="${name##*/}"
    name="${name%%#*}"
    name="${name%.zip}"
    name="${name%.git}"
    name="${name#Omeka-S-module-}"
    name="$(sed -E 's/-v?[0-9]+(\.[0-9]+)+.*$//' <<< "$name")"
    printf '%s\n' "${name,,}"
}

is_pin() { [[ "$1" == gh:* || "$1" == http://* || "$1" == https://* || "$1" == git://* ]]; }

# "<manifest><TAB><uri> [target]" for every entry that names its own source.
manifest_entries() {
    local manifest entry
    for manifest in "$@"; do
        [[ -f "$manifest" ]] || continue
        while IFS= read -r entry; do
            is_pin "$entry" || continue
            printf '%s\t%s\n' "$manifest" "$entry"
        done < <(sh scripts/manifest-lines.sh "$manifest")
    done
}

# Module folders the manifests pin to a URL, lowercased. These are refreshed
# from their pinned release below, so the registry must not touch them: its
# "latest" can lag the pin (`module:update --all` flags any difference, even a
# downgrade) and its ID can differ in case, which unpacks a second, stale copy
# beside the live module (DRESEO next to DRESeo).
module_entries="$(manifest_entries "${module_manifests[@]}")"
pinned="$(while IFS=$'\t' read -r _ uri; do
    [[ -z "$uri" ]] || module_name "$uri"
done <<< "$module_entries" | sort -u)"

echo "Updating registry-backed live modules..."
registry_list="$(docker compose exec -T php omeka-s-cli module:list --base-path /var/www/html)"
while IFS= read -r module_id; do
    [[ -n "$module_id" ]] || continue
    if printf '%s\n' "$pinned" | grep -Fxq "${module_id,,}"; then
        echo "Skipping $module_id: pinned in a manifest"
        continue
    fi
    # Migrations run once at the end, for every module that needs them.
    "${php_cli[@]}" omeka-s-cli module:update \
        --base-path /var/www/html "$module_id" </dev/null
done < <(printf '%s\n' "$registry_list" | awk -F '|' '$8 ~ /yes/ {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2
    }')

# The default and IIIF modules seed a new site; after that its admin decides. One whose
# folder was deleted must not come back with an update.
live_modules="$(docker compose exec -T php sh -c \
    'find /var/www/html/modules -mindepth 1 -maxdepth 1 -type d -printf "%f\n"' </dev/null)"
while IFS=$'\t' read -r manifest uri; do
    [[ -n "$uri" ]] || continue
    uri="${uri%%[[:space:]]*}"
    if [[ "$manifest" == _docker/default-modules.txt || "$manifest" == _docker/iiif-modules.txt ]] \
        && ! grep -Fxq "$(module_name "$uri")" <<< "${live_modules,,}"; then
        echo "Skipping $uri: removed from this site"
        continue
    fi
    echo "Refreshing live module: $uri"
    "${php_cli[@]}" omeka-s-cli module:download \
        --force --upgrade --base-path /var/www/html "$uri" </dev/null
done <<< "$module_entries"

read_theme_manifest() {
    local manifest="$1" uri target before after created old
    while read -r uri target _; do
        before="$(docker compose exec -T php sh -c \
            'find /var/www/html/themes -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort' </dev/null)"
        echo "Refreshing live theme: $uri${target:+ -> $target}"
        docker compose exec -T php omeka-s-cli theme:download \
            --force --base-path /var/www/html "$uri" </dev/null
        [[ -n "${target:-}" ]] || continue
        after="$(docker compose exec -T php sh -c \
            'find /var/www/html/themes -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort' </dev/null)"
        created="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
        # Some themes already download into their requested target directory.
        if [[ -z "$created" ]] && printf '%s\n' "$after" | grep -Fxq "$target"; then
            continue
        fi
        [[ -n "$created" && "$created" != *$'\n'* ]] || {
            echo "Could not identify the downloaded directory for $uri" >&2
            return 1
        }
        [[ "$created" != "$target" ]] || continue
        old="/tmp/${target}.before-extension-update"
        docker compose exec -T php sh -c '
            set -eu
            source=$1 target=$2 old=$3
            test -d "/var/www/html/themes/$source"
            test ! -e "$old"
            if test -d "/var/www/html/themes/$target"; then
                mv "/var/www/html/themes/$target" "$old"
            fi
            mv "/var/www/html/themes/$source" "/var/www/html/themes/$target"
            rm -rf -- "$old"
        ' sh "$created" "$target" "$old" </dev/null
    done < <(sh scripts/manifest-lines.sh "$manifest")
}

# Not the bundled default themes: sites edit those in place, and nothing here
# has ever replaced them.
while IFS= read -r manifest; do
    [[ "$manifest" != _docker/default-themes.txt && -f "$manifest" ]] || continue
    read_theme_manifest "$manifest"
done < <(setting manifests themes)
fi

# A module can already contain newer code before this command starts (for
# example after an interrupted prior run), so apply every remaining migration.
module_list="$(docker compose exec -T php omeka-s-cli module:list --base-path /var/www/html)"
while IFS= read -r module_id; do
    [[ -n "$module_id" ]] || continue
    echo "Applying pending module migration: $module_id"
    "${php_cli[@]}" omeka-s-cli module:upgrade \
        --base-path /var/www/html "$module_id" </dev/null
done < <(printf '%s\n' "$module_list" | awk -F '|' '$4 ~ /needs_upgrade/ {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2
    }')

echo "Extension update complete."
docker compose exec -T php omeka-s-cli module:list --base-path /var/www/html
docker compose exec -T php omeka-s-cli theme:list --base-path /var/www/html
