# Caddy, the bundled HTTPS edge (compose.tls.yml, service "caddy").
#
# Upstream images are built on Alpine and are only refreshed now and then
# between Caddy releases, so Alpine security fixes (openssl, busybox, ...)
# published since can be missing from them. This adds those fixes on top of
# the pinned release. The image's /data and /config, its default command and
# the binary's file capability are upstream's unchanged; the Caddyfile stays
# bind-mounted by compose.tls.yml.
#
# The caddy binary is rebuilt from the same release, so that Go toolchain and
# Go module fixes published since the release (flagged by the weekly image
# scan, .github/workflows/security.yml) are in it without waiting for the
# next one. The builder image is upstream's own for that release and ships a
# current Go; CADDY_GO_MODULES lists module bumps on top of the release's
# go.mod. When a new Caddy release already includes them, empty the list.
#
# Pinned by digest. Dependabot watches this directory; the rule that keeps
# Caddy on 2.x lives with it in .github/dependabot.yml.
# No USER: Caddy runs as root on purpose, with no capabilities (cap_drop:
# ALL, no-new-privileges, read-only root). Existing caddy_data volumes are
# root-owned, so a non-root user could not write their certificates;
# compose.tls.yml has the full reasoning. Trivy's "no non-root USER" check
# (DS-0002) is waived for this file only, in .trivyignore.yaml.
FROM caddy:2.11.9-builder-alpine@sha256:9b3b78b3c3217d80a9c3b1ed0bef225f88a08b13b6ab49d2acb9c25236ce2d8b AS builder

# Space-separated module@version pairs, pinned with xcaddy --replace.
ARG CADDY_GO_MODULES="golang.org/x/net@v0.64.0 github.com/klauspost/compress@v1.20.2 go.opentelemetry.io/otel/sdk@v1.47.0 go.opentelemetry.io/otel/sdk/log@v1.47.0 go.opentelemetry.io/otel/trace@v1.47.0"

# xcaddy builds the release named by CADDY_VERSION (set by the builder image),
# with no plugins.
RUN set -eu; \
    replace=""; \
    for m in $CADDY_GO_MODULES; do replace="$replace --replace ${m%@*}=${m}"; done; \
    xcaddy build "$CADDY_VERSION" --output /usr/bin/caddy $replace; \
    /usr/bin/caddy version

FROM caddy:2.11.9@sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7

COPY --from=builder /usr/bin/caddy /usr/bin/caddy

# The upstream image grants the binary cap_net_bind_service as permitted only
# (=p, not =ep: an effective bit makes exec fail under cap_drop ALL); COPY
# drops it, so set it again the same way.
#
# A new value repeats the OS update below; scripts/rebuild-code.sh passes the date.
ARG OS_PACKAGE_REFRESH=stable
RUN echo "OS packages as of: ${OS_PACKAGE_REFRESH}" \
    && apk upgrade --no-cache \
    && apk add --no-cache --virtual .setcap libcap \
    && setcap cap_net_bind_service=p /usr/bin/caddy \
    && apk del --no-cache .setcap
