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
FROM caddy:2.11.9@sha256:05d7be1eb161002c57802c6e55758fb833decec4de0ad085a91306d42c7dba41

RUN apk upgrade --no-cache
