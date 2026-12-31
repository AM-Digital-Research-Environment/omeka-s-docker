#!/usr/bin/env bash
# Render the web service's nginx templates exactly as Compose mounts them, run
# `nginx -t` on the result in a throwaway container from the nginx image the
# web target is built on, then send it real requests:
#
#   every variant  the access log carries no Omeka API key (key first, in the
#                  middle, alone, both, URL-encoded values, PHP's alternative
#                  spellings, repeated keys, in the referer, none at all);
#   every variant  static caching (long-lived only with Omeka's ?v=, a year
#                  for /application/asset/, a week for modules and themes;
#                  under /files/ only Omeka's media directories are
#                  long-lived), the sandbox CSP on HTML/SVG/XML uploads but
#                  not on images or PDF, the deny rules still answering under
#                  /files/, X-XSS-Protection: 0, and HSTS only when
#                  NGINX_HSTS_MAX_AGE > 0 on a request a trusted proxy marked
#                  HTTPS (in a second container with that set);
#   every variant  the /api rate limit: off by default (a burst to /api never
#                  answers 429); with NGINX_API_RATE_LIMIT=on and a tiny rate
#                  (a third container) /api and /api-local answer 429 past the
#                  burst while ordinary pages and /api-context do not, clients
#                  a trusted proxy names by X-Forwarded-For get their own
#                  budget, limited requests still reach index.php and keep the
#                  deny rules, and the access log stays redacted;
#   every variant  the /login rate limit: always on, past a burst of 3 it
#                  answers 429 for /login, /login/ and /login/x.css alike,
#                  but not for /admin/login or other paths;
#   every variant  the same limit on /forgot-password; a 95 MB upload gets
#                  through nginx's spool and one past UPLOAD_MAX_SIZE is 413;
#   amira          with no curator service, /curator/mcp answers 502 and nginx
#                  still starts; with a stand-in upstream it proxies to /mcp
#                  with Authorization passed through, X-Forwarded-For
#                  overwritten and caching headers replaced by no-store; the
#                  reserved OAuth well-known path stays denied.
#   analytics      the Matomo tracker goes into public HTML once, never into
#                  /admin, login pages, /analytics/ or non-HTML; /analytics/
#                  serves only allowlisted static types from Matomo's volume
#                  and answers 404 for anything else there (configuration,
#                  PHP sources, PATH_INFO); with no matomo service its PHP
#                  entry points answer 502 and nginx still starts; with a
#                  stand-in PHP-FPM only index.php, matomo.php and piwik.php
#                  run, always the image's own copy, with the visitor's
#                  address as REMOTE_ADDR and proxy headers blanked. The same
#                  stand-in answers for Omeka to test the page cache: off by
#                  default; with PAGE_CACHE_SECONDS only a page php allowed is
#                  reused, for as long as php said, and never for a request
#                  with a cookie, a key, a range or another format in mind; and
#                  the FRAME_ANCESTORS rule, which gives way only to a page
#                  php lets any website embed.
#   amira-chat     with the model machine unreachable, /chat/ answers 502 and
#                  nginx still starts; with a stand-in it proxies over verified
#                  TLS with the path unchanged, the token and the visitor's
#                  address overwritten, Omeka's cookie and the open page's
#                  address withheld; allow/deny lines in proxy.conf hold; a
#                  visitor's 21st open connection gets 429 while the site still
#                  answers; a machine presenting another certificate for the
#                  same name gets nothing.
#
# No stack is started: a few nginx containers, plus the stand-ins, on a
# throwaway network, all removed on exit. The Omeka, MCP and SPARQL upstreams
# are absent on purpose, which is also what proves nginx boots without them.
#
# Usage: .github/scripts/check-nginx.sh base|amira|amira-chat|analytics
# Needs what Compose needs to render the files: MYSQL_PASSWORD, plus
# SERVER_NAME for amira and amira-chat (the CI validate job sets both).

set -Eeuo pipefail

variant="${1:?usage: check-nginx.sh base|amira|amira-chat|analytics}"
case "$variant" in
    base) compose_files=(-f docker-compose.yml) ;;
    amira) compose_files=(-f docker-compose.yml -f compose.amira.yml) ;;
    amira-chat) compose_files=(-f docker-compose.yml -f compose.amira.yml -f compose.amira-chat.yml) ;;
    analytics)
        compose_files=(-f docker-compose.yml -f compose.analytics.yml)
        # What compose.analytics.yml requires to render; it never reaches nginx.
        export MATOMO_DB_PASSWORD="${MATOMO_DB_PASSWORD:-checknginx}"
        export MATOMO_SITE_ID="${MATOMO_SITE_ID:-7}"
        ;;
    *) echo "usage: check-nginx.sh base|amira|amira-chat|analytics" >&2; exit 2 ;;
esac

cd "$(dirname "$0")/../.."

image="$(sed -nE 's/^FROM (nginx:[^[:space:]]+) AS web$/\1/p' Dockerfile)"
[[ -n "$image" ]] || { echo "ERROR: no 'FROM nginx:... AS web' stage in Dockerfile" >&2; exit 1; }

suffix="${GITHUB_RUN_ID:-$$}-${variant}"
network="nginx-check-${suffix}"
web="nginx-check-web-${suffix}"
web_hsts="nginx-check-web-hsts-${suffix}"
web_api="nginx-check-web-api-${suffix}"
web_cache="nginx-check-web-cache-${suffix}"
stub="nginx-check-stub-${suffix}"
workdir="$(mktemp -d)"
failures=0

