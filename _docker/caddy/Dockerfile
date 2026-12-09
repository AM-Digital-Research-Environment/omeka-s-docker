# Caddy, the bundled HTTPS edge (compose.tls.yml, service "caddy").
#
# Upstream images are built on Alpine and are only refreshed now and then
# between Caddy releases, so Alpine security fixes (openssl, busybox, ...)
# published since can be missing from them. This adds those fixes on top of
# the pinned release. The caddy binary, its file capability, the image's
# /data and /config and its default command are upstream's unchanged; the
# Caddyfile stays bind-mounted by compose.tls.yml.
#
# Fixes inside the caddy binary itself (its Go toolchain and Go modules) still
# need a new Caddy release.
#
# Pinned by digest. Dependabot watches this directory; the rule that keeps
# Caddy on 2.x lives with it in .github/dependabot.yml.
# No USER: Caddy runs as root on purpose, with no capabilities (cap_drop:
# ALL, no-new-privileges, read-only root). Existing caddy_data volumes are
# root-owned, so a non-root user could not write their certificates;
# compose.tls.yml has the full reasoning. Trivy's "no non-root USER" check
# (DS-0002) is waived for this file only, in .trivyignore.yaml.
FROM caddy:2.11.9@sha256:05d7be1eb161002c57802c6e55758fb833decec4de0ad085a91306d42c7dba41

RUN apk upgrade --no-cache
