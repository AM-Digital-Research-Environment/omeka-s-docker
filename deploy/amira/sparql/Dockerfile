# Read-only SPARQL endpoint over the DRE-LinkedData dump (compose.amira.yml,
# profile "sparql"). Oxigraph's own image is distroless — no shell, so no way
# to run the load-and-swap loop in sparql-entrypoint.sh — so this copies its
# binary onto Debian slim, which has the same glibc lineage, and adds socat to
# expose the server on a Unix socket: the container runs without any network,
# and nginx reaches it through the socket on a shared volume.
#
# Both images are pinned by digest. Dependabot watches this directory.
FROM ghcr.io/oxigraph/oxigraph:0.5.14@sha256:85b1102114e7d6d234fe893adad291c6dfa2fb0967fe95c4761bf9d54b430f19 AS oxigraph

FROM debian:trixie-slim@sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2

# upgrade: take Debian security fixes published after the base image was built.
# A new value repeats the OS update below; scripts/rebuild-code.sh passes the date.
ARG OS_PACKAGE_REFRESH=stable
RUN echo "OS packages as of: ${OS_PACKAGE_REFRESH}" \
    && apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends socat \
    && rm -rf /var/lib/apt/lists/* \
    # A fixed uid/gid: the sparql_socket tmpfs volume in compose.amira.yml is
    # mounted owned by 10001:10001.
    && groupadd --system --gid 10001 sparql \
    && useradd --system --uid 10001 --gid sparql --home-dir /nonexistent --shell /usr/sbin/nologin sparql \
    # Owned by the service user so a fresh sparql_data volume is seeded with
    # that ownership. /run/sparql is a tmpfs volume that sets its own owner.
    && install -d -o sparql -g sparql -m 0755 /data /run/sparql

COPY --from=oxigraph /usr/local/bin/oxigraph /usr/local/bin/oxigraph
COPY --chmod=0755 sparql-entrypoint.sh /usr/local/bin/sparql-entrypoint

USER sparql
ENTRYPOINT ["/usr/local/bin/sparql-entrypoint"]
