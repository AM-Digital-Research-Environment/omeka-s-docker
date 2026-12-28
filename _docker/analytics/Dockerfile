# Matomo, the web analytics behind compose.analytics.yml.
#
# The official PHP-FPM image (PHP and the extensions Matomo needs, and the
# Matomo release itself in /usr/src/matomo) plus current Alpine security
# updates, rearranged so that Matomo's code is read-only image content, like
# Omeka's:
#
#   - PHP-FPM runs Matomo straight from /usr/src/matomo. The files belong to
#     uid 1001 there, so the www-data workers can read but never change them.
#     Upstream's entrypoint copies them into a /var/www/html volume on the
#     first start and never again, which would freeze the first version
#     installed; it is not used.
#   - bootstrap.php (a documented Matomo hook, read by every entry point)
#     sends everything Matomo writes to /var/lib/matomo, a volume: its
#     config.ini.php (database credentials, salt), tmp/ (caches, compiled
#     templates, merged assets) and the GeoIP databases.
#   - entrypoint.sh prepares that directory and copies the static files
#     (scripts, stylesheets, images, fonts; never PHP or configuration) into
#     the volume the web nginx serves /analytics/ from.
#
# An upgrade is a new FROM line and a rebuild; Matomo then asks once, in its
# own interface, to upgrade the database (or: docker compose exec matomo
# ./console core:update). Pinned by digest; Dependabot watches this directory.
FROM matomo:6.0.1-fpm-alpine@sha256:017328b1f93810aefdfefe0b65eac51a9fe5af4edf9cfdca84df31017b7d8137 AS matomo

# A new value repeats the OS update below; scripts/rebuild-code.sh passes the date.
ARG OS_PACKAGE_REFRESH=stable
RUN echo "OS packages as of: ${OS_PACKAGE_REFRESH}" \
    && apk upgrade --no-cache \
    # The mount points of the two volumes, owned by www-data so that Docker
    # gives a new, empty named volume the same owner.
    && install -d -o www-data -g www-data -m 0750 /var/lib/matomo \
    && install -d -o www-data -g www-data -m 0755 /srv/matomo-static

COPY --chmod=0644 matomo/bootstrap.php /usr/src/matomo/bootstrap.php
COPY --chmod=0644 matomo/php-fpm.conf /usr/local/etc/php-fpm.d/zz-omeka-matomo.conf
COPY --chmod=0644 matomo/php.ini /usr/local/etc/php/conf.d/zz-omeka-matomo.ini
COPY --chmod=0755 matomo/entrypoint.sh /usr/local/bin/matomo-entrypoint

# Console commands (./console core:archive, config:set, ...) run from here.
WORKDIR /usr/src/matomo
ENTRYPOINT ["/usr/local/bin/matomo-entrypoint"]
CMD ["php-fpm"]
USER www-data
