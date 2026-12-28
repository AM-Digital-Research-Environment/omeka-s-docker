FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS toolfetcher

ARG VERSION=1.0.1
ARG SHA=d56c588c8fa968e8b017d3c0f874f0beb683d3ac50428903f1e292a1599fc198

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

RUN apk add --no-cache curl \
    && curl --fail --show-error --location --retry 5 --retry-all-errors \
        https://github.com/GhentCDH/Omeka-S-Cli/releases/download/v${VERSION}/omeka-s-cli.phar \
        --output /omeka-s-cli.phar \
    && echo "${SHA} /omeka-s-cli.phar" | sha256sum -c -

# Build-time tool images, declared as named stages purely so Dependabot tracks
# them. Its Docker parser only reads `FROM` lines — an image named inline in
# `COPY --from=` or `RUN --mount=from=` is invisible to it, so those pins would
# silently never be offered an update. Referencing the stage name below keeps
# one `FROM` line per tool as the single place a bump has to land.
FROM ghcr.io/mlocati/php-extension-installer:2.13.4@sha256:584fcc217b94a10187367552f6571cd8680ee4bf22bd752f1087a7d55e35e7de AS php-extension-installer
FROM composer/composer:2.11.4-bin@sha256:d3e0428ae2845c9a97ffc106720a3eacd8316729f976b760b29c226a84fce6af AS composer-bin

FROM php:8.5.13-fpm-trixie@sha256:d553ecd923f2c205b416b0823015d9dc1553ac6f45cc9eda534eccb5fa7fd1d9 AS php-build

# How the php image is put together:
#
#   php-build    PHP, its extensions (compiled here) and the runtime tools
#   omeka-code   php-build + Omeka, its modules and themes, all downloaded
#   php-os       php-build + today's Debian updates - the compiler
#   runtime      php-os as one layer + the code from omeka-code + settings
#
# omeka-code and php-os are siblings on purpose: applying OS updates neither
# compiles an extension nor downloads a module again, so it cannot change which
# version of a module is in the image either.

ARG OMEKA_ROOT=/var/www/html

# We're never going to be able to give feedback to apt during build
ENV DEBIAN_FRONTEND=noninteractive

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# No upgrade here: the php-os stage does it, where it can be repeated.
RUN apt-get update && apt-get install -y --no-install-recommends \
    libgmp10 \
    libtidy58 \
    ghostscript \
    imagemagick \
    libvips-tools \
    poppler-utils \
    # Runtime tools needed by entrypoint and module scripts
    curl \
    git \
    wget \
    unzip \
    # Healthcheck dependency
    libfcgi-bin \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Install PHP extensions
RUN --mount=type=bind,from=php-extension-installer,source=/usr/bin/install-php-extensions,target=/usr/local/bin/install-php-extensions \
    install-php-extensions \
    apcu-5.2.0 \
    bcmath \
    exif \
    gd \
    gettext \
    gmp \
    imagick \
    intl \
    mysqli \
    opcache \
    pdo_mysql \
    sockets \
    tidy \
    xsl \
    zip

# Production php.ini. The memory_limit raise here is build-time headroom for
# the omeka-s-cli and composer runs below; at runtime uploads.ini (baked in
# near the end of this stage and bind-mounted over by docker-compose.yml) is
# the single source of truth for memory, upload and execution-time limits.
# The other runtime tuning files are baked in after the download layers too,
# so adjusting them never re-downloads Omeka core, modules and themes.
RUN mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" \
    && sed -i -e 's/^memory_limit = 128M$/memory_limit = 512M/' "$PHP_INI_DIR/php.ini" \
    && grep -qx 'memory_limit = 512M' "$PHP_INI_DIR/php.ini"

# The Compose healthcheck probes this endpoint directly with cgi-fcgi. Keeping
# the probe local avoids downloading and executing a floating script from a
# third-party repository during every image build.
RUN echo "pm.status_path = /status" >> /usr/local/etc/php-fpm.d/zz-docker.conf

# Runtime pool tuning is written under /run (tmpfs) because the application
# container's root filesystem is read-only. PHP-FPM loads this second include
# after its image-baked pool configuration.
RUN echo "include=/run/php-fpm/*.conf" >> /usr/local/etc/php-fpm.conf

