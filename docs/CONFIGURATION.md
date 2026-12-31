# Settings reference

Everything you can configure lives in one file. Copy `.env.example` to `.env` and
edit it. Settings marked **rebuild** become part of the image, so changing one
means running `bash scripts/rebuild-code.sh` rather than just restarting.

## Database

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `MYSQL_PASSWORD` | **Yes** | — | Password for Omeka's database user. Pick a long random one, without backslashes or single quotes (MySQL's image mangles them on first start). With [file-based secrets](#file-based-secrets-optional) it lives in a file instead |
| `MYSQL_DATABASE` | No | `omeka` | Name of the database |
| `MYSQL_USER` | No | `omeka` | Database user Omeka connects as |

The database's own root password is generated randomly at first start and is
never needed for day-to-day work.

### Changing the database password

`MYSQL_PASSWORD` sets the password when the database is created. Later, change it
in both places: first in the database, while the old one still works, then in
`.env`.

```bash
openssl rand -hex 24     # the new password
docker compose exec db sh -c 'mysql -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" -e "ALTER USER USER() IDENTIFIED BY \"$1\""' _ NEW-PASSWORD
nano .env                # MYSQL_PASSWORD=NEW-PASSWORD
docker compose up -d db php
```

The site shows errors between the second and the last step. With
`compose.secrets.yml`, the file takes the place of `.env`: see
[Living with it](#living-with-it).

## The site

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `OMEKA_VERSION` | No | `4.3.0` | **rebuild** — which Omeka S release to install. `latest` picks up whatever is newest at build time, which by definition hasn't been tested with this template; you'll get a warning if you use it |
| `OMEKA_ADMIN_EMAIL` | No | `admin@example.com` | E-mail (and login) of the first admin account. The first start always installs Omeka by itself; with all three admin settings set, it creates exactly this account |
| `OMEKA_ADMIN_USERNAME` | No | `Admin` | Display name of that first account |
| `OMEKA_ADMIN_PASSWORD` | No | generated | Its password. Without it (or without the other two) the first install makes up a random password and prints it once in `docker compose logs php` as "Generated admin password": sign in and change it. Used on the first start only: remove all three admin settings from `.env` once the site is up. The site logs a warning at every start while the password is still set |
| `OMEKA_TZ` | No | `UTC` | Timezone, e.g. `Europe/Berlin` |
| `OMEKA_LOCALE` | No | — | Language, e.g. `en_US` |
| `OMEKA_TITLE` | No | — | Site title |
| `OMEKA_SECRET_KEY` | Recommended | — | Key that encrypts secrets at rest (module API keys and similar). Generate once with `openssl rand -base64 32` and never change it: values encrypted with the old key become unreadable. Back it up with `.env` |
| `OMEKA_LOCAL_CONFIG` | No | `./_docker/local.config.php` | Path to your copy of Omeka's own configuration file |
| `OMEKA_SESSION_COOKIE_SECURE` | With HTTPS | `false` (`true` with `compose.tls.yml`) | `true` marks the login cookie *Secure*, so browsers only send it over HTTPS. Set it to `true` whenever the site is served over HTTPS through your own proxy; the [bundled HTTPS overlay](#bundled-https-composetlsyml) does that for you. Leave it `false` for a plain-HTTP install, or logging in stops working |
| `OMEKA_SESSION_COOKIE_SAMESITE` | No | `Lax` | The login cookie's SameSite policy (`Lax`, `Strict` or `None`). `Lax` suits nearly every site |
| `OMEKA_SESSION_LIFETIME` | No | 14 days (Omeka's) | Seconds an idle session is kept, signed-in ones included. To get rid of old anonymous ones without shortening logins, schedule [`scripts/maintenance.sh`](PRODUCTION.md#visitor-sessions-and-logs) instead |
| `OMEKA_SAVE_EMPTY_SESSIONS` | No | `false` | Omeka on its own gives every visitor a cookie and a database row, even when there is nothing to remember. This stack skips both until something is: a login, a form, a message. `true` brings Omeka's behaviour back, should a module depend on it |
| `OMEKA_SKIP_VOCABULARIES` | No | — | Prefixes of vocabularies not to import, comma-separated. `frapo,fabio,geo,marcrel` leaves out all the bundled ones |
| `UPLOAD_MAX_SIZE` | No | `100M` | Largest upload: one form submission with all its files. A number and `K`, `M` or `G`. Sets nginx and PHP together; an HTTPS proxy of your own has its own limit. Unfinished uploads go to disk, so allow for about twice the size in free space. Long uploads also have to finish within PHP's 300 seconds |
| `COMPOSE_PROJECT_NAME` | Recommended | folder name | Names the containers and volumes. Without it, renaming the folder starts an empty site beside the old data. Set it before the first start; on a running site, only to the name `docker compose ls` shows |
| `OMEKA_AUTO_INSTALL_MODULES` | No | `true` | At every start, install modules that are present on disk but not yet installed. `false` leaves that to the admin, so a module someone deliberately uninstalled stays uninstalled |

To change Omeka's own settings — thumbnail sizes, where files are stored, how
much gets logged — copy `_docker/local.config.php`, edit your copy, and point
`OMEKA_LOCAL_CONFIG` at it. The site can read that file but never writes to it,
and the backup script always saves whichever copy is actually in use.

## Outgoing e-mail

Omeka sends mail to activate new users and reset passwords, and modules send
notifications. The stack contains no mail server, so none of it is sent until
you name one:

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `OMEKA_SMTP_HOST` | For any mail | — | Your mail server. While it is empty, the php log warns at every start |
| `OMEKA_SMTP_SECURITY` | No | `tls` | `tls` (STARTTLS), `ssl` (TLS from the first byte) or `none` |
| `OMEKA_SMTP_PORT` | No | `587`, `465` or `25` | Follows `OMEKA_SMTP_SECURITY` |
| `OMEKA_SMTP_USERNAME`, `OMEKA_SMTP_PASSWORD` | No | — | Leave both empty for a relay that accepts this server without a login |
| `OMEKA_SMTP_PASSWORD_FILE` | No | — | A file inside the php container to read the password from instead, see below |
| `OMEKA_MAIL_FROM` | No | the administrator e-mail in Omeka's settings | Sender address. Many servers refuse one that does not belong to the account |
| `OMEKA_SMTP_HELO` | No | `localhost` | Name to introduce the site with; set the public hostname if the server rejects `localhost` |

Apply with `docker compose up -d php`, then request a password reset for your own
account at `/forgot-password`. A `mail` section in your own `local.config.php`
takes precedence over these settings.

To keep the password out of `.env`, for example with `compose.secrets.yml`, add
the file in a small overlay of your own and set
`OMEKA_SMTP_PASSWORD_FILE=/run/secrets/smtp_password`:

```yaml
services:
  php:
    secrets: [smtp_password]
secrets:
  smtp_password:
    file: ./secrets/smtp_password
```

## Being reachable

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `NGINX_PORT` | No | `80` | Which port on the machine the site answers on. Use `8080` if something else (an HTTPS proxy) holds port 80 |
| `NGINX_BIND` | No | `127.0.0.1` | Who can reach that port. The default means "this machine only", which is what you want behind an HTTPS proxy. Use `0.0.0.0` to serve plain HTTP directly to the internet |
| `SERVER_NAME` | No | `_` | Your public hostname, e.g. `omeka.example.edu`. The default accepts any name, which is fine only when a proxy sits in front |
| `FRAME_ANCESTORS` | No | `'self'` | Which other websites may embed your site in a frame. Default: only your own. Example: `"'self' https://www.example.org"`. A page whose module lets any website embed it (it sends `frame-ancestors *`, as the embed pages of DRE Visualizations do) is not held to this |
| `NGINX_API_RATE_LIMIT` | No | `off` | `on` limits how fast each client may call the REST API (`/api`, `/api-local`): after a burst of 20, requests beyond the rate get `429 Too Many Requests`. Off by default so harvesters and scripts keep working as before. Behind a proxy it only sees real client addresses if `NGINX_TRUSTED_PROXY_CIDR` is right. See [API rate limit](PRODUCTION.md#api-rate-limit) |
| `NGINX_API_RATE` | No | `10r/s` | The rate when the limit is on, in nginx's `limit_req` notation: `10r/s` (per second) or `600r/m` (per minute) |
| `PAGE_CACHE_SECONDS` | No | `0` (off) | Lets nginx reuse a public page for this many seconds for visitors who are not signed in. Try `60` on a site that crawlers keep busy. Read [what it does and doesn't do](PRODUCTION.md#page-cache-for-visitors) first |
| `NGINX_LOGIN_RATE` | No | `5r/m` | How often one client address may open `/login` or `/forgot-password` after the burst below; more gets `429`. Opening the page counts, not only failed logins |
| `NGINX_LOGIN_BURST` | No | `3` | Requests allowed at once on top of the first. Raise both when many people sign in from one address, for example `30r/m` and `40` for a class |
| `NGINX_HSTS_MAX_AGE` | No | `0` | Seconds for a `Strict-Transport-Security` header, which tells browsers to use HTTPS only. Sent only on requests your HTTPS proxy forwarded as HTTPS; `0` sends nothing. Use `31536000` (a year) once HTTPS works — browsers remember it, so don't set it while still testing. You can set HSTS on the proxy instead; don't do both. With `compose.tls.yml` leave it at `0`: Caddy sends the header (`CADDY_HSTS_MAX_AGE`) |
| `NGINX_TRUSTED_PROXY_CIDR` | No | `172.16.0.0/12` | The one address range whose `X-Forwarded-For`/`X-Forwarded-Proto` headers nginx believes: your proxy as the web container sees it. The default covers Docker's usual bridge networks, including the one the bundled Caddy connects from. If Docker hands out `192.168.x`/`10.x` networks instead, set it to that subnet, or every visitor appears as the proxy and Omeka builds `http://` links. With no proxy at all, use `192.0.2.1/32` |

Serving plain HTTP directly also needs `NGINX_TRUSTED_PROXY_CIDR`; see
[institution setup](INSTITUTION_SETUP.md#minimal-deployment).

## Bundled HTTPS (`compose.tls.yml`)

Only with `COMPOSE_FILE=docker-compose.yml:compose.tls.yml` (listed last; see
[the overlay order](INSTITUTION_SETUP.md#overlay-order)). A Caddy container then
takes ports 80 and 443, obtains and renews the certificate, and passes requests
to nginx, which is no longer published on the host (`NGINX_PORT` and
`NGINX_BIND` do nothing). Walkthrough: [PRODUCTION.md](PRODUCTION.md#bundled-https-caddy).

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `SERVER_NAME` | **Yes** | — | The public DNS name(s) the certificate is for, space-separated for several (`"example.org www.example.org"`). Must point at this server. Not `_`: Caddy refuses to start with it |
| `ACME_EMAIL` | No | — | Contact address for the certificate account; Let's Encrypt writes there if renewal keeps failing |
| `ACME_CA` | No | Let's Encrypt production | The certificate authority's ACME directory. Test with `https://acme-staging-v02.api.letsencrypt.org/directory` (untrusted certificates, generous limits) and remove the line once it works: production issues only five identical certificates a week |
| `CADDY_TLS` | No | `acme` | `acme` gets a public certificate as above. `internal` issues one from Caddy's own CA, for a machine without a public DNS name; browsers warn until its root (in the `caddy_data` volume) is trusted |
| `CADDY_HSTS_MAX_AGE` | No | `31536000` | Seconds for the `Strict-Transport-Security` header Caddy sends. Browsers ignore it on untrusted (staging, internal) certificates |
| `CADDY_CPU_LIMIT` | No | `0.25` | CPU cap of the Caddy container |
| `CADDY_MEMORY_LIMIT` | No | `128M` | Memory cap of the Caddy container |

The overlay also defaults `OMEKA_SESSION_COOKIE_SECURE` to `true`; a value set
in `.env` still wins, so remove an old `OMEKA_SESSION_COOKIE_SECURE=false`.
Certificates live in the `caddy_data` volume, which `scripts/backup.sh` saves
and `scripts/restore.sh` puts back.

## Web analytics (`compose.analytics.yml`)

Only with the overlay in `COMPOSE_FILE` (after `compose.secrets.yml`, before
`compose.tls.yml` or a deployment overlay).

| Setting | Required | Default | What it does |
|---|---|---|---|
| `MATOMO_DB_PASSWORD` | Yes | — | Password of Matomo's own MySQL database. Stays in `.env` even with `compose.secrets.yml` |
| `MATOMO_SITE_ID` | No | `1` | The ID of this site in Matomo, written into the tracker on every page |
| `MATOMO_MEMORY_LIMIT` / `MATOMO_CPU_LIMIT` | No | `512M` / `0.5` | Caps for Matomo's PHP-FPM |
| `MATOMO_PHP_MEMORY_LIMIT` | No | `256M` | PHP `memory_limit` per worker (four at most) |
| `MATOMO_DB_MEMORY_LIMIT` / `MATOMO_DB_CPU_LIMIT` | No | `512M` / `0.5` | Caps for Matomo's MySQL |
| `MATOMO_DB_BUFFER_POOL` | No | `64M` | InnoDB buffer pool of Matomo's MySQL |

Everything else (privacy options, users, sites, geolocation) is set in Matomo's
own interface; see [ANALYTICS.md](ANALYTICS.md).

## Modules, themes, and extras

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `ENABLE_IIIF` | No | `false` | **rebuild** — installs IiifServer, ImageServer, and Mirador for IIIF image viewing |
| `EXTRA_MODULES` | No | — | **rebuild** — modules as a comma-separated list. The `_docker/extra-modules.txt` file is easier to review, so prefer that |
| `EXTRA_THEMES` | No | — | **rebuild** — same, for themes |
| `EXTRA_MODULES_FILE` | No | `_docker/empty-modules.txt` | **rebuild** — points at a second module list. This is how a deployment folder adds its own modules |
| `EXTRA_THEMES_FILE` | No | `_docker/empty-themes.txt` | **rebuild** — the same, for themes |
| `OMEKA_ASSET_REFRESH` | No | `stable` | **rebuild** — forces modules to be downloaded again. `rebuild-code.sh --refresh` sets it for you; you shouldn't need it by hand |
| `OS_PACKAGE_REFRESH` | No | `stable` | **rebuild** — any new value makes the next build install the latest security updates of the images' operating systems. `rebuild-code.sh` sets it to the date; leave it out of `.env` |

## Search (optional)

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `TYPESENSE_API_KEY` | No | — | Shared secret between the search engine and the search module. Required once search is switched on |
| `TYPESENSE_HOST` | No | `typesense` | Where the site finds the search engine |
| `TYPESENSE_PORT` | No | `8108` | Its port |
| `TYPESENSE_PROTOCOL` | No | `http` | Plain HTTP is correct here — the traffic never leaves the machine |

Search adds little risk:

- **Not reachable from outside.** The search engine opens no port to the
  internet or even to the server itself. Only the site can talk to it.
- **A key is required.** Starting it without `TYPESENSE_API_KEY` makes it exit
  immediately rather than run unprotected.
- **Locked down like everything else**: no special privileges, a read-only
  filesystem, browser access disabled, and capped at half a CPU and 512 MB.
- **Nothing irreplaceable.** The index can always be rebuilt from the database.

## Performance

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `PHP_PM_MAX_CHILDREN` | No | `5` | How many requests the site handles at once. Five fits the memory this container is given; raise both together if you have a bigger server |
| `PHP_PM_START_SERVERS` | No | `2` | How many workers start up immediately |
| `PHP_PM_MIN_SPARE_SERVERS` | No | `1` | Keep at least this many idle and ready |
| `PHP_PM_MAX_SPARE_SERVERS` | No | `3` | Shut down idle workers above this many |
| `PHP_PM_MAX_REQUESTS` | No | `500` | Restart a worker after this many requests, so slow memory leaks can't build up |
| `DB_BUFFER_POOL` | No | `512M` | MySQL's main cache. About half of `DB_MEMORY_LIMIT`; see [DB_TUNING.md](DB_TUNING.md) |
| `DB_PERFORMANCE_SCHEMA` | No | `OFF` | `ON` collects detailed statistics about queries, for about 240 MB more memory; see [DB_TUNING.md](DB_TUNING.md#server-settings) |

The five `PHP_PM_*` settings must be whole numbers greater than zero, or the site refuses to start.
Per-service memory and CPU caps are covered in
[institution setup](INSTITUTION_SETUP.md#resource-limits).

## Adding your own deployment

| Setting | Required | Default | What it does |
|---------|----------|---------|--------------|
| `COMPOSE_FILE` | No | — | Switches on overlays and deployment folders, e.g. `docker-compose.yml:compose.amira.yml`. Once set, every `docker compose` command includes it automatically. The order matters: see [overlay order](INSTITUTION_SETUP.md#overlay-order) |
| `OMEKA_IMAGE_TAG` | With `compose.images.yml` | — | The release whose prebuilt images to run, such as `v2.16.0`; the one you checked out. `OMEKA_IMAGE_REGISTRY` points at another registry |
| `COMPOSE_PROFILES` | No | — | Switches on optional services, e.g. `search` |
| `SECRETS_DIR` | With `compose.secrets.yml` | — | The directory holding the secret files (e.g. `./secrets`). See [file-based secrets](#file-based-secrets-optional) |
| `AMIRA_MCP_VERSION` | No | see `compose.amira.yml` | AMIRA only: which release of the MCP server to run. Set it with `deploy/amira/update-amira-mcp.sh` |
| `AMIRA_MCP_CURATOR_VERSION` | With the `curator` profile | — | AMIRA only: the amira-mcp-server ref the curator endpoint is built from: a commit SHA, branch or release tag. No default: it has to name v1.36.0 or later, the first release with curator mode and `AMIRA_API_BASE` support; an older one would serve public data at `/curator/mcp` with no token. See [the curator endpoint](../deploy/amira/README.md#curator-mcp-endpoint) |
| `AMIRA_CURATOR_UID`, `AMIRA_CURATOR_GID` | With the `curator` profile | `1000` | AMIRA only: the user the curator endpoint runs as. Set them to the owner of the secrets directory so its files can stay readable by that user alone |
| `AMIRA_MCP_MEMORY_LIMIT`, `AMIRA_MCP_HEAP_MB` | No | `512M`, `384` | AMIRA only: memory ceiling of the public MCP server and its JavaScript heap cap in MB. Keep the heap about 128M below the ceiling; raise both together |
| `AMIRA_CURATOR_MEMORY_LIMIT`, `AMIRA_CURATOR_HEAP_MB` | No | `768M`, `448` | AMIRA only: the same for the curator endpoint. Heap plus its 256M cache must stay under the ceiling |
| `AMIRA_CURATOR_SECRETS_DIR` | No | `./deploy/amira/curator-secrets` | AMIRA only: the gitignored directory holding the curator endpoint's Omeka key and token hashes |

## File-based secrets (optional)

By default the four credentials — `MYSQL_PASSWORD`, `OMEKA_SECRET_KEY`,
`TYPESENSE_API_KEY` and `OMEKA_ADMIN_PASSWORD` — sit in `.env` and travel to
the containers as environment variables, so `docker compose config` and
`docker inspect` print them. The `compose.secrets.yml` overlay reads them from
one file each instead, mounted read-only at `/run/secrets/<name>` into only the
services that use them.

What it does and does not hide:

- **Gone from** `.env`, `docker compose config` and `docker inspect` of every
  container.
- **`MYSQL_PASSWORD`** is never in php-fpm's environment (in either mode — the
  entrypoint writes it to a private, in-memory `database.ini` and drops it).
  The db container's own scripts read it from the file.
- **Still in a process environment:** Omeka and the search module read
  `OMEKA_SECRET_KEY` and `TYPESENSE_API_KEY` with `getenv()`, so the php
  entrypoint exports them to php-fpm, and Typesense reads its key from its
  environment. Anyone who can read `/proc/<pid>/environ` inside those
  containers, or run `docker exec`, can still see them — as before.
- **Command lines:** the admin password is passed to `omeka-s-cli core:install`
  on first install, and backup/restore pass the
  database password to `mysql -p…` inside the db container, both as before.

### Setting it up

```bash
install -d -m 0700 secrets
( umask 022
  printf '%s' 'a-long-random-database-password' > secrets/mysql_password
  openssl rand -base64 32 | tr -d '\n'        > secrets/omeka_secret_key
  : > secrets/typesense_api_key        # empty: search not configured
  : > secrets/omeka_admin_password     # empty: a password is generated at install
)
```

Then in `.env`, set `COMPOSE_FILE=docker-compose.yml:compose.secrets.yml` and
`SECRETS_DIR=./secrets`, and delete the four variables. All four files must
exist — Compose cannot make a secret optional — but an empty file means
"unset", like an empty variable. The php container refuses to start while one
of the four is still set in `.env`, so nothing is silently ignored.

**Modes:** the directory `0700` and owned by you; the files `0644`. The
containers read the files as different users (MySQL as uid 999, PHP as 33,
Typesense as 10002), and Docker mounts them with their host owner and mode, so
they must be world-readable — the `0700` directory is what keeps other users
on the host out. A `0600` file makes the containers fail at start, naming it.

**Order** in `COMPOSE_FILE`: `docker-compose.yml`, then `compose.immutable.yml`
if you use it, then `compose.secrets.yml`, then deployment overlays such as
`compose.amira.yml`.

### Switching an existing installation

The secrets mode needs the php and typesense images built from this version
(their entrypoints read the `*_FILE` variables). The values stay the same, so
the database is not touched.

```bash
bash scripts/backup.sh                       # as always before a change
bash scripts/rebuild-code.sh                 # php/web images with the new entrypoint
docker compose --profile search build typesense   # only if you run search
install -d -m 0700 secrets
( umask 022
  for name in MYSQL_PASSWORD OMEKA_SECRET_KEY TYPESENSE_API_KEY OMEKA_ADMIN_PASSWORD; do
    # Copy each value from the running php container, exactly as it has it
    # (`docker compose config` would print a "$" as "$$"). Nothing is printed.
    docker compose exec -T php sh -c 'printf %s "$(printenv "$1")"' sh "$name" \
      > "secrets/$(tr 'A-Z' 'a-z' <<< "$name")"
  done
)
```

Check the four files (`ls -l secrets/`; `mysql_password` must not be empty),
then edit `.env`: add `compose.secrets.yml` to `COMPOSE_FILE` (create the line
if there is none: `COMPOSE_FILE=docker-compose.yml:compose.secrets.yml`), add
`SECRETS_DIR=./secrets`, delete the four variables, and recreate:

```bash
docker compose config -q && docker compose up -d
```

`up -d` recreates php, db (and typesense) once, a restart of a few seconds to a
minute while php runs its start-up checks; nothing else changes. To go back,
put the variables into `.env` again and remove the two lines.

### Living with it

- **Changing a file**: bind mounts follow the file itself, and editors replace
  it, so recreate the services afterwards:
  `docker compose up -d --force-recreate php db typesense`.
- **Changing the database password**: the file is read when the database is
  first created and at every connection, but changing it does not change the
  password stored in the database. Change the user's password in MySQL first
  (`ALTER USER`), then the file, then recreate db and php.
- **`docker compose exec php …`** sessions get the container's configured
  environment — here the `*_FILE` paths — not what the entrypoint exported to
  php-fpm. A command that needs the Omeka key or the search key loads them
  itself (`scripts/update-extensions.sh` does this for module updates):

  ```bash
  docker compose exec php sh -c 'export OMEKA_SECRET_KEY="$(cat "$OMEKA_SECRET_KEY_FILE")" TYPESENSE_API_KEY="$(cat "$TYPESENSE_API_KEY_FILE")"; exec omeka-s-cli module:list --base-path /var/www/html'
  ```

- **Backups** include the secret files (`secrets/<name>`, mode `0600`) next to
  `.env`; `scripts/restore.sh` puts back any that are missing, with the modes
  above, and keeps existing ones. See [backup and restore](BACKUP_RESTORE.md).

## What's tuned out of the box

You should not need to change any of this, but it is worth knowing what you have.

**PHP**
- 512 MB memory per request, 100 MB uploads (`UPLOAD_MAX_SIZE`), 5-minute limit on long operations
- Up to 10,000 form fields per request, so long item forms are saved whole
- Compiled-code and object caching switched on, so pages don't get re-parsed
- ImageMagick, Ghostscript, and PDF tools available for thumbnails and derivatives

**Database**
- 512 MB kept in memory for frequently used data
- Up to 50 simultaneous connections (the site needs about 10)
- Binary logs off: backups use `mysqldump`, which doesn't need them
- See [DB_TUNING.md](DB_TUNING.md) if you need to change any of it

**Web server**
- Compression for text, CSS, JavaScript, and JSON
- Images, fonts, and scripts cached with revalidation, so updates at stable URLs appear
- Security headers, including control over who may embed your site in a frame
- The login and password-reset pages are limited to 5 requests per minute, slowing
  down password guessing (`NGINX_LOGIN_RATE`)
- Only public files are served — see
  [What the site serves](CUSTOMISING.md#what-the-site-serves)
