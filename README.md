# Omeka S Docker Template

[![CI](https://github.com/AM-Digital-Research-Environment/omeka-s-docker/actions/workflows/ci.yml/badge.svg)](https://github.com/AM-Digital-Research-Environment/omeka-s-docker/actions/workflows/ci.yml)
[![Security](https://github.com/AM-Digital-Research-Environment/omeka-s-docker/actions/workflows/security.yml/badge.svg)](https://github.com/AM-Digital-Research-Environment/omeka-s-docker/actions/workflows/security.yml)

A ready-to-run Docker setup for hosting an Omeka S digital archive. It installs
itself, is hardened for public use, and can be rebuilt identically at any time.

Built for [AMIRA](https://data.africamultiple.uni-bayreuth.de/), the
research-data platform of the Africa Multiple Cluster of Excellence, and kept
general enough for anyone else to run their own instance from it.

- **Installs itself**: Omeka S and a useful set of modules are set up on the
  first start, admin account included if you want
- **Managed from the browser**: install, update, and remove modules and themes
  from the admin panel with the bundled Easy Admin module — no terminal needed
- **Omeka itself can't change underneath you**: the core is fixed in the image,
  so upgrades are deliberate and rolling one back is easy
- **Hardened and tuned by default**: PHP runs as an unprivileged user, every
  service gives up the system privileges it doesn't need, the database is never
  exposed, only public files are served, and PHP, MySQL, and nginx come sized
  for an Omeka workload
- **Backups and restores in one command**, including moving to a new server
- **Extendable without forking**: your own modules, services, and vocabularies
  layer on top in a separate folder

## Quick start

You need a Linux server (or any machine) with Docker and Docker Compose 2.24.4 or
newer (`docker compose version`), and roughly 4 GB of RAM for a comfortable small-to-medium site.

### Option A: One command, on a fresh Linux server

On a blank Ubuntu, Debian, Fedora, Rocky, or Alma server, this installs Docker,
downloads the latest release of this template, offers to set up HTTPS with Caddy,
and starts the site:

```bash
curl -fsSL https://raw.githubusercontent.com/AM-Digital-Research-Environment/am-omeka-s-docker-bootstrap/main/setup.sh | bash
```

It asks a few questions and prints your site's address and admin login at the
end. See [am-omeka-s-docker-bootstrap](https://github.com/AM-Digital-Research-Environment/am-omeka-s-docker-bootstrap)
for the options. Running a script straight from the internet deserves a moment's
thought: if you'd rather read it first, download it, look it over, then run it.

### Option B: By hand

```bash
git clone https://github.com/AM-Digital-Research-Environment/omeka-s-docker.git my-omeka-site
cd my-omeka-site

cp .env.example .env
openssl rand -hex 24   # a good password
nano .env              # paste it after MYSQL_PASSWORD= — the only required setting

docker compose up -d --build
docker compose logs -f php    # watch it install; Ctrl-C stops watching
```

The first build takes several minutes. When `docker compose ps` shows everything
as "healthy", visit `http://localhost` on the same machine. Nobody else can
reach the site yet: that is a setting, and [Going public](#going-public) shows
the safe way. If port 80 is already taken on your machine, set `NGINX_PORT=8080`
in `.env` and visit `http://localhost:8080` instead.

If you set `OMEKA_ADMIN_EMAIL`, `OMEKA_ADMIN_USERNAME`, and
`OMEKA_ADMIN_PASSWORD` in `.env`, your admin account already exists — just log
in. Otherwise the first start creates `admin@example.com` with a random
password and prints it once in the log: run `docker compose logs php`, look for
"Generated admin password", sign in, and change the e-mail and password.

To skip the build, on amd64 or arm64, use the images published with each
release: see [compose.images.yml](compose.images.yml).

So that new users get their activation e-mail and password resets work, give the
site a mail server: `OMEKA_SMTP_HOST` in
[docs/CONFIGURATION.md](docs/CONFIGURATION.md#outgoing-e-mail).

For a public site, put HTTPS in front of it next: see
[Going public](#going-public). Moving an existing Omeka S site into this
stack? See [docs/MIGRATING.md](docs/MIGRATING.md).

**Windows and macOS:** run it with Docker Desktop. On Windows, clone and run
everything inside a WSL2 Linux distribution (not from PowerShell or a Windows
folder): the helper scripts in `scripts/` are bash and assume a Linux shell
and file system. `docker compose` itself works the same everywhere.

## How this template works

It differs from a normal Omeka S install in one way, and that decides how things
are updated:

**Omeka itself is part of the image.** Omeka's code, its libraries, and its
configuration are installed when the image is built, and nothing can change them
while the site runs — not you, and not anyone who breaks in. Moving to a new
Omeka version is a deliberate rebuild with `bash scripts/update-omeka.sh`, and
undoing a bad upgrade is just going back to the previous image.

**Modules and themes belong to the running site.** The lists in `_docker/` fill
the module and theme folders the first time a site starts. After that you add,
update, and remove them from the admin panel exactly as the Omeka handbook
describes — no terminal, no rebuild, no downtime. If you'd rather nothing in the
code folder were ever writable, you can
[lock modules and themes down](docs/IMMUTABLE_CODE.md#locking-modules-and-themes-down).

**Your data lives outside the image**, so a rebuild or upgrade leaves it alone:

| Storage | What's in it | Backed up? |
|---------|--------------|------------|
| `mysql_data` | The database — items, users, settings, everything | Yes |
| `omeka_media` | Uploaded files and their thumbnails | Yes |
| `omeka_modules`, `omeka_themes` | Modules and themes | Yes |
| `omeka_logs` | Omeka's log files | Yes |
| `php_sessions` | PHP's own session files. Omeka's logins are in the database | No |
| `omeka_tmp`, `nginx_cache` | Uploads in progress and other scratch files | No |
| `typesense_data` | The optional search index | No — rebuilt from Omeka |
| `caddy_data` | HTTPS certificates, only with the [bundled HTTPS](#going-public) | Yes |
| `matomo_db_data`, `matomo_data` | Visitor statistics and their settings, only with [web analytics](docs/ANALYTICS.md) | Yes |
| `matomo_static` | Matomo's scripts and images, copied from its image | No |

Your `.env` and your copy of `local.config.php` are ordinary files in this
folder, and the backup script copies them too.

The site runs as a few small services: **web** (nginx 1.30), **php** (PHP 8.5,
running Omeka), **db** (MySQL 9.7), and optionally **typesense** for search.
Only `web` is reachable, and by default only from the machine itself, expecting
an HTTPS proxy in front (or the bundled one, see [Going public](#going-public)).
More detail in
[docs/IMMUTABLE_CODE.md](docs/IMMUTABLE_CODE.md).

## Modules and themes

These modules come with every site. Switch them on in the admin interface under
**Modules**:

| Module | What it's for |
|--------|---------------|
| **ActivityLog** | Keeps a record of who changed what |
| **Common** | Shared code that several of the modules below need |
| **Cron** | Runs scheduled background jobs |
| **CustomVocab** | Define your own controlled vocabularies |
| **EasyAdmin** | Install and update modules and themes; extra admin tools |
| **FileSideload** | Import files placed on the server, instead of uploading one by one |
| **Hierarchy** | Arrange items and item sets in a tree |
| **ItemCarouselBlock** | A carousel of items for site pages |
| **Log** | Writes module and job messages to a readable log |
| **NumericDataTypes** | Proper number and date fields, so ranges and sorting work |

**Switch them on in this order**, because some depend on others: Common and Log,
then Cron, then EasyAdmin, then everything else.

Omeka's `freedom` and `lively` themes are included too.

**To add more**, use Easy Admin: it lists what is available, installs it, and
tells you when an update exists. Or from the command line:

```bash
docker compose exec php omeka-s-cli module:download CSVImport
docker compose exec php omeka-s-cli module:install CSVImport
```

What you add stays installed through restarts, rebuilds, and Omeka upgrades,
and the backup script saves it. To decide what a *fresh* build starts with —
module lists, pinned versions, in-house code, custom vocabularies — see
[docs/CUSTOMISING.md](docs/CUSTOMISING.md).

## Keeping it up to date

**Modules and themes**: from Easy Admin, which flags updates. Or from the command
line:

```bash
docker compose exec php omeka-s-cli module:update Cron   # fetch the newer code
docker compose exec php omeka-s-cli module:upgrade Cron  # then apply its database changes
```

`module:upgrade` changes the database, so back up first. To update everything in
the module and theme lists at once:

```bash
bash scripts/update-extensions.sh --dry-run   # see what would change
bash scripts/update-extensions.sh             # back up, update, apply database changes
```

This updates the running site in place: no rebuild, no restart.

**Omeka S itself**:

```bash
bash scripts/update-omeka.sh --dry-run   # see what would change
bash scripts/update-omeka.sh             # newest release, or name one: 4.3.0
```

The script backs up first, records the new version in `.env`, and rebuilds. If
the build fails it puts your old `.env` back and leaves the running site alone.
You then confirm Omeka's database upgrade in the admin interface.

**Everything underneath** — PHP, the web server, the database, and search, HTTPS
or statistics if you use them:

```bash
bash scripts/backup.sh
bash scripts/rebuild-code.sh --all
```

This rebuilds every image your site uses with the current security updates of
its operating system. The database restarts, so the site is away for about a
minute. Do it once a month, and after each `git pull`. `docker compose pull` does
not do this: the images are built on your server.

**Knowing when to update**: the repository watches this for you.

- **Dependabot** opens one weekly pull request for newer images (PHP, nginx,
  MySQL, Typesense, Oxigraph, Caddy, Matomo) and one for GitHub Actions.
- **Security** ([security.yml](.github/workflows/security.yml)) scans every
  image the stacks run with Trivy, on each push and pull request and weekly.
  It covers OS packages and the PHP libraries bundled in Omeka and its modules,
  and also checks the repository for committed secrets and the workflows with
  zizmor. Findings appear under **Security → Code scanning** and on pull
  requests; the weekly run opens an issue when a fixable high or critical
  vulnerability exists.
- **Untracked pins** ([untracked-pins.yml](.github/workflows/untracked-pins.yml))
  opens an issue when Omeka S, omeka-s-cli, APCu or a pinned module or theme
  release falls behind, since Dependabot cannot see those. On the AMIRA
  overlay, the [AMIRA MCP release check](.github/workflows/amira-mcp-release.yml)
  does the same for the MCP server release.

These issues and Dependabot PRs are assigned to the maintainer so they send a
notification. In a fork, set the `ISSUE_ASSIGNEE` repository variable and edit
the `assignees` in [dependabot.yml](.github/dependabot.yml). Repository
settings to turn on (Settings → Advanced Security): Dependabot alerts,
Dependabot security updates, secret scanning with push protection; code
scanning needs no setup beyond these workflows.

## Backups

```bash
bash scripts/backup.sh                 # back up everything to backups/<date>/
bash scripts/backup.sh --keep 7        # ...and keep only the 7 newest
bash scripts/restore.sh backups/20260330-120000   # restore, here or on a new server
```

On a public site, also schedule `bash scripts/maintenance.sh` daily: it clears
old visitor sessions from the database and rotates Omeka's log.

The site stays up during a backup. Every backup is a **full** copy, so give
`--keep` a number in your scheduled backup rather than deleting old directories
by hand. A backup contains your `.env` and its passwords, so **encrypt it before
storing it anywhere else**. [docs/BACKUP_RESTORE.md](docs/BACKUP_RESTORE.md)
covers restores, moving servers, and a retention schedule.

## Optional extras

**IIIF image viewing** (IiifServer, ImageServer, Mirador). On a new site, set
`ENABLE_IIIF=true` in `.env` before the first build. On a running site, install
the three from Easy Admin, or:

```bash
for m in IiifServer ImageServer Mirador; do
  docker compose exec php omeka-s-cli module:download "$m"
done
```

Set `ENABLE_IIIF=true` anyway, so a rebuild from scratch matches. Switch them on
in this order: Common, IiifServer, ImageServer, Mirador.

**Faster search** with [Typesense](https://typesense.org/), driven by a search
module such as [DRESearch](https://github.com/AM-Digital-Research-Environment/DRESearch)
(written for AMIRA, usable anywhere). Off by default; nothing else depends on it.

1. Put a long random key in `.env`, e.g. from `openssl rand -hex 24`:
   `TYPESENSE_API_KEY=...`
2. Add `COMPOSE_PROFILES=search` to `.env` and run `docker compose up -d`.
3. Install the module from its
   [latest release](https://github.com/AM-Digital-Research-Environment/DRESearch/releases)
   with `omeka-s-cli module:download <release-zip-url>` and `module:install
   DRESearch`. It picks up the connection settings automatically.

**Visitor statistics** with a self-hosted [Matomo](https://matomo.org/) at
`/analytics/` on your site (`compose.analytics.yml`): page views, visits,
bounce rate, referrers and search engines, countries, file downloads. No
cookies, anonymized addresses and nothing sent to a third party; nginx adds the
tracker to every public page, so Omeka needs no module. About 250 MB of memory,
no extra DNS name. Off by default; see [docs/ANALYTICS.md](docs/ANALYTICS.md).

**Bulk file imports**: copy the files into `sideload/`, switch on FileSideload,
set its directory to `/var/www/html/sideload` under **Modules > FileSideload >
Configure**, and import from the admin interface as normal.

**Overlays** are optional Compose files switched on with one `COMPOSE_FILE`
line in `.env`, in this order: `compose.immutable.yml` (modules and themes
locked into the image), `compose.secrets.yml` (credentials in files instead of
`.env`), `compose.analytics.yml` (visitor statistics), then your own deployment
overlay or `compose.tls.yml` (bundled HTTPS, below). See [the overlay order](docs/INSTITUTION_SETUP.md#overlay-order).

Every setting is listed in [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Going public

The site speaks plain HTTP and, by default, answers only on the machine itself.

**HTTPS in one step.** On a server with a public DNS name pointing at it and
ports 80 and 443 free, add three lines to `.env` and run `docker compose up -d`:

```bash
COMPOSE_FILE=docker-compose.yml:compose.tls.yml
SERVER_NAME=omeka.example.org
ACME_EMAIL=admin@example.org   # optional
```

A bundled Caddy container then obtains and renews a Let's Encrypt certificate,
redirects HTTP to HTTPS and marks the login cookie Secure. Walkthrough, testing
without hitting rate limits, and where the certificates live:
[Bundled HTTPS](docs/PRODUCTION.md#bundled-https-caddy).

With existing institutional certificates, several sites on one server, or a
proxy you already run, use a host proxy instead:
[docs/PRODUCTION.md](docs/PRODUCTION.md) covers host nginx, Caddy and Traefik,
the firewall, certificates, and what the template already hardens for you.
Behind your own proxy, set `OMEKA_SESSION_COOKIE_SECURE=true` once HTTPS works
(see [HTTPS settings](docs/PRODUCTION.md#https-settings-in-env)).

Three things are left to you: keep `.env` out of Git (it already is ignored),
remove the three `OMEKA_ADMIN_*` values from `.env` once the first account
exists (the site warns at every start until you do), and treat access to
Docker on the server as root access.

## Troubleshooting

### A service won't start

```bash
docker compose ps                  # which one is unhealthy?
docker compose logs php            # and why
```

The `php` service can take up to two minutes on a first start while it installs
Omeka, its modules, and the vocabularies. Watch the log rather than the status.

### I added a module to a list but it never appeared

The lists in `_docker/` fill the module folder only the *first* time a site
starts. On a running site, install it from Easy Admin or with `omeka-s-cli`
(see [Modules and themes](#modules-and-themes)), or run
`bash scripts/update-extensions.sh` to apply pinned lines. On a site using
`compose.immutable.yml` it works the other way round: there the lists are the
only source, and a rebuild is how you apply an edit.

### My theme or module looks unstyled

Its stylesheets are probably not in an `asset/` folder, the only part of a module
or theme the web server serves. See
[What the site serves](docs/CUSTOMISING.md#what-the-site-serves).

### The search service exits immediately

It says `API key is not specified`. Set `TYPESENSE_API_KEY` in `.env` and start
again. It refuses to run unprotected, on purpose.

### Database connection problems

```bash
docker compose exec db mysql -u omeka -p -e "SELECT 1"
```

If that works but the site doesn't, check that `MYSQL_USER`, `MYSQL_DATABASE`,
and `MYSQL_PASSWORD` in `.env` match what the database was first created with.
Changing them later does not rename an existing database or user.

### "Existing Omeka database detected, but the media volume carries no layout marker"

The database says a site is installed, but the media storage is empty or is not
the one holding that site's files, so the container refuses to serve a site
whose media had silently vanished. Check that `omeka_media` appears in
`docker compose config` and still holds your files. If the data really is gone,
restore it with `bash scripts/restore.sh <backup-directory>`.

### File permission problems

```bash
docker compose exec php id
docker compose exec php ls -ld /var/www/html/files
docker compose exec php chmod -R u=rwX,go=rX /var/www/html/files
```

New installations get this right by themselves. If an older set of files has the
wrong owner, back it up and fix the ownership during a maintenance window — the
running container is deliberately not allowed to change file ownership.

### Clearing caches

```bash
docker compose up -d --force-recreate php web
```

## Documentation

| Guide | What's in it |
|-------|--------------|
| [COMMANDS.md](docs/COMMANDS.md) | Everyday commands: logs, restarts, shells, rebuilds |
| [CONFIGURATION.md](docs/CONFIGURATION.md) | Every `.env` setting, and what's tuned out of the box |
| [CUSTOMISING.md](docs/CUSTOMISING.md) | Module and theme lists, in-house code, vocabularies, deployment overlays |
| [PRODUCTION.md](docs/PRODUCTION.md) | HTTPS (bundled or host proxy), firewall, certificates, server hardening |
| [MIGRATING.md](docs/MIGRATING.md) | Moving an existing Omeka S site into this stack |
| [BACKUP_RESTORE.md](docs/BACKUP_RESTORE.md) | Backups, restores, moving to another server |
| [OMEKA_CLI.md](docs/OMEKA_CLI.md) | Users, vocabularies, and settings from the command line |
| [IMMUTABLE_CODE.md](docs/IMMUTABLE_CODE.md) | How code and data are stored; locking modules and themes down |
| [INSTITUTION_SETUP.md](docs/INSTITUTION_SETUP.md) | Running this template at another institution |
| [DB_TUNING.md](docs/DB_TUNING.md) | What each database setting does |
| [deploy/amira/](deploy/amira/README.md) | A complete real-world deployment to copy |

For Omeka S itself, see the [Omeka S user manual](https://omeka.org/s/docs/user-manual/).

## License

MIT — see [LICENSE](LICENSE).
