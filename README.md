<h1 align="center">
    <a href="https://dreamfactory.com/"><img src="https://raw.githubusercontent.com/dreamfactorysoftware/dreamfactory/master/readme/vertical-logo-fullcolor.png" alt="DreamFactory" width="250" /></a>
</h1>

<p align="center">
    Docker container for DreamFactory 7.x using Ubuntu 24.04, PHP 8.5 and NGINX.
</p>

<p align="center">
    <a href="http://guide.dreamfactory.com/">Get Started Guide</a> ∙ <a href="https://genie.dreamfactory.com">Try Online</a> ∙ <a href="https://github.com/dreamfactorysoftware/dreamfactory/blob/master/CONTRIBUTING.md">Contribute</a> ∙ <a href="http://community.dreamfactory.com/">Community Support</a> ∙ <a href="https://wiki.dreamfactory.com">Docs</a>
</p>

<p align="center">
    <img alt="GitHub" src="https://img.shields.io/github/license/dreamfactorysoftware/dreamfactory.svg?style=plastic">
    <img alt="Docker Pulls" src="https://img.shields.io/docker/pulls/dreamfactorysoftware/df-docker.svg?style=plastic">
    <img alt="GitHub Release Date" src="https://img.shields.io/github/release-date/dreamfactorysoftware/dreamfactory.svg?style=plastic">
</p>

<p align="center">
    <a href="https://twitter.com/dfsoftwareinc?lang=en"><img alt="Twitter Follow" src="https://img.shields.io/twitter/follow/dfsoftwareinc.svg?style=social"></a>
</p>

## Table of Contents

* <a href="#prerequisites">Prerequisites</a>
* <a href="#installation">Installation</a>
* <a href="#environment">Environment Variables</a>
* <a href="#licensed">DreamFactory Licensed Edition</a>
* <a href="#persistent">Persisting Data</a>
* <a href="#signin-limits">Sign-in Request Limits</a>
* <a href="#statistics">Request Statistics</a>
* <a href="#testing">Testing Data</a>
* <a href="#documentation">Documentation</a>
* <a href="#commercial">Commercial Licenses</a>
* <a href="#feedback">Feedback</a>

<a name="prerequisites"></a>

## Prerequisites

