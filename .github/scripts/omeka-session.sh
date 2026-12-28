# shellcheck shell=bash
# Sourced by smoke.sh and test-upgrade.sh.

# sign_in <url> <cookie jar> <email> <password>: through Omeka's login form, as
# a browser does. Prints the status and where it leads.
sign_in() {
    local token
    token=$(curl -sS -c "$2" -b "$2" "$1/login" | grep -oE '<input[^>]*loginform_csrf[^>]*>' \
        | grep -oE 'value="[^"]+"' | cut -d'"' -f2)
    curl -sS -c "$2" -b "$2" -o /dev/null -w '%{http_code} %{redirect_url}' \
        --data-urlencode "email=$3" --data-urlencode "password=$4" \
        --data-urlencode "loginform_csrf=$token" -d submit=1 "$1/login"
}

# create_site <slug> <item title>: prints the item's ID (see the fixture).
create_site() {
    docker compose exec -T php sh -ec 'cat > /tmp/create-site.php; php /tmp/create-site.php "$@"; rm /tmp/create-site.php' \
        _ "$1" "$2" < .github/fixtures/create-site.php
}
