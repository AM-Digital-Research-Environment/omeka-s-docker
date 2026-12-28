# MySQL database (docker-compose.yml, service "db").
#
# The pinned upstream image, minus two components this deployment never runs.
# Between MySQL releases they are the source of nearly every finding the
# weekly image scan reports for db (.github/workflows/security.yml):
#
#   - gosu, a Go binary built with an old toolchain. The entrypoint calls it
#     only when the container starts as root, to drop to the mysql user. The
#     db service runs as `user: "999:999"` from its first process on, so
#     gosu never runs. Without it, starting the container as root fails with
#     "gosu: command not found" instead of starting mysqld.
#   - MySQL Shell (the mysql-shell package: mysqlsh plus a bundled Python with
#     its own copies of cryptography, urllib3, certifi, ...). Backups use
#     mysqldump and health checks use mysqladmin. Both come from other
#     packages and are kept. No package depends on mysql-shell.
#
# Oracle Linux packages are also brought up to date: upstream refreshes the
# image only now and then between MySQL releases, so OS security fixes (glibc,
# libxml2, ...) published since can be missing from it. The MySQL repositories
# are left out of that upgrade, so the server stays at the pinned release.
#
# The server binary, upstream's entrypoint and every other file are unchanged.
# require-password.sh runs before that entrypoint.
#
# The result is copied into an empty image as one layer. Removing MySQL Shell in
# a layer on top would only hide it: everyone who pulls the published image
# would still download it.
#
# Pinned by digest. Dependabot watches this directory; the LTS-only rule for
# the mysql tag lives with it in .github/dependabot.yml.
FROM mysql:9.7.4.1@sha256:2649e23cc0ddb47550b1d4159662390e43a2326a190ae40365479ef94bded9c0 AS build

# A new value repeats the update below; scripts/rebuild-code.sh passes the date.
ARG OS_PACKAGE_REFRESH=stable

# rpm -e removes the package from the rpm database too, so scanners do not
# report it as installed. --nodeps is not needed: nothing requires it.
RUN echo "OS packages as of: ${OS_PACKAGE_REFRESH}" \
    && rpm -e mysql-shell \
    && rm -f /usr/local/bin/gosu \
    && microdnf -y upgrade --nodocs --setopt=install_weak_deps=0 --disablerepo='mysql*' \
    && microdnf clean all

COPY --chmod=0755 require-password.sh /usr/local/bin/require-password

FROM scratch
COPY --from=build / /
# A copy carries files, not image settings: these are upstream's.
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
VOLUME /var/lib/mysql
EXPOSE 3306
ENTRYPOINT ["require-password"]
CMD ["mysqld"]

# The image itself runs as mysql (uid/gid 999), the same as the db service's
# `user: "999:999"`. Started without that override (plain `docker run`), it
# still never runs as root, and the entrypoint's gosu path is never needed.
USER mysql
