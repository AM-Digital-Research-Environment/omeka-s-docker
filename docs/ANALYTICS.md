# Web analytics (Matomo)

`compose.analytics.yml` adds a self-hosted [Matomo](https://matomo.org/) at
`/analytics/` on your Omeka site: page views, visits and unique visitors,
bounce rate, time on site, entry and exit pages, referrers and search engines,
countries, browsers and devices, file downloads and outbound links. The tracker
sets no cookies, visitors' addresses are anonymized before anything is stored,
and nothing is sent to a third party. It needs no extra DNS name or
certificate. It is off unless you list the overlay.

## How it fits together

```
visitor ──▶ proxy (host nginx or Caddy) ──▶ web (nginx) ──┬─▶ php (Omeka)
                                                          │      ▲ </head> gets the tracker
                                                          ├─▶ /analytics/*.js, *.css, images ─▶ matomo_static volume
                                                          └─▶ /analytics/ index.php, matomo.php ─▶ matomo (PHP-FPM)
                                                                                                    └▶ matomo-db (MySQL)
```

- **The tracker** is inserted by nginx into every public HTML page Omeka sends,
  just before `</head>`: Matomo's standard snippet with cookies and browser
  feature detection disabled (see [Consent](#consent)).
  Nothing to install in Omeka, and it works with any theme. The admin
  interface, the login, logout and password pages, and Matomo itself are left
  alone.
- **Everything is first-party.** Browsers load `/analytics/matomo.js` and
  report to `/analytics/matomo.php` on the Omeka site itself.
- **Matomo's code is read-only**, like Omeka's: it is part of the `matomo`
  image, and PHP-FPM runs it from there. nginx runs only three of its scripts
  (`index.php`, `matomo.php`, `piwik.php`) and serves only scripts,
  stylesheets, images and fonts, which the container copies into the
  `matomo_static` volume when it starts. Everything else under `/analytics/`,
  including Matomo's configuration, answers 404.
- **What Matomo writes** (its `config.ini.php` with the database password and
  salt, caches, GeoIP databases) is in the `matomo_data` volume.
- **Its database** is a separate MySQL, built from the same image as Omeka's,
  on an internal network with no route out.

## Setting it up

1. **`.env`**: add the overlay (after `compose.immutable.yml` and
   `compose.secrets.yml`, before `compose.tls.yml` or a deployment overlay)
   and a password for Matomo's database:

   ```bash
   COMPOSE_FILE=docker-compose.yml:compose.analytics.yml
   MATOMO_DB_PASSWORD=<openssl rand -hex 24>
   ```

2. **Start it**: `docker compose up -d --build`.

3. **Run Matomo's installer at once**, at `https://<your site>/analytics/`.
   Until it has run, anyone who reaches that address can run it and choose
   the superuser.
   - *Database set-up* comes prefilled (`matomo-db`, user and database
     `matomo`); keep it.
   - *Superuser*: your login. Matomo's mail is not configured, so note the
     password somewhere safe.
   - *Set up a website*: the public address of the Omeka site, for example
     `https://data.example.org`, and its time zone. The first website gets ID
     1, which is what nginx writes into the tracker (`MATOMO_SITE_ID`).
   - *Congratulations*: keep **Anonymize the last byte(s) of visitors' IPs**
     (Matomo then masks two bytes) and **Set up geolocation** (downloads the
     free DB-IP City Lite database, then monthly).

4. **Check the privacy settings** under **Administration > Privacy >
   Anonymize data**: IP anonymization on, and "also use the anonymized IP
   addresses when enriching visits" on. Under **Users opt-out** you can turn
   on respecting Do Not Track, and copy the opt-out form for the site's
   privacy notice.

5. Open a public page of the Omeka site, then the **Visitors > Visits log**
   in Matomo: the visit appears within seconds.

## What is counted

- Every public HTML page Omeka sends, with its referrer, and file downloads
  and outbound links clicked on those pages.
- Not: `/admin/...`, `/login`, `/logout`, `/forgot-password`,
  `/create-password`, `/maintenance`, `/analytics/`, the API, IIIF
  manifests, media files opened directly, and visitors whose browser blocks
  scripts.
- Known bots and crawlers are excluded by Matomo.
- Curators browsing the public site are counted like everyone else. To leave
  out your own browser, use **Personal > Settings > Exclude your visits using
  a cookie**, or add your institution's network under **Administration >
  Websites > Manage > Excluded IPs**.

## Consent

The tracker stores nothing on visitors' devices (`disableCookies`) and reads
nothing from them beyond what every page request carries
(`disableBrowserFeatureDetection`: no screen resolution, browser plugins or
client hints). Addresses are anonymized before storage and the data stays on
your server. That is the configuration data protection authorities treat as
consent-exempt audience measurement (France's CNIL explicitly; in Germany,
§ 25 TDDDG covers any reading from the device, which is why feature
detection is off). The cost: Matomo's screen-resolution and browser-plugin
reports stay empty, and device models and OS versions are less precise in
Chromium-based browsers; visits, sources, pages, countries, browsers and
device types are unaffected.

What remains for you: a paragraph in the site's privacy notice, with Matomo's
opt-out form (**Administration > Privacy > Users opt-out**), and your data
protection officer's agreement that no consent banner is needed.

## Search engines and SEO

**Acquisition > Search Engines & Keywords** lists the search engines visitors
come from, and **Behaviour > Entry pages** which records they land on. Search
engines no longer pass the search terms, so keywords mostly show as "Keyword
not defined"; for those, use Google Search Console (or Bing Webmaster Tools)
directly. **Acquisition > Websites** shows the referring sites.

## Sharing the statistics

- **Accounts**: **Administration > System > Users** adds colleagues with
  *view* access to the site (or *admin*). Without mail, give them the password
  yourself.
- **Public statistics**: giving the *anonymous* user view access makes the
  reports readable without logging in. Not recommended for the visits log,
  which shows individual (anonymized) visits.
- **Embedding**: **Dashboard > Widgets** gives an iframe for any report, for
  example for an Omeka page. Embedding outside the Omeka site also needs that
  site in `FRAME_ANCESTORS`.

## Reports and archiving

Matomo computes its reports when someone opens them (browser-triggered
archiving), at most every 15 minutes for today's figures. That is enough for a
site with a few thousand visits a day. For more, run the archiver from the
host's cron, hourly, and then turn off browser archiving under
**Administration > System > General settings**:

```bash
5 * * * * cd /path/to/omeka-s-docker && docker compose exec -T matomo ./console core:archive --url=https://data.example.org/analytics/ > /dev/null
```

## Behind a host proxy

Nothing to add: `/analytics/` goes through the same `location /` as the rest
of the site. Matomo sees HTTPS and the visitor's address through nginx, which
trusts the proxy's `X-Forwarded-For` and `X-Forwarded-Proto` when it comes
from `NGINX_TRUSTED_PROXY_CIDR`, as for Omeka. Matomo only answers for the
host names it was installed under; if the site's name changes, add the new
one: `docker compose exec matomo ./console config:set
'General.trusted_hosts[]="new.example.org"'`.

## Resources

Measured idle: Matomo's MySQL about 190 MB (64 MB buffer pool), PHP-FPM about
30 MB, more while a report is computed. Caps: 512 MB each by default
(`MATOMO_MEMORY_LIMIT`, `MATOMO_DB_MEMORY_LIMIT`), see
[CONFIGURATION.md](CONFIGURATION.md#web-analytics-composeanalyticsyml). The
database grows with visits: a few hundred MB for several years at a few
thousand visits a day. **Administration > Privacy > Anonymize data > Delete
old raw data** keeps it in check while keeping the reports.

## Backups

`scripts/backup.sh` saves `matomo_db.sql` (a live `mysqldump
--single-transaction`, like Omeka's) and `matomo_data.tar.gz` (Matomo's
configuration, without caches and GeoIP databases); `scripts/restore.sh` puts
both back before Matomo starts, when the overlay is active. After a restore on
a new host, Matomo downloads the GeoIP database again at its next monthly run;
to do it now: `docker compose exec matomo ./console
core:run-scheduled-tasks --force "Piwik\Plugins\GeoIp2\GeoIP2AutoUpdater.update"`.

## Updating

Dependabot proposes new Matomo releases (the `FROM` line of
`_docker/analytics/Dockerfile`). To apply one:

```bash
docker compose build matomo
docker compose up -d matomo
docker compose exec matomo ./console core:update --yes
```

Matomo's own one-click update and plugin installation from its Marketplace are
switched off: the code is read-only. Core plugins can still be switched on and
off. Plugins that extend the tracker script (some paid ones) need a writable
`matomo.js` and are not supported.

## With compose.secrets.yml

`MATOMO_DB_PASSWORD` stays in `.env`: the secrets overlay covers Omeka's four
credentials. Matomo keeps a copy in its `config.ini.php` either way.

## Switching it off

Remove `compose.analytics.yml` from `COMPOSE_FILE` and run `docker compose up
-d --remove-orphans`. The tracker disappears from the pages at once. The
`matomo_*` volumes stay until you remove them (`docker volume rm`), so
switching it back on keeps the statistics.

## Why it is built this way

The question was how to get usage statistics for an Omeka site without tying
the template to one deployment, with the dashboard under a path of the site
rather than a new host name.

**Which analytics software**

| Option | Verdict |
|--------|---------|
| Matomo | **Chosen.** Runs under a path (`/analytics/`), PHP and MySQL like Omeka, so nothing new to operate; full reports (sources, search engines, downloads, bounce rate, countries). Configured without cookies and with anonymized addresses. Open source (GPL) |
| Plausible CE | Simpler interface, but its dashboard calls `/api/...`, `/login` and `/live` at the root of its host, which belong to Omeka here: it needs its own DNS name and certificate. Also two databases (PostgreSQL and ClickHouse), about 500 MB |
| Umami | Sub-path only by rebuilding its image; fewer reports (no automatic file downloads) |
| Server-log analysis (GoAccess) | No script at all, but cannot tell bounce rate or visit duration, and counts bots and crawlers that a browser-side counter never sees |

**How the tracker gets into the pages**

| Option | Verdict |
|--------|---------|
| nginx inserts it (`sub_filter`) | **Chosen.** Part of the overlay, so switching it on is all it takes; any theme, any module set, any Omeka site. Excludes admin and login pages by path |
| A setting in an SEO module (for AMIRA: DRE-SEO) | Would tie the template's feature to one module |
| A new Omeka "Analytics" module | Another module to install, configure per site and keep current, for one `<script>` tag. Worth it later only to show a figure on Omeka's admin dashboard (through Matomo's API) |
| Editing the theme | Lost on every theme update; one change per theme |

Check with your institution's data protection officer before going live:
cookieless tracking with anonymized addresses is designed to need no consent
banner, but the decision is theirs, and a line in the site's privacy notice
(with Matomo's opt-out form) is good practice either way.
