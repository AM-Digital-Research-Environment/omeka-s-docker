#!/bin/sh
# compose.analytics.yml: prepare Matomo's writable directory and the static
# files the web nginx serves, then start PHP-FPM. Runs as www-data.
set -eu

code=/usr/src/matomo
data=/var/lib/matomo
static=/srv/matomo-static

# bootstrap.php points Matomo's user path here: config.ini.php, caches and
# GeoIP databases. Matomo creates what it needs below these.
mkdir -p "$data/config" "$data/tmp" "$data/misc/user"
# Dependency-injection overrides Matomo reads from its user path. The GeoIP2
# databases (downloaded from Matomo's admin, System > Geolocation) must land
# in the writable volume, not beside the read-only code.
cat > "$data/config/config.php.new" <<'PHP'
<?php
// Written by entrypoint.sh at every start; changes here are lost.
return [
    'path.geoip2' => '/var/lib/matomo/misc/',
];
PHP
mv "$data/config/config.php.new" "$data/config/config.php"

# Settings this layout needs, between Matomo's defaults (global.ini.php) and
# the instance's own config.ini.php, which can still override them.
cat > "$data/config/common.config.ini.php.new" <<'INI'
; <?php exit; ?> DO NOT REMOVE THIS LINE
; Written by entrypoint.sh (compose.analytics.yml) at every start; changes here
; are lost. Put instance settings in config.ini.php (./console config:set).
[General]
; Matomo lives at /analytics/ on a site whose other paths belong to Omeka:
; keep its login cookies there.
login_cookie_path = "/analytics/"
; The code is read-only image content: Matomo is upgraded by rebuilding the
; image, never from its own interface, and plugins cannot be installed from
; the Marketplace or uploaded.
enable_auto_update = 0
enable_plugin_upload = 0

[Tracker]
; The opt-out ("ignore") cookie, likewise.
cookie_path = "/analytics/"
INI
mv "$data/config/common.config.ini.php.new" "$data/config/common.config.ini.php"

# Static files for /analytics/ in the web nginx: an allowlist of file types,
# so no PHP source, configuration or test page is ever on that side. Copied
# again only when the image changes (the marker holds the release and the
# list of files).
if [ -d "$static" ]; then
    list="$(mktemp)"
    (
        cd "$code"
        find . -type f \( \
            -name '*.js' -o -name '*.css' -o -name '*.png' -o -name '*.gif' -o \
            -name '*.jpg' -o -name '*.jpeg' -o -name '*.svg' -o -name '*.ico' -o \
            -name '*.webp' -o -name '*.woff' -o -name '*.woff2' -o -name '*.ttf' -o \
            -name '*.eot' \) \
            ! -path './config/*' ! -path './tmp/*' ! -path '*/tests/*' ! -path '*/test/*' \
            | sort
    ) > "$list"
    marker="${MATOMO_VERSION:-unknown} $(md5sum < "$list" | cut -d' ' -f1)"
    if [ "$(cat "$static/.release" 2>/dev/null || true)" != "$marker" ]; then
        echo "matomo-entrypoint: copying static files for Matomo ${MATOMO_VERSION:-?} to $static"
        # Into a fresh directory first, then swapped in, so nginx never serves
        # a half-copied tree for long.
        staging="$static/.staging"
        rm -rf "$staging"
        mkdir -p "$staging"
        (cd "$code" && tar -cf - -T "$list") | tar -xf - -C "$staging"
        find "$static" -mindepth 1 -maxdepth 1 ! -name '.staging' -exec rm -rf {} +
        find "$staging" -mindepth 1 -maxdepth 1 -exec mv {} "$static/" \;
        rmdir "$staging"
        printf '%s\n' "$marker" > "$static/.release"
    fi
    rm -f "$list"
fi

exec "$@"