cleanup() {
    docker rm -fv "$web" "$web_hsts" "$web_api" "$web_cache" "$stub" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf -- "$workdir"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

if [[ "$variant" == "amira-chat" ]]; then
    # Two certificates for one name: the machine's, which nginx is given, and
    # an impostor's.
    export AMIRA_CHAT_HOST=chat-host.test AMIRA_CHAT_SECRETS_DIR="$workdir/chat-secrets"
    mkdir -p "$workdir/chat-secrets" "$workdir/chat-stub" "$workdir/chat-impostor"
    for who in stub impostor; do
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$AMIRA_CHAT_HOST" \
            -addext "subjectAltName=DNS:$AMIRA_CHAT_HOST" \
            -keyout "$workdir/chat-$who/key.pem" -out "$workdir/chat-$who/cert.pem" 2>/dev/null
        printf '%s\n' \
            'server {' \
            '    listen 8790 ssl;' \
            '    ssl_certificate /srv/chat/cert.pem;' \
            '    ssl_certificate_key /srv/chat/key.pem;' \
            '    location = /chat/slow { limit_rate 20; alias /srv/chat/cert.pem; }' \
            '    location / {' \
            '        default_type text/plain;' \
            '        add_header X-Accel-Buffering no always;' \
            '        return 200 "uri=$request_uri token=$http_x_amira_chat_proxy ip=$http_x_real_ip cookie=[$http_cookie] referer=[$http_referer]\n";' \
            '    }' \
            '}' > "$workdir/chat-$who/stub.conf"
    done
    cp "$workdir/chat-stub/cert.pem" "$workdir/chat-secrets/ca.pem"
    printf '%s\n' 'proxy_set_header X-Amira-Chat-Proxy "check-chat-token";' 'deny 127.0.0.2;' \
        > "$workdir/chat-secrets/proxy.conf"
    # nginx's root has no DAC_OVERRIDE here, as in production: it reads these
    # only when their mode lets it.
    chmod 644 "$workdir"/chat-*/*
fi

# docker run arguments reproducing the web service as Compose renders it: its
# bind mounts (the templates), environment (the envsubst values and filter),
# tmpfs mounts and capabilities. Named volumes (media, modules, the SPARQL
# socket) are left out, except nginx's spool; nginx -t does not open them.
# Rendered to a file first: a failure inside the process substitution below
# would not stop the script, which would then test nginx's default config.
docker compose -p nginx-check "${compose_files[@]}" config --format json > "$workdir/compose.json"
mapfile -d '' run_args < <(
    python3 -c '
import json, re, sys

web = json.load(sys.stdin)["services"]["web"]
args = ["--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges"]
for cap in web.get("cap_add", []):
    args += ["--cap-add", cap]
for mount in web.get("tmpfs", []):
    args += ["--tmpfs", mount]
for mount in web.get("volumes", []):
    if mount.get("type") == "bind":
        args += ["-v", mount["source"] + ":" + mount["target"] + (":ro" if mount.get("read_only") else "")]
    elif mount.get("target") == "/var/cache/nginx":
        # nginx cannot start without its spool directory: an anonymous volume.
        args += ["--mount", "type=volume,dst=/var/cache/nginx,volume-nocopy=true"]
env = web.get("environment", {})
env = dict(env.items() if isinstance(env, dict) else (str(e).partition("=")[::2] for e in env))
# nginx-http-settings.conf needs these rendered, or nginx reads the literal
# ${NAME} as an unknown variable (or an invalid rate) and refuses to start.
# Supply each one (at its Compose default) if this Compose file does not pass
# it yet, loudly, so the check still exercises the templates.
defaults = {"NGINX_HSTS_MAX_AGE": "0", "NGINX_API_RATE_LIMIT": "off", "NGINX_API_RATE": "10r/s",
            "PAGE_CACHE_SECONDS": "0"}
filt = env.get("NGINX_ENVSUBST_FILTER", "")
for name, default in defaults.items():
    if name not in env:
        sys.stderr.write(f"WARNING: the web service does not set {name}; using {default}\n")
        env[name] = default
    # Whole names: NGINX_API_RATE is a prefix of NGINX_API_RATE_LIMIT.
    if filt and not re.search(r"(?:^|[(|^])" + name + r"(?:[)|$]|$)", filt):
        sys.stderr.write(f"WARNING: NGINX_ENVSUBST_FILTER does not list {name}; adding it\n")
        # compose config keeps the escaped "$$" of the YAML; grep -E reads it as $.
        body = filt.rstrip("$")
        if filt.startswith("^(") and body.endswith(")"):
            filt = body[:-1] + "|" + name + ")$"
        else:
            filt = "(" + filt + ")|^" + name + "$"
if filt:
    env["NGINX_ENVSUBST_FILTER"] = filt
for key, value in env.items():
    args += ["-e", f"{key}={value}"]
sys.stdout.write("".join(arg + "\0" for arg in args))
' < "$workdir/compose.json"
)
[[ "${#run_args[@]}" -gt 0 ]] || { echo "ERROR: could not read the web service from Compose" >&2; exit 1; }

# A stand-in document root (in production the image's code layer plus the
# media, module and theme volumes), with one file per caching / content-type
# case the requests below probe. 0755/0644 so the nginx workers can read it.
docroot="$workdir/docroot"
storage_id=0123456789abcdef0123456789abcdef01234567
for path in \
    application/asset/css/style.css \
    modules/Probe/asset/js/probe.js \
    modules/Probe/asset/js/probe.mjs \
    themes/probe/asset/css/style.css \
    "files/original/$storage_id.jpg" \
    "files/original/$storage_id.svg" \
    "files/original/$storage_id.html" \
    "files/original/$storage_id.xml" \
    "files/original/$storage_id.pdf" \
    "files/large/$storage_id.jpg" \
    "files/asset/$storage_id.png" \
    files/probe-module/dump.nt.gz \
    files/probe-module/probe.jpg \
    files/probe.php \
    files/probe.sql \
    files/backup/theme.zip \
    files/iiif/3/1.manifest.json \
    files/.htaccess; do
    mkdir -p "$docroot/$(dirname "$path")"
    echo probe > "$docroot/$path"
done
# Static HTML stand-ins for Omeka pages (php is absent): the analytics
# variant's tracker insertion applies to any text/html the Omeka server sends.
for path in probe-page.html admin/probe-page.html logout/probe-page.html; do
    mkdir -p "$docroot/$(dirname "$path")"
    printf '<!DOCTYPE html><html><head><title>probe</title></head><body>probe</body></html>\n' > "$docroot/$path"
done
chmod -R a+rX "$docroot"
run_args+=(-v "$docroot:/var/www/html:ro")
if [[ "$variant" == "analytics" ]]; then
    # Stand-in for the matomo_static volume (a named volume, so not among the
    # bind mounts above): one file of each kind nginx must serve or refuse.
    # Matomo's container never copies PHP or configuration there; these prove
    # nginx would not serve them even if it did.
    matomo_static="$workdir/matomo-static"
    for path in matomo.js plugins/Morpheus/images/logo.svg config/config.ini.php \
        core/Probe.php plugins/Probe/templates/probe.twig tmp/cache/probe.html probe.php; do
        mkdir -p "$matomo_static/$(dirname "$path")"
        echo probe > "$matomo_static/$path"
    done
    chmod -R a+rX "$matomo_static"
    run_args+=(-v "$matomo_static:/srv/matomo/analytics:ro")
fi

docker network create "$network" >/dev/null

echo "==> nginx -t ($variant, $image)"
docker run --rm --network "$network" "${run_args[@]}" "$image" nginx -t

echo "==> Starting nginx with every upstream absent"
docker run -d --name "$web" --network "$network" "${run_args[@]}" "$image" >/dev/null
for _ in $(seq 1 30); do
    if [[ "$(docker exec "$web" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/config/ 2>/dev/null)" == "404" ]]; then
        break
    fi
    sleep 1
done

# curl inside the nginx container: -g so [ ] in a URL are literal.
request() {
    docker exec "$web" curl -gsS -o /dev/null -w '%{http_code}' "$@" || true
}
# Same, in another container: request_in <container> <curl args...>.
request_in() {
    local container="$1"
    shift
    docker exec "$container" curl -gsS -o /dev/null -w '%{http_code}' "$@" || true
}

echo "==> Access log redaction"
# Each case: tag, path, expected request line in the log. The tag goes in the
# User-Agent so its line can be found again.
cases=(
    "keys-first|/api/items?key_identity=SECRETID1&key_credential=SECRETCRED1&page=2|GET /api/items?key_identity=[REDACTED]&key_credential=[REDACTED]&page=2 HTTP/1.1"
    "keys-middle|/api/items?page=2&key_identity=SECRETID2&per_page=50&key_credential=SECRETCRED2|GET /api/items?page=2&key_identity=[REDACTED]&per_page=50&key_credential=[REDACTED] HTTP/1.1"
    "one-key-last|/api/items?is_public=0&per_page=1&key_credential=SECRETCRED3|GET /api/items?is_public=0&per_page=1&key_credential=[REDACTED] HTTP/1.1"
    "encoded-values|/api/items?key_identity=SECRET%2BID4%3D&key_credential=SECRET%26CRED4%2F|GET /api/items?key_identity=[REDACTED]&key_credential=[REDACTED] HTTP/1.1"
    "php-spellings|/api/items?key%5Fidentity=SECRETID5&Key.Credential=SECRETCRED5|GET /api/items?key%5Fidentity=[REDACTED]&Key.Credential=[REDACTED] HTTP/1.1"
    "repeated-keys|/api/items?key_identity=SECRETID6&key_identity=SECRETID6B&key_credential=SECRETCRED6&page=1|GET /api/items?[REDACTED] HTTP/1.1"
    "empty-value|/api/items?key_identity=&page=1|GET /api/items?key_identity=&page=1 HTTP/1.1"
    "no-key|/api/items?page=3&sort_by=id&sort_order=asc|GET /api/items?page=3&sort_by=id&sort_order=asc HTTP/1.1"
)
for entry in "${cases[@]}"; do
    IFS='|' read -r tag path _ <<< "$entry"
    request -A "check-$tag" "http://127.0.0.1$path" >/dev/null
done
request -A "check-referer" -e "https://example.org/api/items?page=1&key_credential=SECRETCRED7" \
    "http://127.0.0.1/s/amira/page/about" >/dev/null
sleep 1

# The access log is nginx's stdout; stderr is the error log (see below).
access_log="$(docker logs "$web" 2>/dev/null)"
for entry in "${cases[@]}"; do
    IFS='|' read -r tag _ expected <<< "$entry"
    line="$(grep -F "\"check-$tag\"" <<< "$access_log" || true)"
    if [[ -z "$line" ]]; then
        fail "$tag: no access log line"
    elif ! grep -qF "\"$expected\"" <<< "$line"; then
        fail "$tag: expected \"$expected\", logged: $line"
    else
        echo "    ok  $tag"
    fi
done
line="$(grep -F '"check-referer"' <<< "$access_log" || true)"
if grep -qF '"GET /s/amira/page/about HTTP/1.1"' <<< "$line" \
    && grep -qF '"https://example.org/api/items?[REDACTED]"' <<< "$line"; then
    echo "    ok  referer"
else
    fail "referer: logged: ${line:-nothing}"
fi
if grep -q 'SECRET' <<< "$access_log"; then
    fail "a key value reached the access log:"
    grep 'SECRET' <<< "$access_log" >&2
fi
# Same field layout as the image's "main" format, so log tooling still parses it.
if ! grep -F '"check-no-key"' <<< "$access_log" \
    | grep -qE '^[0-9a-f.:]+ - - \[[^]]+\] "GET [^"]+" [0-9]{3} [0-9]+ "-" "check-no-key" "-"$'; then
    fail "the access log line no longer has the fields of nginx's main format"
fi

# Response headers of a GET, lower-cased names, CRs stripped. First argument:
# the container.
headers() {
    local container="$1"
    shift
    docker exec "$container" curl -gsS -o /dev/null -D - "$@" | tr -d '\r' \
        | sed -E 's/^([^:]+):/\L\1:/' || true
}

# expect_header <description> <headers> <grep -E pattern on a header line>
expect_header() {
    if grep -qE "$3" <<< "$2"; then echo "    ok  $1"; else fail "$1: no line matching '$3' in: $2"; fi
}
expect_no_header() {
    if grep -qE "$3" <<< "$2"; then fail "$1: unexpected line matching '$3' in: $2"; else echo "    ok  $1"; fi
}

long='^cache-control: public, max-age=31536000, immutable$'
week='^cache-control: public, max-age=604800$'
revalidate='^cache-control: public, max-age=0, must-revalidate$'
sandbox="^content-security-policy: sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:$"
frame='^content-security-policy: frame-ancestors '

echo "==> Static asset caching"
h="$(headers "$web" 'http://127.0.0.1/application/asset/css/style.css?v=4.2.1')"
expect_header "core asset with ?v= -> a year, immutable" "$h" "$long"
h="$(headers "$web" http://127.0.0.1/application/asset/css/style.css)"
expect_header "core asset without ?v= -> revalidate" "$h" "$revalidate"
expect_header "ETag kept" "$h" '^etag: '
expect_header "Last-Modified kept" "$h" '^last-modified: '
h="$(headers "$web" 'http://127.0.0.1/application/asset/css/style.css?v=')"
expect_header "core asset with empty ?v= -> revalidate" "$h" "$revalidate"
h="$(headers "$web" 'http://127.0.0.1/modules/Probe/asset/js/probe.js?v=1.0.0')"
expect_header "module asset with ?v= -> a week" "$h" "$week"
h="$(headers "$web" http://127.0.0.1/modules/Probe/asset/js/probe.js)"
expect_header "module asset without ?v= -> revalidate" "$h" "$revalidate"
h="$(headers "$web" 'http://127.0.0.1/themes/probe/asset/css/style.css?v=2.0')"
expect_header "theme asset with ?v= -> a week" "$h" "$week"
h="$(headers "$web" 'http://127.0.0.1/modules/Probe/asset/js/probe.mjs?v=1.0.0')"
expect_header ".mjs with ?v= -> a week" "$h" "$week"
expect_header ".mjs served as JavaScript" "$h" '^content-type: application/javascript'
h="$(headers "$web" http://127.0.0.1/modules/Probe/asset/js/probe.mjs)"
expect_header ".mjs without ?v= -> revalidate" "$h" "$revalidate"

echo "==> /files/"
h="$(headers "$web" "http://127.0.0.1/files/original/$storage_id.jpg")"
expect_header "original/ -> a year, immutable" "$h" "$long"
expect_header "original/ keeps the frame-ancestors CSP" "$h" "$frame"
expect_no_header "no sandbox CSP on a JPEG" "$h" '^content-security-policy: sandbox'
expect_header "security headers on /files/" "$h" '^x-content-type-options: nosniff$'
h="$(headers "$web" "http://127.0.0.1/files/asset/$storage_id.png")"
expect_header "asset/ -> a year, immutable" "$h" "$long"
h="$(headers "$web" "http://127.0.0.1/files/large/$storage_id.jpg")"
expect_header "large/ -> a week" "$h" "$week"
h="$(headers "$web" http://127.0.0.1/files/probe-module/dump.nt.gz)"
expect_header "other /files/ directory -> revalidate" "$h" "$revalidate"
h="$(headers "$web" 'http://127.0.0.1/files/probe-module/probe.jpg?v=1')"
expect_header "other /files/ directory, image with ?v= -> still revalidate" "$h" "$revalidate"
for ext in svg html xml; do
    h="$(headers "$web" "http://127.0.0.1/files/original/$storage_id.$ext")"
    expect_header "sandbox CSP on .$ext" "$h" "$sandbox"
    expect_header "frame-ancestors CSP still sent with .$ext" "$h" "$frame"
done
h="$(headers "$web" "http://127.0.0.1/files/original/$storage_id.pdf")"
expect_no_header "no sandbox CSP on a PDF" "$h" '^content-security-policy: sandbox'
h="$(headers "$web" "http://127.0.0.1/application/asset/css/style.css")"
expect_no_header "no sandbox CSP outside /files/" "$h" '^content-security-policy: sandbox'
for probe in "files/probe.php|404" "files/original/$storage_id.jpg.php|404" \
    "files/original/probe.php/x.jpg|404" "files/probe.sql|404" "files/.htaccess|403" \
    "files/backup/theme.zip|404" "files/iiif/3/1.manifest.json|404" "files/import/|404"; do
    IFS='|' read -r path expected <<< "$probe"
    code="$(request "http://127.0.0.1/$path")"
    [[ "$code" == "$expected" ]] && echo "    ok  /$path -> $expected" || fail "/$path -> $code, expected $expected"
done
# A missing file still goes to Omeka's router, absent here, hence 502.
code="$(request "http://127.0.0.1/files/original/missing.jpg")"
[[ "$code" == "502" ]] && echo "    ok  missing /files/ file -> index.php (502 without php)" \
    || fail "missing /files/ file -> $code, expected 502 from the index.php fallback"

echo "==> Security headers"
h="$(headers "$web" http://127.0.0.1/config/)"
expect_header "X-XSS-Protection: 0 (server level)" "$h" '^x-xss-protection: 0$'
h="$(headers "$web" http://127.0.0.1/application/asset/css/style.css)"
expect_header "X-XSS-Protection: 0 (snippet)" "$h" '^x-xss-protection: 0$'

echo "==> HSTS"
h="$(headers "$web" -H 'X-Forwarded-Proto: https' http://127.0.0.1/config/)"
expect_no_header "absent by default" "$h" '^strict-transport-security:'
# Second container: HSTS on, and the curl inside it (127.0.0.1) is the trusted
# proxy. The later -e wins over the value from Compose.
docker run -d --name "$web_hsts" --network "$network" "${run_args[@]}" \
    -e NGINX_HSTS_MAX_AGE=31536000 -e NGINX_TRUSTED_PROXY_CIDR=127.0.0.1/32 "$image" >/dev/null
for _ in $(seq 1 30); do
    if [[ "$(docker exec "$web_hsts" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/config/ 2>/dev/null)" == "404" ]]; then
        break
    fi
    sleep 1
done
hsts='^strict-transport-security: max-age=31536000$'
h="$(headers "$web_hsts" -H 'X-Forwarded-Proto: https' http://127.0.0.1/config/)"
expect_header "HTTPS via trusted proxy -> sent (server level)" "$h" "$hsts"
h="$(headers "$web_hsts" -H 'X-Forwarded-Proto: https' 'http://127.0.0.1/application/asset/css/style.css?v=1')"
expect_header "HTTPS via trusted proxy -> sent (snippet)" "$h" "$hsts"
h="$(headers "$web_hsts" -H 'X-Forwarded-Proto: https' "http://127.0.0.1/files/original/$storage_id.svg")"
expect_header "HTTPS via trusted proxy -> sent (/files/)" "$h" "$hsts"
h="$(headers "$web_hsts" -H 'X-Forwarded-Proto: https' http://127.0.0.1/s/probe/page/about)"
expect_header "HTTPS via trusted proxy -> sent (FastCGI location)" "$h" "$hsts"
h="$(headers "$web_hsts" http://127.0.0.1/config/)"
expect_no_header "plain HTTP -> absent" "$h" '^strict-transport-security:'
h="$(headers "$web_hsts" -H 'X-Forwarded-Proto: http' http://127.0.0.1/application/asset/css/style.css)"
expect_no_header "proxy said http -> absent (snippet)" "$h" '^strict-transport-security:'
docker rm -fv "$web_hsts" >/dev/null

# wait_ready <container>: until nginx answers (the deny rule's 404).
wait_ready() {
    for _ in $(seq 1 30); do
        if [[ "$(docker exec "$1" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/config/ 2>/dev/null)" == "404" ]]; then
            return 0
        fi
        sleep 1
    done
}

# burst_codes <container> <count> <curl args...>: the status codes of <count>
# back-to-back requests, one per line, from one curl process (so the burst is
# really back to back).
burst_codes() {
    local container="$1" count="$2"
    shift 2
    local urls=()
    for _ in $(seq 1 "$count"); do urls+=("$@"); done
    docker exec "$container" curl -gsS -o /dev/null -w '%{http_code}\n' "${urls[@]}" || true
}

echo "==> /api rate limit"
codes="$(burst_codes "$web" 40 http://127.0.0.1/api/items)"
if grep -q '^429$' <<< "$codes"; then
    fail "default (off): a burst to /api answered 429: $(sort <<< "$codes" | uniq -c | tr '\n' ' ')"
else
    echo "    ok  off by default: 40 requests to /api, no 429"
fi
# Third container: limit on at one request a minute, so everything past the
# burst of 20 (plus the first request) is refused; the curl inside it
# (127.0.0.1) is the trusted proxy so X-Forwarded-For can name other clients.
docker run -d --name "$web_api" --network "$network" "${run_args[@]}" \
    -e NGINX_API_RATE_LIMIT=on -e NGINX_API_RATE=1r/m -e NGINX_TRUSTED_PROXY_CIDR=127.0.0.1/32 \
    "$image" >/dev/null
wait_ready "$web_api"
codes="$(burst_codes "$web_api" 30 -A check-api-burst 'http://127.0.0.1/api/items?key_identity=SECRETAPIID&key_credential=SECRETAPICRED')"
passed="$(grep -c '^502$' <<< "$codes" || true)"
limited="$(grep -c '^429$' <<< "$codes" || true)"
if [[ "$passed" == "21" && "$limited" == "9" ]]; then
    echo "    ok  on: burst of 20 + 1 reached index.php (502 without php), the other 9 -> 429"
else
    fail "on: expected 21 x 502 then 9 x 429 for /api/items, got: $(sort <<< "$codes" | uniq -c | tr '\n' ' ')"
fi
for path in /api /api/ /api/items/1 /api-local /api-local/resource_templates/1 /api/items/1.css; do
    code="$(request_in "$web_api" "http://127.0.0.1$path")"
    [[ "$code" == "429" ]] && echo "    ok  $path -> 429 once the budget is spent" \
        || fail "$path -> $code, expected 429 once the budget is spent"
done
for probe in "/s/probe/page/about|502" "/api-context|502" "/apix|502" \
    "/login|502" "/application/asset/css/style.css|200"; do
    IFS='|' read -r path expected <<< "$probe"
    code="$(request_in "$web_api" "http://127.0.0.1$path")"
    [[ "$code" == "$expected" ]] && echo "    ok  $path not limited ($code)" \
        || fail "$path -> $code, expected $expected (not rate-limited)"
done
# Deny rules keep winning over the API location.
for probe in "/api/.env|403" "/api/x.php|404" "/api/dump.sql|404"; do
    IFS='|' read -r path expected <<< "$probe"
    code="$(request_in "$web_api" "http://127.0.0.1$path")"
    [[ "$code" == "$expected" ]] && echo "    ok  $path -> $expected (deny rule first)" \
        || fail "$path -> $code, expected $expected"
done
# Keyed on the real client: another visitor behind the trusted proxy has a
# full budget.
code="$(request_in "$web_api" -H 'X-Forwarded-For: 203.0.113.7' http://127.0.0.1/api/items)"
[[ "$code" == "502" ]] && echo "    ok  another client (X-Forwarded-For via trusted proxy) not limited" \
    || fail "another client behind the trusted proxy -> $code, expected 502 (own budget)"
sleep 1
api_log="$(docker logs "$web_api" 2>/dev/null)"
if grep -q 'SECRET' <<< "$api_log"; then
    fail "a key value reached the access log of rate-limited requests"
# One grep: piped into grep -q, the first is cut off while writing on a busy
# machine, and pipefail makes that a failure.
elif grep -qE '" 429 [0-9]+ .*"check-api-burst"' <<< "$api_log"; then
    echo "    ok  429s logged, keys redacted"
else
    fail "no redacted 429 line for the burst in the access log"
fi
docker rm -fv "$web_api" >/dev/null

echo "==> /login rate limit"
# Always on: 5r/m with burst=3 nodelay, so 1 + 3 requests reach index.php and
# the rest answer 429. Omeka routes /login(/.*)?, so a trailing slash or a
# static-looking suffix must hit the same budget; /admin/login is not a login
# route (Omeka only redirects it) and is not limited.
codes="$(burst_codes "$web" 8 http://127.0.0.1/login)"
passed="$(grep -c '^502$' <<< "$codes" || true)"
limited="$(grep -c '^429$' <<< "$codes" || true)"
if [[ "$passed" == "4" && "$limited" == "4" ]]; then
    echo "    ok  burst of 3 + 1 reached index.php (502 without php), the other 4 -> 429"
else
    fail "expected 4 x 502 then 4 x 429 for /login, got: $(sort <<< "$codes" | uniq -c | tr '\n' ' ')"
fi
for path in /login/ /login/x.css /login?redirect_url=/admin; do
    code="$(request_in "$web" "http://127.0.0.1$path")"
    [[ "$code" == "429" ]] && echo "    ok  $path -> 429 once the budget is spent" \
        || fail "$path -> $code, expected 429 once the budget is spent"
done
for probe in "/admin/login|502" "/loginx|502" "/s/probe/page/login|502"; do
    IFS='|' read -r path expected <<< "$probe"
    code="$(request_in "$web" "http://127.0.0.1$path")"
    [[ "$code" == "$expected" ]] && echo "    ok  $path not limited ($code)" \
        || fail "$path -> $code, expected $expected (not rate-limited)"
done

# /forgot-password has the same limit and a budget of its own: the one for
# /login is spent by now.
codes="$(burst_codes "$web" 8 http://127.0.0.1/forgot-password)"
if [[ "$(grep -c '^502$' <<< "$codes" || true)" == "4" && "$(grep -c '^429$' <<< "$codes" || true)" == "4" ]]; then
    echo "    ok  /forgot-password: own budget of 4, then 429"
else
    fail "expected 4 x 502 then 4 x 429 for /forgot-password, got: $(sort <<< "$codes" | uniq -c | tr '\n' ' ')"
fi

echo "==> Upload size"
# nginx spools the whole body before it contacts php (absent, so 502). A 500
# means the spool is too small for what client_max_body_size accepts.
for probe in "95|502" "101|413"; do
    IFS='|' read -r megabytes expected <<< "$probe"
    # Content-Length spelled out, as a browser sends it: curl would use chunked
    # encoding for standard input. size_upload proves the body really went.
    read -r code sent <<< "$(docker exec "$web" sh -c "dd if=/dev/zero bs=1M count=$megabytes 2>/dev/null \
        | curl -s -o /dev/null -w '%{http_code} %{size_upload}' -H 'Expect:' -H 'Transfer-Encoding:' \
            -H 'Content-Length: $((megabytes * 1048576))' -T - -X POST http://127.0.0.1/admin/item/add" || true)"
    if [[ "$code" == "$expected" && ( "$expected" == 413 || "$sent" == "$((megabytes * 1048576))" ) ]]; then
        echo "    ok  ${megabytes} MB -> $expected"
    else
        fail "${megabytes} MB upload -> ${code:-no answer} after ${sent:-0} bytes, expected $expected"
    fi
done

if [[ "$variant" == "amira" ]]; then
    echo "==> /curator/mcp with no curator service"
    code="$(request -X POST -H 'Authorization: Bearer check-token' http://127.0.0.1/curator/mcp)"
    [[ "$code" == "502" ]] && echo "    ok  POST /curator/mcp -> 502" || fail "POST /curator/mcp -> $code, expected 502"
    code="$(request http://127.0.0.1/mcp)"
    [[ "$code" == "502" ]] && echo "    ok  GET /mcp -> 502" || fail "GET /mcp -> $code, expected 502"
    # Reserved for the OAuth step; until it is routed the dot-path deny answers.
    code="$(request http://127.0.0.1/.well-known/oauth-protected-resource/curator/mcp)"
    [[ "$code" == "403" ]] && echo "    ok  OAuth metadata path -> 403 (not routed yet)" \
        || fail "/.well-known/oauth-protected-resource/curator/mcp -> $code, expected 403"

    echo "==> /curator/mcp with a stand-in curator service"
    printf '%s\n' \
        'server {' \
        '    listen 8787;' \
        '    location / {' \
        '        default_type text/plain;' \
        '        add_header Cache-Control "public, max-age=600" always;' \
        '        return 200 "uri=$request_uri auth=$http_authorization xff=$http_x_forwarded_for\n";' \
        '    }' \
        '}' > "$workdir/stub.conf"
    docker run -d --name "$stub" --network "$network" --network-alias amira-mcp-curator \
        -v "$workdir/stub.conf:/etc/nginx/conf.d/default.conf:ro" "$image" >/dev/null
    # The web nginx caches the earlier "not found" answer for valid=10s.
    sleep 11
    response="$(docker exec "$web" curl -gsS -D - -X POST \
        -H 'Authorization: Bearer check-token' -H 'X-Forwarded-For: 203.0.113.9' \
        -H 'Content-Type: application/json' --data '{}' \
        'http://127.0.0.1/curator/mcp?probe=1' || true)"
    grep -q '^HTTP/1.1 200' <<< "$response" && echo "    ok  proxied (200)" || fail "not proxied: $response"
    grep -qF 'uri=/mcp?probe=1 ' <<< "$response" && echo "    ok  path rewritten to /mcp, query kept" \
        || fail "upstream did not see /mcp?probe=1: $response"
    grep -qF 'auth=Bearer check-token ' <<< "$response" && echo "    ok  Authorization passed through" \
        || fail "Authorization did not reach the upstream: $response"
    grep -qE 'xff=127\.0\.0\.1$' <<< "$response" && echo "    ok  X-Forwarded-For overwritten" \
        || fail "X-Forwarded-For was not overwritten with the client address: $response"
    if grep -qi '^cache-control: no-store' <<< "$response" && ! grep -qi 'max-age=600' <<< "$response"; then
        echo "    ok  Cache-Control: no-store"
    else
        fail "upstream caching headers were not replaced by no-store: $response"
    fi
    grep -qi '^x-content-type-options: nosniff' <<< "$response" && echo "    ok  security headers restated" \
        || fail "the location's add_header dropped the server-level security headers: $response"
    # Exact match only: nothing below /curator/mcp (such as the server's
    # token-protected /metrics) is reachable through it.
    body="$(docker exec "$web" curl -gsS http://127.0.0.1/curator/mcp/metrics || true)"
    grep -qF 'uri=' <<< "$body" && fail "/curator/mcp/metrics reached the curator service" \
        || echo "    ok  /curator/mcp/metrics not proxied"
fi

if [[ "$variant" == "amira-chat" ]]; then
    echo "==> /chat/ with the model machine unreachable"
    code="$(request http://127.0.0.1/chat/widget.js)"
    [[ "$code" == "502" ]] && echo "    ok  /chat/widget.js -> 502" || fail "/chat/widget.js -> $code, expected 502"

    chat_stub() {
        docker rm -fv "$stub" >/dev/null 2>&1 || true
        docker run -d --name "$stub" --network "$network" --network-alias "$AMIRA_CHAT_HOST" \
            -v "$workdir/chat-$1:/srv/chat:ro" \
            -v "$workdir/chat-$1/stub.conf:/etc/nginx/conf.d/default.conf:ro" "$image" >/dev/null
        # The web nginx caches the previous DNS answer for valid=10s.
        sleep 11
    }

    echo "==> /chat/ with a stand-in model machine"
    chat_stub stub
    response="$(docker exec "$web" curl -gsS -D - -H 'X-Amira-Chat-Proxy: forged' \
        -H 'X-Real-IP: 203.0.113.9' -H 'Cookie: omeka=session' \
        -e 'http://127.0.0.1/s/a/dre-search?q=searched+words' \
        'http://127.0.0.1/chat/widget.js?probe=1' || true)"
    grep -q '^HTTP/1.1 200' <<< "$response" && echo "    ok  proxied over verified TLS (200)" || fail "not proxied: $response"
    grep -qF 'uri=/chat/widget.js?probe=1 ' <<< "$response" && echo "    ok  path and query unchanged, *.js included" \
        || fail "upstream did not see /chat/widget.js?probe=1: $response"
    grep -qF 'token=check-chat-token ' <<< "$response" && echo "    ok  proxy token set, the client's ignored" \
        || fail "the proxy token did not reach the upstream, or a client can set it: $response"
    grep -qF 'ip=127.0.0.1 ' <<< "$response" && echo "    ok  X-Real-IP overwritten" \
        || fail "X-Real-IP was not overwritten with the client address: $response"
    grep -qF 'cookie=[]' <<< "$response" && echo "    ok  Omeka's cookie withheld" \
        || fail "the site's cookie reached the model machine: $response"
    grep -qF 'referer=[]' <<< "$response" && echo "    ok  address of the open page withheld" \
        || fail "the address of the open page reached the model machine: $response"
    grep -qi '^x-accel-buffering: no' <<< "$response" && echo "    ok  X-Accel-Buffering passed on" \
        || fail "X-Accel-Buffering did not reach the client, so the TLS nginx in front would buffer answers: $response"
    grep -qi '^x-content-type-options: nosniff' <<< "$response" && echo "    ok  server-level security headers kept" \
        || fail "the /chat/ location dropped the server-level security headers: $response"
    code="$(request --interface 127.0.0.2 http://127.0.0.1/chat/api/health)"
    [[ "$code" == "403" ]] && echo "    ok  deny line in proxy.conf -> 403" || fail "denied address -> $code, expected 403"
    code="$(docker exec "$web" sh -c "head -c 17000 /dev/zero | curl -s -o /dev/null -w '%{http_code}' --data-binary @- http://127.0.0.1/chat/api/message" || true)"
    [[ "$code" == "413" ]] && echo "    ok  17 kB question -> 413" || fail "17 kB question -> $code, expected 413"

    # 20 answers in progress from one visitor; the site itself must go on.
    codes="$(docker exec "$web" sh -c 'for i in $(seq 20); do curl -s -m 6 -o /dev/null http://127.0.0.1/chat/slow & done; sleep 2
        curl -s -o /dev/null -w "%{http_code} " http://127.0.0.1/chat/api/health
        curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/probe-page.html; wait' || true)"
    [[ "$codes" == "429 "* && "$codes" != *" 429" && "$codes" != *" 000" ]] \
        && echo "    ok  21st open connection of one visitor -> 429, the site still answers (${codes#* })" \
        || fail "with 20 connections open, /chat/ and the site answered: $codes, expected 429 and not 429"
    sleep 5
    code="$(request http://127.0.0.1/chat/api/health)"
    [[ "$code" == "200" ]] && echo "    ok  and /chat/ answers again once they close" || fail "/chat/ after the connections closed -> $code"

    echo "==> /chat/ with another certificate for the same name"
    chat_stub impostor
    code="$(request http://127.0.0.1/chat/api/health)"
    [[ "$code" == "502" ]] && echo "    ok  refused (502)" || fail "an unknown certificate was accepted -> $code, expected 502"
    web_log="$(docker logs "$web" 2>&1)"
    grep -q 'SSL certificate verify error' <<< "$web_log" && echo "    ok  because of the certificate" \
        || fail "nginx did not log a certificate verify error"
fi

if [[ "$variant" == "analytics" ]]; then
    echo "==> Matomo tracker insertion"
    page="$(docker exec "$web" curl -gsS http://127.0.0.1/probe-page.html || true)"
    expected='["setTrackerUrl","/analytics/matomo.php"],["setSiteId","'"$MATOMO_SITE_ID"'"]'
    grep -qF "$expected" <<< "$page" && grep -qF '<script async src="/analytics/matomo.js"></script></head>' <<< "$page" \
        && echo "    ok  public page gets the tracker (site $MATOMO_SITE_ID)" \
        || fail "public page lacks the tracker: $page"
    grep -qF '["disableCookies"],["disableBrowserFeatureDetection"]' <<< "$page" \
        && echo "    ok  tracker runs without cookies or browser feature detection" \
        || fail "tracker does not disable cookies and feature detection: $page"
    [[ "$(grep -o '/analytics/matomo.js' <<< "$page" | wc -l)" == "1" ]] && echo "    ok  inserted once" \
        || fail "tracker inserted more or less than once: $page"
    # /logout, not /login: the /login rate limit above has used up its burst.
    for path in /admin/probe-page.html /logout/probe-page.html; do
        page="$(docker exec "$web" curl -gsS "http://127.0.0.1$path" || true)"
        if grep -qF '</head>' <<< "$page" && ! grep -qF '_paq' <<< "$page"; then
            echo "    ok  $path left alone"
        else
            fail "$path: tracker inserted or </head> lost: $page"
        fi
    done
    body="$(docker exec "$web" curl -gsS "http://127.0.0.1/files/original/$storage_id.pdf" || true)"
    [[ "$body" == "probe" ]] && echo "    ok  non-HTML untouched" || fail "a PDF was rewritten: $body"

    echo "==> /analytics/ static files and refusals"
    code="$(docker exec "$web" curl -gsS -o /dev/null -w '%{http_code} %{redirect_url}' http://127.0.0.1/analytics || true)"
    [[ "$code" == "301 http://127.0.0.1/analytics/" ]] && echo "    ok  /analytics -> /analytics/" \
        || fail "/analytics -> $code, expected 301 to /analytics/"
    for path in /analytics/matomo.js /analytics/plugins/Morpheus/images/logo.svg; do
        code="$(request "http://127.0.0.1$path")"
        [[ "$code" == "200" ]] && echo "    ok  $path -> 200" || fail "$path -> $code, expected 200"
    done
    for path in /analytics/config/config.ini.php /analytics/core/Probe.php /analytics/probe.php \
        /analytics/plugins/Probe/templates/probe.twig /analytics/tmp/cache/probe.html \
        /analytics/console /analytics/index.php/probe.js /analytics/matomo.php/x \
        /analytics/.git/config /analytics/../config.ini.php; do
        code="$(request "http://127.0.0.1$path")"
        [[ "$code" == "404" ]] && echo "    ok  $path -> 404" || fail "$path -> $code, expected 404"
    done

    echo "==> /analytics/ PHP with no matomo service"
    for path in /analytics/ /analytics/index.php /analytics/matomo.php; do
        code="$(request "http://127.0.0.1$path")"
        [[ "$code" == "502" ]] && echo "    ok  $path -> 502" || fail "$path -> $code, expected 502"
    done

    echo "==> /analytics/ PHP with a stand-in PHP-FPM"
    matomo_image="$(sed -nE 's/^FROM (matomo:[^[:space:]]+) AS matomo$/\1/p' _docker/analytics/Dockerfile)"
    [[ -n "$matomo_image" ]] || fail "no 'FROM matomo:... AS matomo' stage in _docker/analytics/Dockerfile"
    mkdir -p "$workdir/matomo-code"
    # Every script Matomo's code has, as far as nginx can tell: the three
    # entry points and one that must never run.
    for script in index matomo piwik probe; do
        printf '%s\n' '<?php' \
            'header("Content-Type: text/html");' \
            'echo "<html><head><title>m</title></head><body>";' \
            'foreach (["SCRIPT_FILENAME", "SCRIPT_NAME", "REQUEST_METHOD", "REMOTE_ADDR", "HTTPS", "HTTP_X_FORWARDED_FOR", "HTTP_CLIENT_IP", "HTTP_X_REAL_IP", "HTTP_PROXY", "QUERY_STRING"] as $k) {' \
            '    echo $k, "=[", $_SERVER[$k] ?? "", "] ";' \
            '}' \
            'echo "</body></html>";' > "$workdir/matomo-code/$script.php"
    done
    chmod -R a+rX "$workdir/matomo-code"
    # The same stand-in answers for Omeka's php too, so Omeka's pages take
    # their real route: try_files, then an internal redirect to /index.php.
    docker run -d --name "$stub" --network "$network" --network-alias matomo --network-alias php \
        --entrypoint php-fpm -v "$workdir/matomo-code:/usr/src/matomo:ro" \
        -v "$workdir/matomo-code:/var/www/html:ro" "$matomo_image" >/dev/null
    # The web nginx caches the earlier "not found" answer for valid=10s.
    sleep 11
    response="$(docker exec "$web" curl -gsS 'http://127.0.0.1/analytics/?module=CoreHome' || true)"
    grep -qF 'SCRIPT_FILENAME=[/usr/src/matomo/index.php] SCRIPT_NAME=[/analytics/index.php]' <<< "$response" \
        && grep -qF 'QUERY_STRING=[module=CoreHome]' <<< "$response" \
        && echo "    ok  /analytics/ runs index.php with its query" || fail "/analytics/ not routed to index.php: $response"
    grep -qF '_paq' <<< "$response" && fail "tracker inserted into Matomo's own page: $response" \
        || echo "    ok  Matomo's pages are not tracked"
    # Omeka's own pages, through /index.php: the exclusions must hold after
    # the internal redirect. (Not /login: its rate limit is spent above.)
    for path in '/s/probe/item/1' '/s/probe?next=/admin' '/item/1'; do
        page="$(docker exec "$web" curl -gsS "http://127.0.0.1$path" || true)"
        if grep -qF 'SCRIPT_FILENAME=[/var/www/html/index.php]' <<< "$page" && grep -qF '_paq' <<< "$page"; then
            echo "    ok  Omeka page $path tracked"
        else
            fail "Omeka page $path not tracked: $page"
        fi
    done
    # (/admin and /logout themselves are directories of the stand-in docroot
    # here, which nginx redirects with a slash.)
    for path in /admin/item/1 '/admin/items?x=1' //admin/item /logout/x /forgot-password /create-password/abc /maintenance; do
        page="$(docker exec "$web" curl -gsS "http://127.0.0.1$path" || true)"
        if grep -qF 'SCRIPT_FILENAME=[/var/www/html/index.php]' <<< "$page" && ! grep -qF '_paq' <<< "$page"; then
            echo "    ok  Omeka page $path not tracked"
        else
            fail "Omeka page $path tracked or not routed to index.php: $page"
        fi
    done
    for script in index matomo piwik; do
        response="$(docker exec "$web" curl -gsS -X POST --data 'idsite=1' "http://127.0.0.1/analytics/$script.php" || true)"
        grep -qF "SCRIPT_FILENAME=[/usr/src/matomo/$script.php] SCRIPT_NAME=[/analytics/$script.php] REQUEST_METHOD=[POST]" <<< "$response" \
            && echo "    ok  POST /analytics/$script.php runs $script.php" || fail "/analytics/$script.php: $response"
    done
    code="$(request http://127.0.0.1/analytics/probe.php)"
    [[ "$code" == "404" ]] && echo "    ok  any other script -> 404" || fail "/analytics/probe.php -> $code, expected 404"
    # From the stand-in's own address, inside the trusted proxy range: nginx
    # takes the visitor from X-Forwarded-For, and Matomo sees only that.
    response="$(docker exec "$stub" curl -gsS -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: https' \
        -H 'Client-IP: 198.51.100.1' -H 'X-Real-IP: 198.51.100.2' -H 'Proxy: http://198.51.100.3' \
        "http://$web/analytics/matomo.php?rec=1" || true)"
    grep -qF 'REMOTE_ADDR=[203.0.113.9] HTTPS=[on] HTTP_X_FORWARDED_FOR=[] HTTP_CLIENT_IP=[] HTTP_X_REAL_IP=[] HTTP_PROXY=[]' <<< "$response" \
        && echo "    ok  tracker sees the visitor's address only, proxy headers blanked" \
        || fail "tracker request not as expected: $response"
    response="$(docker exec "$web" curl -gsS -H 'X-Forwarded-For: 203.0.113.9' "http://127.0.0.1/analytics/matomo.php" || true)"
    grep -qF 'REMOTE_ADDR=[127.0.0.1] HTTPS=[]' <<< "$response" \
        && echo "    ok  X-Forwarded-For from an untrusted client ignored" \
        || fail "untrusted X-Forwarded-For believed: $response"

    echo "==> Page cache"
    # Omeka's index.php here answers with a number that is new on every run, so
    # a repeated number is a reused page. The query string says which headers
    # it sends: ?allow=N is what AnonymousVisitors.php does with a public page.
    mkdir -p "$workdir/omeka-code"
    printf '%s\n' '<?php' \
        'header("Content-Type: text/html");' \
        'header("Cache-Control: " . ($_GET["cc"] ?? "no-store, no-cache, must-revalidate"));' \
        'if (isset($_GET["allow"])) { header("X-Accel-Expires: " . $_GET["allow"]); }' \
        'if (isset($_GET["cookie"])) { header("Set-Cookie: probe=1"); }' \
        'if (isset($_GET["to"])) { header("Location: /elsewhere", true, 302); }' \
        'if (isset($_GET["csp"])) { header("Content-Security-Policy: " . $_GET["csp"]); }' \
        'echo "<html><head></head><body>run=", hrtime(true), " since=", $_SERVER["HTTP_IF_MODIFIED_SINCE"] ?? "", "</body></html>";' \
        > "$workdir/omeka-code/index.php"
    chmod -R a+rX "$workdir/omeka-code"
    docker rm -fv "$stub" >/dev/null
    docker run -d --name "$stub" --network "$network" --network-alias matomo --network-alias php \
        --entrypoint php-fpm -v "$workdir/omeka-code:/var/www/html:ro" "$matomo_image" >/dev/null
    docker run -d --name "$web_cache" --network "$network" "${run_args[@]}" \
        -e PAGE_CACHE_SECONDS=60 "$image" >/dev/null
    wait_ready "$web_cache"
    sleep 11 # the first nginx remembers the old stand-in's address for 10 s
    # page <container> <path> [curl args...]: "<X-Page-Cache> <run number>"
    page() {
        local container="$1" path="$2" response
        shift 2
        response="$(docker exec "$container" curl -gsS -D - "$@" "http://127.0.0.1$path" | tr -d '\r' || true)"
        echo "$(sed -nE 's/^X-Page-Cache: //Ip' <<< "$response") $(grep -oE 'run=[0-9]+' <<< "$response" || echo no-answer)"
    }
    # reused <yes|no> <label> <container> <path> [curl args...]: the path is
    # requested as a plain visitor would, then again with the arguments.
    reused() {
        local expected="$1" label="$2" container="$3" path="$4" first second verdict=no
        shift 4
        first="$(page "$container" "$path")"
        second="$(page "$container" "$path" "$@")"
        [[ "${first#* }" != "${second#* }" ]] || verdict=yes
        if [[ "$verdict" == "$expected" && "$first$second" != *no-answer* ]]; then
            echo "    ok  $label"
        else
            fail "$label: got '$first' then '$second', expected reuse: $expected"
        fi
    }
    reused no "off by default, even for a page php allows" "$web" "/s/a/off?allow=60"
    [[ "$(page "$web" "/s/a/off?allow=60")" == " run="* ]] || fail "X-Page-Cache sent although the cache is off"
    reused yes "a page php allows is reused" "$web_cache" "/s/a/page?allow=60"
    [[ "$(page "$web_cache" "/s/a/page?allow=60")" == "HIT "* ]] || fail "a reused page does not say X-Page-Cache: HIT"
    reused yes "so is a redirect" "$web_cache" "/s/a/redirect?allow=60&to"
    reused yes "a client that sends no Accept header" "$web_cache" "/s/a/page?allow=60" -H 'Accept:'
    reused no "a page php did not allow" "$web_cache" "/s/a/plain"
    reused no "not even one marked public for a day" "$web_cache" "/s/a/public?cc=public,%20max-age=86400"
    reused no "a page that sets a cookie" "$web_cache" "/s/a/cookie?allow=60&cookie"
    reused no "a visitor with a cookie" "$web_cache" "/s/a/v1?allow=60" -b probe=1
    reused no "an Authorization header" "$web_cache" "/s/a/v2?allow=60" -H 'Authorization: Bearer x'
    reused no "a range" "$web_cache" "/s/a/v3?allow=60" -r 0-3000
    reused no "a script's request" "$web_cache" "/s/a/v4?allow=60" -H 'X-Requested-With: XMLHttpRequest'
    reused no "linked data" "$web_cache" "/s/a/v5?allow=60" -H 'Accept: application/ld+json'
    reused no "a browser, from what curl got" "$web_cache" "/s/a/v6?allow=60" -H 'Accept: text/html,application/xhtml+xml'
    reused no "another host name" "$web_cache" "/s/a/v7?allow=60" -H 'Host: other.example.org'
    reused no "a POST" "$web_cache" "/s/a/v8?allow=60" -d x=1
    # What a tracker overlay adds is added to the copy as well.
    page_body="$(docker exec "$web_cache" curl -gsS "http://127.0.0.1/s/a/page?allow=60" || true)"
    grep -qF '_paq' <<< "$page_body" && echo "    ok  a reused page still carries the tracker" \
        || fail "reused page without the tracker: $page_body"
    first="$(page "$web_cache" "/s/a/short?allow=1")"
    sleep 2.1
    second="$(page "$web_cache" "/s/a/short?allow=1")"
    [[ "$first" == "MISS run="* && "$second" == "EXPIRED run="* && "${first#* }" != "${second#* }" ]] \
        && echo "    ok  built again once its time is up" || fail "expiry: got '$first' then '$second'"
    # Off, and for visitors who skip the cache, conditional requests reach php.
    for container in "$web" "$web_cache"; do
        response="$(docker exec "$container" curl -gsS -b probe=1 -H 'If-Modified-Since: probe-date' "http://127.0.0.1/s/a/since" || true)"
        grep -qF 'since=probe-date' <<< "$response" || fail "If-Modified-Since did not reach php: $response"
    done

    echo "==> Pages any website may embed"
    # ?csp= is the policy php sends: "frame-ancestors *;" is what DRE
    # Visualizations' /dre-embed pages carry. nginx's own rule must be gone
    # there, from a reused page as well, and stand everywhere else.
    own="^content-security-policy: frame-ancestors 'self'$"
    any='^content-security-policy: frame-ancestors [*];$'
    for container in "$web" "$web_cache" "$web_cache"; do
        h="$(headers "$container" 'http://127.0.0.1/s/a/embed?allow=60&csp=frame-ancestors%20*;')"
        expect_header "php's permission is sent" "$h" "$any"
        expect_no_header "nginx's rule is not" "$h" "$own"
    done
    expect_header "the last of these was a reused page" "$h" '^x-page-cache: HIT$'
    for policy in '' 'frame-ancestors%20*.example.org;' "frame-ancestors%20*;%20default-src%20'self'" "default-src%20'self'"; do
        h="$(headers "$web" "http://127.0.0.1/s/a/other?csp=$policy")"
        expect_header "nginx's rule stands beside '$policy'" "$h" "$own"
    done
fi

if (( failures > 0 )); then
    echo "nginx check failed ($variant): $failures failure(s)." >&2
    echo "--- nginx output ---" >&2
    docker logs "$web" >&2 || true
    exit 1
fi
echo "nginx check passed ($variant)."