### Install Docker
- See: [https://docs.docker.com/installation](https://docs.docker.com/installation)

### Install Docker Compose
- See [https://docs.docker.com/compose/install](https://docs.docker.com/compose/install)

<a name="installation"></a>
## Installing the DreamFactory Docker Container
The easiest way to configure the DreamFactory application is to use docker-compose. This will automatically spin up 4 containers, the DreamFactory application, MySQL container for the system database, Redis container for caching, and a <a href="#testing">Postgres database</a> with over 100k records preconfigured for testing.

### 1) Clone the df-docker repo
`cd ~/repos` (or wherever you want the clone of the repo to be)
`git clone https://github.com/dreamfactorysoftware/df-docker.git`
`cd df-docker`

### 2) Edit `docker-compose.yml` (optional)

If TLS is terminated in front of the container (reverse proxy, load balancer, or CDN), uncomment `HTTPS_HEADER: "on"` in the `web` service environment so DreamFactory generates `https://` URLs — without it, OAuth discovery metadata and other absolute URLs come out as `http://`. The quotes are required, since a bare `on` is parsed as a YAML boolean.

### 3) Build images
`docker compose build`

### 4) Start containers
`docker compose up -d`

    NOTE: volume df-storage:/opt/dreamfactory/storage is created to store all file based (apps, logs etc.) data from DreamFactory.
    This basically stores all data written by DreamFactory (at /opt/dreamfactory/storage location) in the df-storage volume. This
    way if you delete your DreamFactory container your data will persist as long as you don't delete the df-storage volume.

    to stop and remove all containers you can use the command

        docker compose down

    to stop and remove all containers including volumes use

        docker compose down -v

### 5) Access Admin UI
Go to `127.0.0.1` in your browser. It will take some time upon building, but you will be asked to create your first admin user.

<a name="environment"></a>
## Environment Variables

`docker-entrypoint.sh` copies these container environment variables into `/opt/dreamfactory/.env` on every start (php-fpm and cron do not see the container environment, so `.env` is the single source of truth). Unset variables leave the image defaults in place.

| Variable | Default | Purpose |
|----------|---------|---------|
| `SERVERNAME` | `dreamfactory.app` | nginx `server_name` |
| `HTTPS_HEADER` | `off` | set to `"on"` behind a TLS-terminating proxy so Laravel emits `https://` URLs |
| `DF_NGINX_LOGIN_RATE` | `10r/s` | sign-in and password requests per client address that nginx accepts: per second (`10` or `10r/s`) or per minute (`600r/m`). `0` or `off` turns the rate limit off. See [Sign-in Request Limits](#signin-limits) |
| `DF_NGINX_LOGIN_BURST` | `20` | requests above that rate accepted at once from one client address; `0` or `off` accepts none |
| `DF_NGINX_LOGIN_CONN` | `10` | sign-in and password requests, and requests with HTTP Basic credentials, from one client address in progress at the same time; `0` or `off` turns this limit off |
| `APP_KEY` | generated on first start | Laravel encryption key. Pin it (see [Persisting System Database Configs](#persistent)) or encrypted service credentials break when the container is re-created |
| `DB_DRIVER` / `DB_CONNECTION` | `sqlite` | system database driver (`mysql`, `pgsql`, `sqlsrv`, `sqlite`) |
| `DB_HOST`, `DB_PORT`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD` | – | system database connection. With `DB_DRIVER=sqlite`, `DB_DATABASE` may be an absolute path (put it under `/opt/dreamfactory/storage/` so it lives in the volume); the file is created if missing |
| `CACHE_DRIVER` | `file` | cache store, written to both `CACHE_DRIVER` (legacy) and `CACHE_STORE` (7.x) |
| `CACHE_HOST`, `CACHE_PORT`, `CACHE_DATABASE`, `CACHE_USERNAME`, `CACHE_PASSWORD`, `CACHE_WEIGHT`, `CACHE_PERSISTENT_ID` | – | cache connection (Redis / Memcached) |
| `REDIS_HOST`, `REDIS_PORT` | – | Redis connection for the `redis` cache/session stores. With `CACHE_DRIVER=redis` and no `REDIS_HOST`, cache locks use the `CACHE_HOST` connection |
| `SESSION_DRIVER` | `file` | Laravel session driver |
| `DF_OUTBOUND_ALLOWED_HOSTS` | – | comma-separated internal hostnames, IP addresses or CIDR ranges that outbound requests to remote URLs may reach, e.g. `erp.internal,10.20.0.0/16` |
| `DF_LOGIN_MAX_ATTEMPTS` | `5` | failed logins allowed per account and client address within the window; `0` turns this limit off |
| `DF_LOGIN_MAX_ATTEMPTS_PER_IP` | `100` | failed logins allowed per client address across all accounts within the window; `0` turns this limit off |
| `DF_LOGIN_DECAY_SECONDS` | `60` | length of the failed login window in seconds, counted from the first failed attempt |
| `DF_LOGIN_TRUSTED_PROXIES` | – | comma-separated addresses or CIDR ranges of the proxies or load balancers in front of DreamFactory, e.g. `10.201.0.10` (see `docker-compose.yml-load-balance`). For requests from them the client address for the login limits is read from `X-Forwarded-For`; otherwise all clients behind the proxy share one address |
| `DF_SCRIPTING_DISABLE` | – | script engines to turn off: `all`, or engine names such as `php`, `nodejs`, `python` (also covers `python3`), separated by commas or spaces; `true` means `all` |
| `DF_APP_ROLE_FALLBACK` | `false` | `true` gives a user with no role for the app in use (and no app default role) the role assigned to them in another app, as in 7.x. Meant for the move to per-app roles; `php artisan df:app-role-report` lists the users who need a role |
| `DF_FILE_ALLOW_APPLICATION_DIRECTORIES` | `false` | `true` allows local file services with a root folder inside the DreamFactory application directory (`/opt/dreamfactory`) other than `storage/` and `public/` |
| `DF_DB_BINARY_URL_FETCH` | `true` | binary database fields take base64-encoded content or an http/https URL whose content is stored. `false` takes base64-encoded content only. URL hosts must have public addresses or be listed in `DF_OUTBOUND_ALLOWED_HOSTS` |
| `DF_DB_BINARY_URL_MAX_SIZE` | `16777216` | largest content read from a URL for a binary field, in bytes |
| `DF_DB_BINARY_URL_TIMEOUT` | `30` | seconds allowed for each request to a URL for a binary field |
| `DF_DB_SCHEMA_SQL_ADMIN_ONLY` | `true` | SQL text in database table and field definitions (`sql` column definitions, default expressions, type clauses, table options, `db_function`) is accepted from system administrators. `false` also accepts it from users whose role allows changes to a service's `_schema` |
| `ADMIN_EMAIL`, `ADMIN_PASSWORD` | – | create the first admin on start (runs `df:setup --force`, so it also works with `APP_ENV=production`). `ADMIN_PASSWORD` must be at least 16 characters |
| `ADMIN_FIRST_NAME`, `ADMIN_LAST_NAME` | – | optional admin name |
| `ADMIN_PHONE` | `not-provided` | optional admin phone (required by `df:setup`, defaulted when omitted) |
| `PACKAGE` | – | path/URL of a `.dfpkg` to import after `df:setup` |
| `LICENSE` | – | tier name under `/opt/dreamfactory/license/<tier>/composer.*` to install at start (needs internet) |
| `DF_LICENSE_KEY` | – | commercial license key |
| `DF_REGISTER_CONTACT` | – | registration contact e-mail |
| `DF_INSTALL` | `Docker` | install type reported to `/status`, `system/environment` and the fresh-instance phone-home. Images built for other channels bake their own value (e.g. `docker_trial`) |
| `DF_TRIAL_TOKEN` | – | **trial image only:** signed trial token from your dashboard at https://portal.dreamfactory.com. No effect on this image |
| `DF_TRIAL_PORTAL_URL`, `DF_IS_TRIAL`, `DF_TRIAL_HEARTBEAT`, `DF_TRIAL_PROXY` | – | **trial image only:** heartbeat target, trial flag, heartbeat on/off, outbound proxy for the heartbeat (e.g. `http://proxy.corp:3128`). Passed through to `.env` when set; no effect on this image |
| `JWT_TTL`, `JWT_REFRESH_TTL`, `ALLOW_FOREVER_SESSIONS` | `1440`, `20160`, `false` | session token lifetime and refresh window in minutes, and forever-refreshable sessions. Written to `DF_JWT_TTL`, `DF_JWT_REFRESH_TTL` and `DF_ALLOW_FOREVER_SESSIONS`, which are also accepted as variable names |
| `APP_LOG_LEVEL` | `warning` | Laravel log level |
| `LOG_TO_STDOUT` | – | also tail `storage/logs/dreamfactory.log` to the container output |
| `EXTERNAL_IP` | – | public IP/hostname for generated URLs |
| `LOGSDB_HOST`, `LOGSDB_PORT`, `LOGSDB_DATABASE`, `LOGSDB_USERNAME`, `LOGSDB_PASSWORD`, `LOGSDB_ENABLED` | – | Logs DB (MongoDB) for the logger service |
| `SENDMAIL_DEFAULT_COMMAND`, `SSMTP_*` | – | outbound mail via ssmtp (`SSMTP_mailhub`, `SSMTP_AuthUser`, ...) |
| `ENABLE_MCP_DAEMON`, `ENABLE_SYSTEM_MCP_DAEMON` | – | start the MCP daemons (`df-mcp-server`, `df-system-mcp-server`) |
| `MCP_INTERNAL_BASE_URL` | `http://127.0.0.1` when a daemon is enabled | URL the MCP daemons use to call DreamFactory back. They run in this container, so the default is its own nginx; set it only for a different setup |
| `DF_SCRIPTING_INTERNAL_BASE_URL` | `http://127.0.0.1` | Address DreamFactory scripts (Node.js, Python) use to call DreamFactory back. They run in this container, so the default is its own nginx; set it only for a different setup |
| `DF_STATS_ENVIRONMENT`, `DF_STATS_PATH`, `DF_STATS_JOURNAL`, `DF_STATS_JOURNAL_PATH`, `DF_STATS_INLINE_FLUSH`, `DF_STATS_SEGMENT_CAP_MB`, `DF_STATS_RETENTION_DAYS`, `DF_STATS_PROXY`, `DF_STATS_LINK` | see `.env-dist` | request statistics settings (see [Request Statistics](#statistics)). Passed through to `.env` when set |
| `DF_STATS_INTERNAL_BASE_URL` | `http://127.0.0.1` | origin DreamFactory uses to call itself (this container's nginx) |

On start the entrypoint also recreates the `storage/` directory tree (`app`, `logs`, `databases`, `framework/{cache,sessions,views}`) when the mounted volume is empty, creates the sqlite file when `DB_CONNECTION=sqlite`, and fixes ownership to `www-data`.

When the system database already holds a DreamFactory installation, every start also runs `php artisan migrate --force`, so starting a newer image applies its database migrations whether the first admin came from `ADMIN_EMAIL`/`ADMIN_PASSWORD` or from the setup page. It runs with `--isolated`, so when several containers that share one system database and cache (see `docker-compose.yml-load-balance`) restart against an existing installation, only one applies the migrations and the others wait for it. On a first install into an empty database, start one container first and add the others once it is up. It waits up to 5 minutes in total for the database to come up and for another container's migration to finish, and logs one line (`Existing installation: ...`). An empty database is still installed by `df:setup` or the setup page.

nginx hands only `public/index.php`, DreamFactory's front controller, to PHP-FPM. Requests for other `.php` file names and for dotfiles (except `/.well-known/`) go to the front controller like any other route, so files under `public/` with those names are not run or served, while file service URLs such as `/api/v2/files/app.php` work as before. To use a different nginx site configuration, build an image `FROM` this one that copies your file to `/etc/nginx/sites-available/dreamfactory.conf`; the entrypoint fills in the `%SERVERNAME%` and `%HTTPS_HEADER%` placeholders on start.

PHP-FPM reads its settings from `php.ini` and the `conf.d` directory only; per-directory `.user.ini` files are not read. To change a PHP setting such as `upload_max_filesize`, build an image `FROM` this one that adds an ini file to `/etc/php/8.5/fpm/conf.d/` (or mount one there).

<a name="licensed"></a>
## Running a Licensed Instance

### 1) Add the license files to the `df-docker` directory

### 2) Uncomment the `COPY composer.*` and `composer config --global --auth` lines of `Dockerfile` (lines 35 and 38) and put your GitHub access key in the latter

### 3) Uncomment the `DF_LICENSE_KEY` line near the end of `Dockerfile` (line 61) and add your license key

### 4) Build images
`docker compose build`

### 5) Start containers
`docker compose up -d`

### 6) Access the app
Go to `127.0.0.1` in your browser. It will take some time upon building, but you will be asked to create your first admin user.

<a name="persistent"></a>
## Persisting System Database Configs
After you have spun up your DreamFactory instance, take the APP_KEY value from the `.env` file in `/opt/dreamfactory`. This can be done with the following command:<br>
`docker-compose exec web cat .env | grep APP_KEY`

Set this value as the APP_KEY value in the docker-compose.yml file (line 28), encapsulating it in single quotes, to avoid receiving "The MAC is invalid" errors within your instance should you ever need to rebuild.

<a name="signin-limits"></a>
## Sign-in Request Limits

nginx limits the sign-in and password requests each client address can send: `POST` requests to `user/session` and `system/admin/session`, `POST`, `PUT` and `PATCH` requests to `user/password`, `system/admin/password`, `user/profile`, `system/admin/profile` and `user/register` under `/api/` (with any API version, with or without `/index.php`, with or without a trailing slash or query string), and `POST` requests to `/mcp/<service>/login`, `/aauth/interact` and `/aauth/grants`. `GET` session checks and profile reads, token refreshes (`PUT` on a session), sign-outs and all other requests are not counted. When `DF_API_ROUTE_PREFIX` sets another API prefix of one path segment (for example `rest`), the same paths under that prefix are counted. By default a client address may send 10 of these requests per second with bursts of up to 20 more, and 10 at the same time. DreamFactory checks HTTP Basic credentials (`Authorization: Basic`) like a sign-in on every API call, so requests that carry them count toward the limit of 10 at the same time as well, on any path; they are not counted toward the rate. Integrations that send many API calls at once from one address are best signed in once with `user/session` and then send the session token; with HTTP Basic credentials, raise `DF_NGINX_LOGIN_CONN` to the number of calls they send at once. Requests over a limit get HTTP `429` with `Retry-After` and DreamFactory's JSON error body (`"Too many sign-in or password requests from this address. Please wait a moment and try again."`) from nginx, without reaching PHP. The requests that pass are subject to DreamFactory's own failed login limits (`DF_LOGIN_MAX_ATTEMPTS`, `DF_LOGIN_MAX_ATTEMPTS_PER_IP`, `DF_LOGIN_DECAY_SECONDS`), which answer `429` with `"Too many failed attempts. Please try again in N seconds."`.

Change the limits with `DF_NGINX_LOGIN_RATE`, `DF_NGINX_LOGIN_BURST` and `DF_NGINX_LOGIN_CONN` (see [Environment Variables](#environment)); set `DF_NGINX_LOGIN_RATE` and `DF_NGINX_LOGIN_CONN` to `off` to turn the web server limits off. The entrypoint writes the values into the nginx site configuration on every start and prints them (`Sign-in request limits per client address: rate 10r/s, burst 20, concurrent 10`); a value it cannot use is replaced by the default, with a warning in the container log. nginx records requests over a limit in its error log at the `warn` level; the container's nginx error log level is `error`, so these entries appear only after the level in `/etc/nginx/sites-available/dreamfactory.conf` is lowered to `warn`. Raise the limits when one address signs in many users or processes at once, for example an application server that signs users in on their behalf, a test harness, or many users behind one NAT address without a proxy header.

### Behind a reverse proxy, load balancer or CDN

Requests that come through a proxy all arrive from the proxy's address, so without further settings every client behind it shares one set of limits. When `DF_LOGIN_TRUSTED_PROXIES` is empty, the entrypoint prints `Sign-in request limits count each connecting address. Behind a reverse proxy, load balancer or CDN, list its addresses in DF_LOGIN_TRUSTED_PROXIES so that each client is counted separately` on start. List the proxy addresses or CIDR ranges in `DF_LOGIN_TRUSTED_PROXIES` (comma-separated, for example `10.201.0.10` or `10.201.0.0/28,192.168.1.5`). For requests from a listed address, nginx counts the client by the `X-Forwarded-For` header: the last address in it that is not listed. List only the addresses of the proxies themselves, since every address in a listed range is taken as a proxy hop. DreamFactory's failed login limits read the same setting. `*` trusts whatever address a request comes from and uses the last `X-Forwarded-For` address; use it only when clients can reach the container through the proxy alone. With `*`, nginx uses only that last address, also when other entries are listed next to `*` (the entrypoint prints a warning then); behind a chain of proxies, such as a CDN in front of a load balancer, list the address of every proxy in the chain without `*`, so that nginx and DreamFactory's failed login limits both skip them. Entries that are not an IP address or CIDR range (such as host names) are left out, with a warning. PHP keeps getting the connecting address as `REMOTE_ADDR`, so nothing else in DreamFactory changes with this setting.

With Cloudflare in front of the container, add Cloudflare's published address ranges (https://www.cloudflare.com/ips/, IPv4 and IPv6) to `DF_LOGIN_TRUSTED_PROXIES`, together with the address of any proxy or load balancer between Cloudflare and the container. Cloudflare adds the visitor's address to `X-Forwarded-For`, so both limits count visitors separately. Cloudflare also sends the visitor's address in `CF-Connecting-IP`. A custom nginx configuration can use `real_ip_header CF-Connecting-IP;` with a `set_real_ip_from` line for each Cloudflare range instead; DreamFactory's own limits still read `X-Forwarded-For` with `DF_LOGIN_TRUSTED_PROXIES`, so keep that setting as well. Update the list when Cloudflare publishes new ranges.

IPv6 clients are counted per address by nginx and per /64 network by DreamFactory's failed login limits. Each container's nginx counts on its own: with several DreamFactory containers behind a load balancer, a client can reach the nginx limits at each of them, while DreamFactory's failed login limits are shared through the cache (use Redis or another shared cache store).

<a name="statistics"></a>
## Request Statistics

DreamFactory records request statistics for administrators and licence reports: per request the service, method,
status and caller type, never request or response data. Each container buffers them in
`storage/framework/stats` (with a journal of closed days in `storage/framework/stats-journal`) and stores them in the
system database, where administrators read them with `GET /api/v2/system/statistics` or
`docker compose exec web php artisan df:stats show`. Settings are the `DF_STATS_*` variables above; the defaults
need no change.

After each day closes, DreamFactory sends a licence report to DreamFactory
(`https://updates.dreamfactory.com/stat-report/v1`), and every few hours a short interim report with the running
totals of the days not yet closed: counts of requests and calls, keyed hashes instead of names, and facts about the
environment, sealed so that only DreamFactory can open it. Request statistics and the reports are always on. The
reports carry a registration reference (a hash of the instance id), with which DreamFactory matches them to the
install notification sent when the first administrator account was created; `DF_STATS_LINK=false` sends them
without it.

The image runs the statistics roll-up every five minutes: without df-scheduler the entrypoint writes
`/etc/cron.d/df-stats`, which runs `php artisan df:stats rollup --scheduled` as `www-data`; with df-scheduler its
`schedule:run` entry starts the same roll-up. Days are closed and reports sent also while no requests come in.

- A container without internet access keeps everything in the system database. Write last month's report with
  `docker compose exec -u www-data web php artisan df:stats export --sealed --out=storage/app/licence-report.json`
  (add `--month=YYYY-MM` for another month) and send the file to DreamFactory (support@dreamfactory.com or your
  DreamFactory contact).
- Where outbound HTTPS goes through a proxy, set `DF_STATS_PROXY` (for example `http://proxy.corp:3128`). PHP-FPM
  does not pass the container's `HTTPS_PROXY` and `NO_PROXY` to PHP, so they apply only when they are in `.env` and
  the configuration is not cached.
- A blocked or slow network does not slow requests: attempts run in the five-minute roll-up or after responses are
  sent, with short time limits, and after a failure the next attempt comes an hour later, then up to a day apart.

- Keep `storage/` on a volume (all shipped compose files do). Containers that share the volume, as in
  `docker-compose.yml-load-balance`, each write their own directory; a re-created container's buffer is picked up by
  the next one.
- When a container is stopped (`docker stop`, `docker compose down`), requests in progress finish and everything
  buffered is stored in the system database, within the 10 seconds Docker allows by default. To store it right away,
  run `docker compose exec -u www-data web php artisan df:stats flush --all`.
- While the volume is slow or does not answer, requests are recorded in the container's memory (`/dev/shm`) and are
  not held up.
- Do not point a file service at `storage/framework`.
- Declare the environment with `DF_STATS_ENVIRONMENT`: `production`, `non-production` or `unspecified`, or an alias
  such as `prod`, `dr`, `dev`, `test`, `uat` or `staging`. Use the same value on every container that shares a system
  database.
- Point health checks at `/status`; requests to it are not recorded.
- Do not serve requests or run `df:stats rollup` while building an image that contains a migrated system database:
  the first rollup creates the installation identity, and every container started from such an image would share it
  (`php artisan df:stats new-env` gives one its own).

<a name="testing"></a>
## Use the Included PostgreSQL Database

We mount a Postgres container that contains over 100k records to test without connecting your own data sets. To generate a REST API for this database, login to your DreamFactory instance and click the `Connect to Database` button on the home page. Choose PostgreSQL, then add an easily recalled namespace such as pgsql. You can enter anything you'd like into the description field. Click `Next` and enter the below connection details and then press the `Create & Test` button:

* Host: example_data
* Port: 5432
* Database Name: dellstore
* Username: postgres
* Password: root_pw

This will generate a fully documented and secure API from the Postgres container. To use this API you'll next need to create a role-based access control (RBAC) and API key. Head over to the documentation (see below) for instructions.

<a name="documentation"></a>
## Documentation

Learn more about DreamFactory's many features by reading our [Getting Started Guide](http://guide.dreamfactory.com/).
Additional platform documentation can be found on the [DreamFactory wiki](http://wiki.dreamfactory.com).

<a name="commercial"></a>
## Commercial Licenses

In need of official technical support? Desire access to REST API generators for SQL Server, Oracle, SOAP, or mobile
push notifications? Require API limiting and/or auditing? Schedule a demo [with our team](https://www.dreamfactory.com/demo/)!

<a name="feedback"></a>
## Feedback and Contributions

Feedback is welcome on our [forum](http://community.dreamfactory.com/) or in the form of pull requests and/or issues. Contributions should follow the strategy outlined in ["Contributing to a project"](http://help.github.com/articles/fork-a-repo#contributing-to-a-project).