RUN chown -R www-data:www-data "$OMEKA_ROOT" \
    && chmod -R u=rwX,go=rX "$OMEKA_ROOT" \
    && chown www-data:www-data /usr/local/etc/php-fpm.d \
    # omeka-s-cli caches into $HOME/.cache, which is /var/www for www-data
    && mkdir -p /var/www/.cache \
    && chown www-data:www-data /var/www/.cache

COPY --from=toolfetcher --chmod=0755 /omeka-s-cli.phar /usr/local/bin/omeka-s-cli
COPY --from=composer-bin /composer /usr/bin/composer

FROM php-build AS omeka-code

ARG OMEKA_ROOT=/var/www/html
ARG OMEKA_VERSION=4.3.0
ARG EXTRA_MODULES_FILE=_docker/empty-modules.txt
ARG EXTRA_THEMES_FILE=_docker/empty-themes.txt
ARG EXTRA_MODULES=""
ARG EXTRA_THEMES=""
ARG ENABLE_IIIF=false
ARG OMEKA_ASSET_REFRESH=stable

USER www-data

# Composer's default cache dir is $HOME/.composer (= /var/www/.composer), which
# is root-owned and unwritable by www-data, so composer would run cacheless,
# re-download all package metadata on every run, and intermittent truncated
# fetches surface as bogus dependency conflicts. Redirect it to the
# www-data-owned /var/www/.cache created just above. Set here, before the
# first build-time Composer run: omeka-s-cli's module:download runs composer
# install for modules that ship a composer.lock without vendor/, and the
# vendoring step below runs it directly. At runtime /var/www/.cache is a tmpfs
# (docker-compose.yml), so the live update scripts use it too.
ENV COMPOSER_CACHE_DIR=/var/www/.cache/composer

WORKDIR /var/www/html

# OMEKA_VERSION=latest resolves to whatever is current at build time, which is by
# definition untested against this image; the entrypoint warns when it sees it.
# Documented under "Settings" in README.md.
RUN if [ "$OMEKA_VERSION" = "latest" ]; then \
        omeka-s-cli core:download "$OMEKA_ROOT"; \
    else \
        omeka-s-cli core:download "$OMEKA_ROOT" "$OMEKA_VERSION"; \
    fi

# Keep deployment configuration immutable/read-only while the database secret
# is regenerated into /run/omeka on every start. The Compose bind lets a
# deployment provide a reviewed local.config.php without making the code tree
# writable.
COPY --chown=www-data:www-data _docker/local.config.php ${OMEKA_ROOT}/config/local.config.php
RUN rm -f "${OMEKA_ROOT}/config/database.ini" \
    && ln -s /run/omeka/database.ini "${OMEKA_ROOT}/config/database.ini"

COPY --chmod=0755 scripts/manifest-lines.sh /usr/local/bin/manifest-lines
COPY --chown=www-data:www-data _docker/default-modules.txt _docker/iiif-modules.txt /tmp/
COPY --chown=www-data:www-data _docker/extra-modules.txt /tmp/operator-modules.txt

# Deployment overlays can bake additional modules into the image by pointing
# this build arg at another modules file (same omeka-s-cli syntax), e.g.
# compose.amira.yml sets it to deploy/amira/modules.txt. The default is an
# empty placeholder so plain builds add nothing.
COPY --chown=www-data:www-data ${EXTRA_MODULES_FILE} /tmp/deployment-modules.txt

RUN echo "Asset refresh token: ${OMEKA_ASSET_REFRESH}" \
    && { \
        manifest-lines /tmp/default-modules.txt /tmp/operator-modules.txt /tmp/deployment-modules.txt \
        && manifest-lines --csv "$EXTRA_MODULES" \
        && if [ "$ENABLE_IIIF" = "true" ]; then manifest-lines /tmp/iiif-modules.txt; fi; \
    } > /tmp/all-modules.txt \
    # One failed download fails the build: an image must not silently lack a
    # module. (exit, because && in a loop body only reports the last one.)
    && while IFS= read -r mod; do \
        omeka-s-cli module:download --base-path "$OMEKA_ROOT" --force "$mod" </dev/null || exit 1; \
    done < /tmp/all-modules.txt \
    # Composer's cache served this layer's runs; it is not image content.
    && rm -rf /var/www/.cache/composer

# Local source directories are the deterministic escape hatch for private or
# migrated extensions. Each directory replaces a same-named downloaded module
# or theme rather than merging stale files into it.
COPY --chown=www-data:www-data _docker/local-modules/ /tmp/local-modules/
RUN shopt -s nullglob \
    && for module_dir in /tmp/local-modules/*/; do \
        module_name=$(basename "$module_dir"); \
        rm -rf "${OMEKA_ROOT}/modules/${module_name}"; \
        cp -a "$module_dir" "${OMEKA_ROOT}/modules/${module_name}"; \
    done

COPY --chown=www-data:www-data _docker/default-themes.txt /tmp/default-themes.txt
COPY --chown=www-data:www-data _docker/extra-themes.txt /tmp/operator-themes.txt

# Deployment overlays add their themes through this build arg, e.g.
# compose.amira.yml points it at deploy/amira/themes.txt. The default is an
# empty placeholder so plain builds add nothing.
COPY --chown=www-data:www-data ${EXTRA_THEMES_FILE} /tmp/deployment-themes.txt

# A manifest line is "<omeka-s-cli URI> [target-directory]". The optional second
# field exists because omeka-s-cli derives the theme directory from theme.ini's
# "name" field, while Omeka's site rows select a theme by directory name — so a
# theme whose display name does not sanitise back to the expected directory
# (e.g. "Africa Multiple — DRE" -> Africa_Multiple_____DRE, needed as DRE-theme)
# would silently detach every site using it. Renaming the freshly created
# directory keeps such themes declarative instead of vendored into this repo.
RUN <<'THEMES'
set -euo pipefail

download_theme() {
    local uri="$1" target="${2:-}" before after created
    before="$(ls -1 "${OMEKA_ROOT}/themes" | sort)"
    omeka-s-cli theme:download --base-path "$OMEKA_ROOT" --force "$uri"
    [ -n "$target" ] || return 0
    after="$(ls -1 "${OMEKA_ROOT}/themes" | sort)"
    created="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
    if [ -d "${OMEKA_ROOT}/themes/${target}" ] && [ -z "$created" ]; then
        return 0
    fi
    if [ "$(printf '%s\n' "$created" | grep -c .)" != 1 ]; then
        echo "ERROR: '$uri' did not create exactly one theme directory (got: ${created:-none})." >&2
        return 1
    fi
    [ "$created" = "$target" ] || mv "${OMEKA_ROOT}/themes/${created}" "${OMEKA_ROOT}/themes/${target}"
}

{
    manifest-lines /tmp/default-themes.txt /tmp/operator-themes.txt /tmp/deployment-themes.txt
    manifest-lines --csv "${EXTRA_THEMES:-}"
} > /tmp/all-themes.txt
while read -r uri target; do
    download_theme "$uri" "$target" </dev/null
done < /tmp/all-themes.txt
THEMES

COPY --chown=www-data:www-data _docker/local-themes/ /tmp/local-themes/
COPY _docker/vendor-security-floors.txt /tmp/vendor-security-floors.txt
RUN shopt -s nullglob \
    && for theme_dir in /tmp/local-themes/*/; do \
        theme_name=$(basename "$theme_dir"); \
        rm -rf "${OMEKA_ROOT}/themes/${theme_name}"; \
        cp -a "$theme_dir" "${OMEKA_ROOT}/themes/${theme_name}"; \
    done \
    # Vendor every module that declares dependencies but does not ship them.
    # Presence of composer.lock must NOT gate this: modules that gitignore their
    # lock file (DRESearch, DRESeo) still require vendor/autoload.php at runtime,
    # and skipping them leaves the module fatally broken at boot. composer
    # install resolves from composer.json when no lock is present.
    && for composer_json in "${OMEKA_ROOT}"/modules/*/composer.json; do \
        [ -f "$composer_json" ] || continue; \
        module_dir=$(dirname "$composer_json"); \
        [ -d "$module_dir/vendor" ] || composer install \
            --working-dir "$module_dir" --no-dev --no-interaction \
            --prefer-dist --optimize-autoloader; \
    done \
    # Raise vendored packages a module release ships at a known-vulnerable
    # version (see the manifest for syntax and when to drop entries).
    && while read -r module_name floor; do \
        case "$module_name" in ''|'#'*) continue ;; esac; \
        module_dir="${OMEKA_ROOT}/modules/${module_name}"; \
        package="${floor%%:*}"; \
        [ -f "$module_dir/composer.lock" ] && grep -q "\"name\": \"${package}\"" "$module_dir/composer.lock" || continue; \
        composer update "$package" --with "$floor" \
            --working-dir "$module_dir" --no-dev --no-interaction \
            --prefer-dist --optimize-autoloader || exit 1; \
    done < /tmp/vendor-security-floors.txt \
    && rm -rf /var/www/.cache/composer

# Settings that come from .env (mail, sessions, page cache) are a PHP file of
# their own, loaded just before local.config.php so that file still wins. Omeka's
# list of config files is in core code; the build fails if that line ever
# changes shape rather than ship an image that ignores the settings.
COPY --chown=www-data:www-data _docker/stack.config.php _docker/AnonymousVisitors.php ${OMEKA_ROOT}/config/
RUN config="${OMEKA_ROOT}/application/config/application.config.php" \
    && sed -i "s#^\( *\)OMEKA_PATH . '/config/local.config.php',#\1OMEKA_PATH . '/config/stack.config.php',\n&#" "$config" \
    && test "$(grep -A1 -F "/config/stack.config.php'," "$config" | grep -cF "/config/local.config.php',")" = 1 \
    && php -l "$config"

# Debian's current updates, and nothing left of the compiler.
FROM php-build AS php-os

# Docker reuses this layer until its inputs change, and the base image's digest
# changes only now and then: without a new value here a rebuild months later
# still ships the packages of the first build. scripts/rebuild-code.sh passes
# today's date.
ARG OS_PACKAGE_REFRESH=stable

# PHP is built, so gcc, binutils, the kernel and libc headers and PHP's own
# sources have no use at runtime. They are a quarter of the image and nearly
# half of what a vulnerability scanner lists for it. Names rather than
# $PHPIZE_DEPS: that list holds virtual packages, which apt does not remove.
# gcc-*-base stays, libgcc needs it. The build fails if the removal took a
# library or a tool the site uses with it.
RUN <<'OS'
set -euo pipefail
echo "OS packages as of: ${OS_PACKAGE_REFRESH}"
apt-get update
apt-get upgrade -y

mapfile -t toolchain < <(dpkg-query -W -f '${Package}\n' | grep -E \
    -e '^(autoconf|m4|make|patch|re2c|dpkg-dev|pkgconf|pkgconf-bin|pkg-config|libc6-dev|libc-dev-bin|linux-libc-dev|libcrypt-dev|libbinutils)$' \
    -e '^(binutils|cpp|g\+\+)(-.+)?$' \
    -e '^gcc(-[0-9]+)?(-[a-z0-9-]+-linux-gnu)?$' \
    -e '^lib(gcc|stdc\+\+)-[0-9]+-dev$')
apt-get purge -y --auto-remove "${toolchain[@]}"
rm -rf /usr/src/php.tar.xz* /usr/local/include/php /usr/local/lib/php/build
apt-get clean
rm -rf /var/lib/apt/lists/*

for tool in cc gcc g++ ld make; do
    if command -v "$tool"; then echo "ERROR: $tool is still installed." >&2; exit 1; fi
done
for tool in php php-fpm composer omeka-s-cli curl git wget unzip gs convert vips pdftoppm cgi-fcgi; do
    command -v "$tool" >/dev/null || { echo "ERROR: $tool is gone." >&2; exit 1; }
done
if find /usr/local/bin/php /usr/local/sbin/php-fpm /usr/local/lib/php/extensions -type f \
    -exec ldd {} + | grep 'not found'; then
    echo "ERROR: PHP or an extension lost a library it needs." >&2
    exit 1
fi
php-fpm -t
OS

# One layer without what the stages above added and removed again: deleting a
# file in a later layer hides it but still ships it. A copy carries no image
# settings, so the ones of the php image that matter are repeated here; the
# smoke test compares them with the base image.
FROM scratch AS runtime
COPY --from=php-os / /

ARG OMEKA_ROOT=/var/www/html
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    PHP_INI_DIR=/usr/local/etc/php \
    DEBIAN_FRONTEND=noninteractive \
    COMPOSER_CACHE_DIR=/var/www/.cache/composer
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
WORKDIR /var/www/html
STOPSIGNAL SIGQUIT
EXPOSE 9000

# PHP's own session files go to a dedicated volume (mounted in
# docker-compose.yml) instead of the default tmpfs /tmp. Omeka keeps its logins
# and CSRF tokens in the database, so this only holds what runs outside its
# bootstrap. The directory is created here
# owned by www-data so the fresh named volume inherits that ownership on first
# mount — the running container drops CAP_CHOWN and cannot fix it afterwards.
# /var/tmp/omeka (uploads in progress, see TMPDIR in docker-entrypoint.sh)
# works the same way.
# /var/lib/omeka is the same pattern for deployment data that must live OUTSIDE
# the document root. A module whose generated state is served through Omeka
# rather than by nginx mounts a private volume under it — see
# DRE_VISUALIZATIONS_DATA_DIR in compose.amira.yml.
#
# The LEAF directory of every such mount must exist here, www-data-owned.
# Docker seeds a fresh named volume's ownership from the image path it is
# mounted at; where that path does not exist it creates the mountpoint
# root-owned 0755 instead, and the container cannot repair it afterwards
# because it runs as www-data with CAP_CHOWN dropped. Creating only the parent
# is not enough — that was the actual failure when this volume was introduced.
RUN mkdir -p /var/lib/php-sessions /var/lib/omeka/dre-visualizations /var/tmp/omeka /run/omeka /run/php-fpm \
    && chown -R www-data:www-data /var/lib/php-sessions /var/lib/omeka /var/tmp/omeka \
    && chown www-data:www-data /run/omeka /run/php-fpm \
    && chmod 700 /var/lib/php-sessions /var/lib/omeka /var/lib/omeka/dre-visualizations /var/tmp/omeka \
    && chmod 700 /run/omeka /run/php-fpm
COPY <<EOF /usr/local/etc/php/conf.d/92-sessions.ini
session.save_path = "/var/lib/php-sessions"
EOF

# Runtime PHP tuning. Kept after the download layers on purpose: changing a
# value here rebuilds only the cheap layers below.
#
# uploads.ini is baked in as the default and docker-compose.yml bind-mounts the
# same repository file over it, so the image default and the operator override
# are one file and cannot disagree; an image run without the mount still gets
# the documented limits.
COPY uploads.ini /usr/local/etc/php/conf.d/uploads.ini

# Sized from live FPM measurements of a 20-module site (opcache ~68 MB used for
# ~1,800 scripts, interned strings ~8 of 16 MB, JIT buffer under 1 MB, APCu a
# few dozen entries in 256 MB). The headroom left is still ~3x; the memory not
# reserved stays available to FPM workers inside the container limit.
# opcache.enable_cli=0: without opcache.file_cache every CLI process
# (omeka-s-cli, Omeka background jobs) compiles into a fresh private segment
# that dies with it, so CLI opcache only adds start-up cost. The trade-off is
# that long CPU-bound CLI jobs no longer get the JIT; Omeka jobs are dominated
# by database and image work, where it does not matter.
COPY <<EOF /usr/local/etc/php/conf.d/90-opcache.ini
opcache.memory_consumption=192
opcache.interned_strings_buffer=16
opcache.max_accelerated_files=10000
; Extensions can change on persistent volumes through EasyAdmin or the CLI.
opcache.revalidate_freq=2
opcache.enable_cli=0
opcache.enable_file_override=1
opcache.validate_timestamps=1
opcache.jit=1255
opcache.jit_buffer_size=32M
EOF

COPY <<EOF /usr/local/etc/php/conf.d/91-realpath-cache.ini
realpath_cache_size=4096K
realpath_cache_ttl=600
EOF

COPY <<EOF /usr/local/etc/php/conf.d/docker-php-ext-apcu.ini
extension=apcu.so
apc.enabled=1
apc.shm_size=64M
apc.ttl=7200
EOF

# php.ini-production still announces the exact PHP version in an X-Powered-By
# header on every response; there is no reason to hand that to scanners.
COPY <<EOF /usr/local/etc/php/conf.d/93-hardening.ini
expose_php = Off
EOF

# ImageMagick resource limits. Debian's policy lets ONE conversion hold 1 GiB of
# heap plus a 2 GiB memory map, outside PHP's memory_limit (the Imagick
# thumbnailer runs inside the FPM worker). Five workers thumbnailing at once
# could then exceed the php container's ~1.5 GB limit and get it OOM-killed.
#
# memory=256MiB caps the heap pixel cache per conversion. A larger image spills
# its pixel cache to a file in the scratch volume (TMPDIR, /var/tmp/omeka) or,
# where that is not mounted, in /tmp: a 256M tmpfs that is itself RAM.
# disk=256MiB fits either, so an oversized image fails cleanly with "cache
# resources exhausted" instead of filling /tmp; map (memory-mapping that file) is subordinate to
# disk and is set to 512MiB only so it is never the tighter limit.
#
# Trade-off: the largest image that still gets thumbnails drops from roughly
# 1 GiB of pixel cache to 256 MiB — about 40 megapixels RGB / 32 megapixels
# RGBA at Q16 (e.g. a 7000x5000 scan; an A3 page scanned at 600 dpi does not
# fit). Omeka degrades gracefully: readImage() failing raises
# CannotCreateThumbnailException, the media is stored without thumbnails and
# can be re-thumbnailed later. Deployments that ingest larger scans can raise
# the disk limit here, as the scratch volume is on disk.
#
# Coder and delegate rules stay exactly as Debian ships them (PDF thumbnails go
# through Ghostscript). The edit is a targeted sed, and the build fails unless
# the effective limits Imagick itself reports are the intended ones, so a
# reformatted upstream policy cannot silently drop the cap.
RUN <<'IMAGEMAGICK'
set -euo pipefail
policy=/etc/ImageMagick-7/policy.xml
test -f "$policy"
sed -E -i \
    -e 's#(<policy domain="resource" name="memory" value=")[^"]*(")#\1256MiB\2#' \
    -e 's#(<policy domain="resource" name="map" value=")[^"]*(")#\1512MiB\2#' \
    -e 's#(<policy domain="resource" name="disk" value=")[^"]*(")#\1256MiB\2#' \
    "$policy"
php -r '
    $expected = [
        "memory" => [Imagick::RESOURCETYPE_MEMORY, 256 * 1024 ** 2],
        "map" => [Imagick::RESOURCETYPE_MAP, 512 * 1024 ** 2],
        "disk" => [Imagick::RESOURCETYPE_DISK, 256 * 1024 ** 2],
    ];
    foreach ($expected as $name => [$type, $bytes]) {
        $actual = Imagick::getResourceLimit($type);
        if ((int) $actual !== $bytes) {
            fwrite(STDERR, "ImageMagick $name limit is $actual, expected $bytes; policy edit did not apply.\n");
            exit(1);
        }
    }
'
IMAGEMAGICK

COPY --from=omeka-code --chown=www-data:www-data ${OMEKA_ROOT}/ ${OMEKA_ROOT}/

USER www-data

COPY --chown=www-data:www-data _docker/vocabularies/ /usr/local/share/omeka-vocabs/

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/

ENTRYPOINT ["docker-entrypoint.sh"]

CMD ["php-fpm"]

# nginx serves the exact static assets baked into the PHP image. Keeping both
# targets in one Dockerfile, built from the one omeka-code stage, guarantees
# core/module/theme assets change together while media remains a separately
# mounted read-only volume.
#
# nginx only needs the files it may serve itself. Its allow-list (nginx.conf)
# executes nothing but /index.php through FastCGI and 404s every other .php,
# application/ outside asset/, and modules/themes outside asset/ and
# theme.jpg. Shipping Omeka's PHP source and vendor/ into the web image would
# only add size and attack surface, so this stage assembles exactly:
#   index.php                 must exist so `index index.php` resolves "/"
#                             (nginx checks the file; PHP-FPM runs its own copy)
#   application/asset/
#   modules/*/asset/
#   themes/*/asset/, themes/*/theme.jpg
# plus empty files/, modules/ and themes/ mountpoints. In the base stack the
# module/theme volumes cover the image's copies; under compose.immutable.yml no
# volume is mounted there, so these trees ARE what nginx serves. Symlinks are
# dereferenced so a link into a path the web image does not carry still works.
# Root-owned and world-readable: nginx workers only ever read.
FROM omeka-code AS web-root
USER root
RUN <<'WEBROOT'
set -euo pipefail
src=/var/www/html
dst=/opt/web-root

copy_tree() {
    local rel="$1"
    mkdir -p "$dst/$(dirname "$rel")"
    cp -RL --preserve=mode,timestamps "$src/$rel" "$dst/$rel"
}

if [ ! -d "$src/application/asset" ] || [ -z "$(ls -A "$src/application/asset")" ]; then
    echo "ERROR: $src/application/asset is missing or empty; refusing to build a web image without core assets." >&2
    exit 1
fi
mkdir -p "$dst/files" "$dst/modules" "$dst/themes"
cp -L --preserve=mode,timestamps "$src/index.php" "$dst/index.php"
copy_tree application/asset

shopt -s nullglob
for path in "$src"/modules/*/asset "$src"/themes/*/asset "$src"/themes/*/theme.jpg; do
    [ -d "$path" ] || [ -f "$path" ] || continue
    copy_tree "${path#"$src"/}"
done

chown -R root:root "$dst"
chmod -R u=rwX,go=rX "$dst"
echo "web root: $(find "$dst" -type f | wc -l) files, $(du -sh "$dst" | cut -f1)"
WEBROOT

FROM nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce AS web

# Alpine security fixes published after the base image was built, repeated
# when this value changes (see the php-os stage).
ARG OS_PACKAGE_REFRESH=stable
RUN echo "OS packages as of: ${OS_PACKAGE_REFRESH}" \
    && apk upgrade --no-cache

COPY --from=web-root --chown=0:0 /opt/web-root/ /var/www/html/

# The site's configuration, which the nginx image renders at every start.
# docker-compose.yml mounts the checkout's copies over these, so an edit there
# needs no rebuild; without a checkout (another orchestrator, a plain
# `docker run`) the image still serves Omeka, with the same defaults.
# The directories come first: COPY would create them with the files' mode, and
# nginx's root, which has no DAC_OVERRIDE, could not enter them.
RUN mkdir -p /etc/nginx/templates/snippets
COPY --chmod=0644 nginx.conf /etc/nginx/templates/default.conf.template
COPY --chmod=0644 nginx-http-settings.conf /etc/nginx/templates/00-http-settings.conf.template
COPY --chmod=0644 nginx-security-headers.conf /etc/nginx/templates/snippets/security-headers.conf.template
# Compose sets all of these. CI checks that the two lists agree.
ENV SERVER_NAME=_ \
    FRAME_ANCESTORS="'self'" \
    NGINX_TRUSTED_PROXY_CIDR=172.16.0.0/12 \
    NGINX_HSTS_MAX_AGE=0 \
    NGINX_API_RATE_LIMIT=off \
    NGINX_API_RATE=10r/s \
    NGINX_LOGIN_RATE=5r/m \
    NGINX_LOGIN_BURST=3 \
    UPLOAD_MAX_SIZE=100M \
    PAGE_CACHE_SECONDS=0 \
    NGINX_ENVSUBST_FILTER="^(SERVER_NAME|FRAME_ANCESTORS|NGINX_TRUSTED_PROXY_CIDR|NGINX_HSTS_MAX_AGE|NGINX_API_RATE_LIMIT|NGINX_API_RATE|NGINX_LOGIN_RATE|NGINX_LOGIN_BURST|UPLOAD_MAX_SIZE|PAGE_CACHE_SECONDS)\$"
