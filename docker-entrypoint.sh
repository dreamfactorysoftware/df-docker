#!/bin/bash
set -e

# Set NAME=VALUE in .env: replace an existing (or commented-out) line, else append.
# The value is escaped for sed's replacement side (\ | &) so signed tokens, URLs with
# query strings and passwords survive verbatim.
set_env_var() {
  local escaped
  escaped=$(printf '%s' "$2" | sed -e 's/[\\|&]/\\&/g')
  if grep -q "^#\?$1=" .env; then
    sed -i "s|^#\?$1=.*|$1=$escaped|" .env
  else
    echo "$1=$2" >> .env
  fi
}

# Print NAME's value from .env (empty when absent or commented out); strips one layer of quotes.
env_file_get() {
  sed -n "s/^$1=//p" .env | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# storage/ is a named volume in every compose file we ship and a freshly created volume is
# EMPTY: until these directories exist every request 500s and a sqlite system DB cannot be
# opened. Recreate the tree (and the sqlite file) before anything touches the database.
ensure_storage_tree() {
  mkdir -p storage/app storage/databases storage/logs storage/scripting storage/wsdl \
           storage/framework/cache/data storage/framework/sessions storage/framework/views \
           bootstrap/cache
  if [ "$(env_file_get DB_CONNECTION)" = "sqlite" ]; then
    local db
    db=$(env_file_get DB_DATABASE)
    case "$db" in
      ":memory:") ;;
      "")   [ -e database/database.sqlite ] || touch database/database.sqlite ;;   # Laravel default path
      */*)  [ -e "$db" ] || { mkdir -p "$(dirname "$db")" && touch "$db"; } ;;
      *)    [ -e "storage/databases/$db" ] || touch "storage/databases/$db" ;;    # bare name: df-core relocates it here
    esac
  fi
  chown -R www-data:www-data storage bootstrap/cache
}

# df:setup enforces a 16-character minimum. With a shorter ADMIN_PASSWORD it falls
# into an interactive prompt with no TTY and spins forever, so refuse it up front.
require_admin_password_length() {
  if [ -n "$ADMIN_PASSWORD" ] && [ "${#ADMIN_PASSWORD}" -lt 16 ]; then
    echo "ERROR: ADMIN_PASSWORD must be at least 16 characters." >&2
    exit 1
  fi
}

# ---- Trial image (DF_INSTALL=docker_trial) only: volume reuse protection -----------------------
# Trials created before 2026-10-06 all used the same volume (dreamfactory-trial-storage; newer
# ones get dreamfactory-trial-<id>), and any compose file or docker run line can be edited to
# point at another volume, so a second trial on a machine that ran an earlier one can mount the
# earlier trial's storage: its sqlite system DB (with ITS admin user) and service
# credentials encrypted with ITS APP_KEY. df:setup only creates the admin on an empty DB, so the
# new trial's ADMIN_EMAIL/ADMIN_PASSWORD were silently ignored and the login from the dashboard
# failed. These two helpers make that situation work (admin) and visible (APP_KEY).

# The sha256 of the APP_KEY this volume was first booted with. Kept in storage/databases/ (inside
# the volume, but outside storage/app/, which the "files" service exposes over the API).
TRIAL_APP_KEY_HASH_FILE=storage/databases/.df-trial-app-key.sha256

# trial_app_key_guard FILE APP_KEY
# First boot of a volume: record sha256(APP_KEY) in FILE (0600 www-data). Later boots: if APP_KEY
# changed, print a prominent warning. Never refuses to boot. Sets TRIAL_APP_KEY_STATE to
# recorded | match | mismatch | nokey.
trial_app_key_guard() {
  local file="$1" key="$2" current stored
  TRIAL_APP_KEY_STATE=nokey
  [ -n "$key" ] || return 0
  current=$(printf '%s' "$key" | sha256sum | cut -d' ' -f1)
  if [ ! -s "$file" ]; then
    mkdir -p "$(dirname "$file")"
    ( umask 077; printf '%s\n' "$current" > "$file" )
    chown www-data:www-data "$file" 2>/dev/null || true
    chmod 600 "$file"
    TRIAL_APP_KEY_STATE=recorded
    echo "Trial: recorded the APP_KEY fingerprint for this storage volume"
    return 0
  fi
  stored=$(head -n 1 "$file" | tr -d '[:space:]')
  if [ "$stored" = "$current" ]; then
    TRIAL_APP_KEY_STATE=match
    return 0
  fi
  TRIAL_APP_KEY_STATE=mismatch
  cat >&2 <<'WARN'
************************************************************************************************
* WARNING: this storage volume was created with a DIFFERENT APP_KEY.
*
* The volume mounted at /opt/dreamfactory/storage belongs to a different DreamFactory trial or
* installation than the APP_KEY this container was started with. Users, roles and services from
* that earlier instance are still in its system database, and any encrypted service credentials
* (database passwords, API keys, ...) stored there will NOT decrypt with the new APP_KEY: those
* services will fail until they are re-entered.
*
* To fix it, either:
*   - start the container with the ORIGINAL compose file / docker run command of the trial that
*     created this volume, or
*   - start the new trial on its own storage: run "docker rm -f dreamfactory-trial", then the
*     compose file / docker run command from the new trial's dashboard (each trial created
*     since 2026-10-06 names its own volume, dreamfactory-trial-<id>). Old trial volumes are
*     listed by "docker volume ls --filter name=dreamfactory-trial"; "docker volume rm <name>"
*     DELETES that trial's data.
*
* The container keeps running; the new trial's admin user is created if it is missing.
************************************************************************************************
WARN
}

# trial_ensure_admin: make sure ADMIN_EMAIL is an active system admin in the system DB.
# Missing -> created exactly like df:setup does (User::createFirstAdmin, same validation and
# password hashing). Existing -> its password is left alone (the user may have changed it); only
# is_active / is_sys_admin are set. The password travels in the environment, never on a command
# line and never into the log. Best effort: a failure is logged and boot continues.
trial_ensure_admin() {
  local out
  if ! out=$(ADMIN_FIRST_NAME="${ADMIN_FIRST_NAME:-}" ADMIN_LAST_NAME="${ADMIN_LAST_NAME:-}" \
             ADMIN_PHONE="${ADMIN_PHONE:-not-provided}" php -d display_errors=stderr 2>&1 <<'PHP'
<?php
  require 'vendor/autoload.php';
  $app = require 'bootstrap/app.php';
  $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();

  use DreamFactory\Core\Models\User;

  $email = (string) getenv('ADMIN_EMAIL');
  $password = (string) getenv('ADMIN_PASSWORD');
  $user = User::whereRaw('LOWER(email) = ?', [strtolower($email)])->first();
  if ($user) {
      $fix = [];
      if (!$user->is_active) {
          $fix['is_active'] = 1;
      }
      if (!$user->is_sys_admin) {
          $fix['is_sys_admin'] = 1;
      }
      if ($fix) {
          // Query-builder update: no model events, the password hash is never touched.
          User::whereKey($user->getKey())->update($fix);
      }
      User::resetAdminExists();
      echo 'RESULT existing ' . ($fix ? implode('+', array_keys($fix)) : 'unchanged') . PHP_EOL;
      exit(0);
  }
  $others = User::where('is_sys_admin', 1)->count();
  $first = (string) getenv('ADMIN_FIRST_NAME') ?: 'FirstName';
  $last = (string) getenv('ADMIN_LAST_NAME') ?: 'LastName';
  try {
      User::createFirstAdmin([
          'first_name' => $first,
          'last_name' => $last,
          'name' => $first . ' ' . $last,
          'email' => $email,
          'password' => $password,
          'password_confirmation' => $password,
          'phone' => (string) getenv('ADMIN_PHONE') ?: 'not-provided',
      ]);
  } catch (Illuminate\Validation\ValidationException $e) {
      echo 'RESULT failed ' . implode(' ', $e->validator->errors()->all()) . PHP_EOL;
      exit(1);
  }
  echo 'RESULT created ' . $others . PHP_EOL;
PHP
  ); then
    echo "Trial: WARNING could not ensure the admin user $ADMIN_EMAIL: $(printf '%s' "$out" | grep -v -F -- "$ADMIN_PASSWORD" | tail -n 3 | tr '\n' ' ')" >&2
    return 0
  fi
  local result
  result=$(printf '%s\n' "$out" | sed -n 's/^RESULT //p' | tail -n 1)
  case "$result" in
    "existing unchanged")
      echo "Trial: admin user $ADMIN_EMAIL exists (active system admin; password left unchanged)" ;;
    existing\ *)
      echo "Trial: admin user $ADMIN_EMAIL exists; set ${result#existing } (password left unchanged)" ;;
    "created 0")
      echo "Trial: created system admin $ADMIN_EMAIL" ;;
    created\ *)
      echo "Trial: created system admin $ADMIN_EMAIL (this volume already had ${result#created } other system admin(s) from an earlier instance)"
      if [ "${TRIAL_APP_KEY_STATE:-}" = recorded ]; then
        # A volume set up by an image that predates the APP_KEY fingerprint: the key it was
        # created with is unknown, but an admin other than this trial's means another instance.
        cat >&2 <<'WARN'
************************************************************************************************
* WARNING: this storage volume was already set up by a DIFFERENT DreamFactory instance (its system
* database has another admin user, and no record of the APP_KEY it was created with).
* If it belongs to an earlier trial, encrypted service credentials stored there will not decrypt
* with this trial's APP_KEY. To start this trial on its own storage, run
* "docker rm -f dreamfactory-trial", then the compose file / docker run command from this trial's
* dashboard (trials created since 2026-10-06 name their own volume, dreamfactory-trial-<id>).
* "docker volume ls --filter name=dreamfactory-trial" lists the volumes; "docker volume rm <name>"
* DELETES that instance's data.
************************************************************************************************
WARN
      fi ;;
    *)
      echo "Trial: WARNING unexpected result while ensuring admin user $ADMIN_EMAIL: $(printf '%s' "$out" | grep -v -F -- "$ADMIN_PASSWORD" | tail -n 3 | tr '\n' ' ')" >&2 ;;
  esac
}

# system_db_state: print the state of the system database on one line.
#   installed             it already holds a DreamFactory schema (migrations and user tables)
#   empty                 nothing installed yet (df:setup or the /setup_db page installs it)
#   unreachable <reason>  the database cannot be reached yet (not up, DNS, refused, credentials)
#   error <reason>        anything else
system_db_state() {
  local out result
  out=$(php -d display_errors=stderr 2>&1 <<'PHP'
<?php
  require 'vendor/autoload.php';
  $app = require 'bootstrap/app.php';
  try {
      $app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
      // The same tables the app checks: the migrations repository, and "user", whose absence
      // sends the first request to /setup_db.
      $installed = $app->make('migrator')->repositoryExists()
          && Illuminate\Support\Facades\Schema::hasTable('user');
      echo 'RESULT ' . ($installed ? 'installed' : 'empty') . PHP_EOL;
  } catch (Throwable $e) {
      $message = trim((string) strtok($e->getMessage(), "\n"));
      // Connection-level failures, which a database that is still starting produces.
      $waiting = false;
      foreach (['SQLSTATE[HY000] [', 'SQLSTATE[08', 'SQLSTATE[HYT00]', 'No suitable servers found'] as $needle) {
          $waiting = $waiting || str_contains($message, $needle);
      }
      echo 'RESULT ' . ($waiting ? 'unreachable ' : 'error ') . substr($message, 0, 300) . PHP_EOL;
  }
PHP
  ) || true
  result=$(printf '%s\n' "$out" | sed -n 's/^RESULT //p' | tail -n 1)
  if [ -z "$result" ]; then
    result="error $(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | cut -c 1-300)"
  fi
  printf '%s\n' "$result"
}

# migrate_existing_install: apply pending migrations when the system database already holds an
# installation, so starting a newer image also brings its schema up to date. df:setup only
# migrates an empty database (once an admin exists it stops at "already setup") and the
# /setup_db page only runs while the tables are missing, so neither covers an upgrade. An empty
# database is left to them. Waits for the database like the df:setup loop below, for up to
# 5 minutes (shared with waiting for another container's migration), then starts anyway.
# Never stops the boot.
migrate_existing_install() {
  local state out applied rc deadline=$((SECONDS + 300))
  while :; do
    state=$(system_db_state)
    case "$state" in
      installed) break ;;
      empty) return 0 ;;
      unreachable\ *)
        if [ "$SECONDS" -ge "$deadline" ]; then
          echo "WARNING: system database still not reachable, pending migrations were not applied. Run 'php artisan migrate --force' once it is up." >&2
          return 0
        fi
        echo "${state#unreachable }" >&2
        echo "Database connection failed. Wait 5 seconds and retry..."
        sleep 5s ;;
      *)
        echo "WARNING: could not check the system database, pending migrations were not applied: ${state#error }" >&2
        return 0 ;;
    esac
  done
  # --isolated=75: when another container sharing this database and cache is migrating right
  # now, exit with 75 instead of running alongside it, and try again once it has finished.
  while :; do
    rc=0
    out=$(php artisan migrate --force --isolated=75 2>&1) || rc=$?
    [ "$rc" -eq 75 ] || break
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "WARNING: another container was still migrating the system database; pending migrations were not checked here. Run 'php artisan migrate --force' if needed." >&2
      return 0
    fi
    echo "Another container is applying database migrations. Wait 5 seconds and retry..."
    sleep 5s
  done
  # --isolated needs the cache store; if that run failed for another reason, try once without it.
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | tail -n 5 >&2
    echo "Retrying 'php artisan migrate --force' without --isolated"
    rc=0
    out=$(php artisan migrate --force 2>&1) || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    applied=$(printf '%s\n' "$out" | grep -c ' DONE[[:space:]]*$' || true)
    if [ "$applied" -gt 0 ]; then
      echo "Existing installation: applied $applied pending database migration(s)"
    else
      echo "Existing installation: database schema is up to date"
    fi
  else
    printf '%s\n' "$out" | tail -n 20 >&2
    echo "WARNING: 'php artisan migrate --force' failed (output above); starting anyway" >&2
  fi
}

# mail setup
CONF=/etc/ssmtp/ssmtp.conf
rm -f $CONF

# Check if the directory already exists.
if [ ! -d "$CONF" ]; then
  ### Take action if $DIR exists ###
  mkdir /etc/ssmtp -p
fi

# Filter the env variables for ssmtp configs and write them to the config file
env | awk -F'\n' '/^SSMTP_/ { print substr($1, 7) }' > "$CONF"

# Configure NGINX and www.conf. Every line is safe to repeat, so a container restart applies
# the same settings again (anchored patterns never rewrite an already tuned value).
ln -sfn /etc/nginx/sites-available/dreamfactory.conf /etc/nginx/sites-enabled/dreamfactory.conf
sed -i "s/^pm.max_children = 5$/pm.max_children = 5000/" /etc/php/8.5/fpm/pool.d/www.conf
sed -i "s/^pm.start_servers = 2$/pm.start_servers = 150/" /etc/php/8.5/fpm/pool.d/www.conf
sed -i "s/^pm.min_spare_servers = 1$/pm.min_spare_servers = 100/" /etc/php/8.5/fpm/pool.d/www.conf
sed -i "s/^pm.max_spare_servers = 3$/pm.max_spare_servers = 200/" /etc/php/8.5/fpm/pool.d/www.conf
sed -i "s/^pm = dynamic$/pm = ondemand/" /etc/php/8.5/fpm/pool.d/www.conf
# PHP-FPM takes its settings from php.ini and conf.d only, not from per-directory .user.ini files.
printf 'user_ini.filename =\n' > /etc/php/8.5/fpm/conf.d/99-dreamfactory.ini \
  || echo "WARNING: could not write /etc/php/8.5/fpm/conf.d/99-dreamfactory.ini" >&2
sed -i "s/worker_connections 768;/worker_connections 2048;/" /etc/nginx/nginx.conf
sed -i "s/keepalive_timeout 65;/keepalive_timeout 10;/" /etc/nginx/nginx.conf
# Install type reported to /status, system/environment and the fresh-instance phone-home.
# "Docker" unless the image (or the user) sets DF_INSTALL, e.g. docker_trial for the trial
# image. php-fpm clears the process environment, so the value has to live in .env.
set_env_var DF_INSTALL "${DF_INSTALL:-Docker}"

# Trial image settings (dreamfactory/df-trial reads them from .env). Never set on the
# public image, where this loop is a no-op. The token value is deliberately not echoed.
# DF_TRIAL_PROXY: outbound proxy for the heartbeat on firewalled hosts (php-fpm and cron never
# see HTTPS_PROXY from the container environment, so it has to travel through .env too).
trial_vars=("DF_TRIAL_TOKEN" "DF_TRIAL_PORTAL_URL" "DF_IS_TRIAL" "DF_TRIAL_HEARTBEAT" "DF_TRIAL_PROXY")
for var in "${trial_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    set_env_var "${var}" "${!var}"
  fi
done

# Request statistics settings (see the README). Passed through to .env when set; unset ones keep the
# defaults. nginx listens on port 80 in this container, so DreamFactory reaches itself on loopback:
# DF_STATS_INTERNAL_BASE_URL defaults to http://127.0.0.1 unless the container or .env sets it.
stats_vars=("DF_STATS_ENVIRONMENT" "DF_STATS_PATH" "DF_STATS_JOURNAL" "DF_STATS_JOURNAL_PATH"
            "DF_STATS_INLINE_FLUSH" "DF_STATS_INTERNAL_BASE_URL" "DF_STATS_SEGMENT_CAP_MB" "DF_STATS_RETENTION_DAYS"
            "DF_STATS_PROXY" "DF_STATS_LINK")
# A value is one .env line: line breaks are dropped (a value spread over several lines would stop the entrypoint).
one_line() {
  printf '%s' "$1" | tr -d '\r\n'
}
for var in "${stats_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    set_env_var "${var}" "$(one_line "${!var}")"
  fi
done
if [ -z "$(env_file_get DF_STATS_INTERNAL_BASE_URL)" ]; then
  set_env_var DF_STATS_INTERNAL_BASE_URL "http://127.0.0.1"
fi

# The MCP daemons run in this container and call DreamFactory back at MCP_INTERNAL_BASE_URL (when unset,
# df-mcp-server chooses the address). Passed through when set; when a daemon is enabled and neither the
# container nor .env sets it, it defaults to this container's nginx on loopback.
if [ -n "$MCP_INTERNAL_BASE_URL" ]; then
  echo "Setting MCP_INTERNAL_BASE_URL"
  set_env_var MCP_INTERNAL_BASE_URL "$(one_line "$MCP_INTERNAL_BASE_URL")"
elif { [ -n "$ENABLE_MCP_DAEMON" ] || [ -n "$ENABLE_SYSTEM_MCP_DAEMON" ]; } \
     && [ -z "$(env_file_get MCP_INTERNAL_BASE_URL)" ]; then
  echo "Setting MCP_INTERNAL_BASE_URL=http://127.0.0.1"
  set_env_var MCP_INTERNAL_BASE_URL "http://127.0.0.1"
fi

# Address DreamFactory scripts (Node.js, Python) use to call DreamFactory back. Passed through when set; when neither
# the container nor .env sets it, it defaults to this container's nginx on loopback.
if [ -n "$DF_SCRIPTING_INTERNAL_BASE_URL" ]; then
  echo "Setting DF_SCRIPTING_INTERNAL_BASE_URL"
  set_env_var DF_SCRIPTING_INTERNAL_BASE_URL "$(one_line "$DF_SCRIPTING_INTERNAL_BASE_URL")"
elif [ -z "$(env_file_get DF_SCRIPTING_INTERNAL_BASE_URL)" ]; then
  set_env_var DF_SCRIPTING_INTERNAL_BASE_URL "http://127.0.0.1"
fi

# Comma-separated lists of hosts, addresses and CIDR ranges (see the README): outbound URL
# requests may reach DF_OUTBOUND_ALLOWED_HOSTS; DF_LOGIN_TRUSTED_PROXIES are the proxies whose
# X-Forwarded-For gives the client address for login limits. Entries never contain whitespace;
# strip it so "a, b" stays a single valid .env value.
list_vars=("DF_OUTBOUND_ALLOWED_HOSTS" "DF_LOGIN_TRUSTED_PROXIES")
for var in "${list_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    set_env_var "${var}" "\"$(printf '%s' "${!var}" | tr -d '[:space:]')\""
  fi
done

# Login limits, app role lookup, local file service root folders, binary field URLs and schema definitions
# (see the README).
df_vars=("DF_LOGIN_MAX_ATTEMPTS" "DF_LOGIN_MAX_ATTEMPTS_PER_IP" "DF_LOGIN_DECAY_SECONDS"
         "DF_APP_ROLE_FALLBACK" "DF_FILE_ALLOW_APPLICATION_DIRECTORIES"
         "DF_DB_BINARY_URL_FETCH" "DF_DB_BINARY_URL_MAX_SIZE" "DF_DB_BINARY_URL_TIMEOUT"
         "DF_DB_SCHEMA_SQL_ADMIN_ONLY")
for var in "${df_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    set_env_var "${var}" "${!var}"
  fi
done

# Script engines to turn off: "all", or engine names (php, nodejs, python, ...). Names may be
# separated by commas or spaces; write them comma-separated so the .env value stays one word.
if [ -n "$DF_SCRIPTING_DISABLE" ]; then
  echo "Setting DF_SCRIPTING_DISABLE"
  set_env_var DF_SCRIPTING_DISABLE "\"$(printf '%s' "$DF_SCRIPTING_DISABLE" | tr -s '[:space:],' ',' | sed -e 's/^,//' -e 's/,$//')\""
fi

# update site configuration
# if no servername is provided use dreamfactory.app as default
sed -i "s;%SERVERNAME%;${SERVERNAME:=dreamfactory.app};g" /etc/nginx/sites-available/dreamfactory.conf

# Tell PHP-FPM/Laravel the original request was HTTPS when a TLS-terminating
# reverse proxy sits in front of this container (HTTPS_HEADER=on). "off" by
# default; leaving it off behind TLS makes Laravel emit http:// absolute URLs.
sed -i "s;%HTTPS_HEADER%;${HTTPS_HEADER:=off};g" /etc/nginx/sites-available/dreamfactory.conf

# Sign-in request limits in nginx (see the README). The values are written into the site
# configuration on every start; a value that is not valid falls back to the default, with a warning.
#   DF_NGINX_LOGIN_RATE   requests per client address: 10 or 10r/s per second, 600r/m per minute (default 10r/s)
#   DF_NGINX_LOGIN_BURST  requests above the rate accepted at once (default 20)
#   DF_NGINX_LOGIN_CONN   requests per client address in progress at the same time (default 10)
# 0 or off turns the rate or the concurrency limit off. Requests from an address or range listed in
# DF_LOGIN_TRUSTED_PROXIES are counted by the client address in their X-Forwarded-For header.
configure_login_limits() {
  local conf=/etc/nginx/sites-available/dreamfactory.conf
  local value number rate=10r/s burst=20 conn=10 retry=1 recursive=on proxies entries status entry realip="" all=""
  grep -q 'zone=df_login_rate' "$conf" || return 0

  value=$(printf '%s' "${DF_NGINX_LOGIN_RATE:-10r/s}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  if [ "$value" = off ]; then
    rate=off
  elif [[ "$value" =~ ^([0-9]{1,6})(r/([sm]))?$ ]]; then
    number=$((10#${BASH_REMATCH[1]}))
    if [ "$number" = 0 ]; then
      rate=off
    else
      rate="${number}r/${BASH_REMATCH[3]:-s}"
      if [ "${BASH_REMATCH[3]}" = m ]; then
        retry=$(( (59 + number) / number ))
      fi
    fi
  else
    echo "WARNING: DF_NGINX_LOGIN_RATE must be a number of requests per second (10 or 10r/s), per minute (600r/m) or off; using 10r/s" >&2
  fi

  value=$(printf '%s' "${DF_NGINX_LOGIN_BURST:-20}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  if [ "$value" = off ]; then
    burst=0
  elif [[ "$value" =~ ^[0-9]{1,6}$ ]]; then
    burst=$((10#$value))
  else
    echo "WARNING: DF_NGINX_LOGIN_BURST must be a whole number of requests or off; using 20" >&2
  fi

  value=$(printf '%s' "${DF_NGINX_LOGIN_CONN:-10}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  if [ "$value" = off ]; then
    conn=off
  elif [[ "$value" =~ ^[0-9]{1,6}$ ]]; then
    conn=$((10#$value))
    if [ "$conn" = 0 ]; then
      conn=off
    fi
  else
    echo "WARNING: DF_NGINX_LOGIN_CONN must be a whole number of requests or off; using 10" >&2
  fi

  value="limit_req zone=df_login_rate burst=${burst} nodelay;"
  if [ "$burst" = 0 ]; then
    value="limit_req zone=df_login_rate;"
  fi
  if [ "$rate" = off ]; then
    value="# ${value}"
  else
    sed -i -E "s|^(limit_req_zone .* zone=df_login_rate:[^ ]+ rate=)[^;]+;|\1${rate};|" "$conf"
  fi
  sed -i -E "s|^([[:space:]]*)(# )?limit_req zone=df_login_rate[ ;].*$|\1${value}|" "$conf"
  if [ "$conn" = off ]; then
    sed -i -E "s|^([[:space:]]*)(# )?limit_conn df_login_conn .*$|\1# limit_conn df_login_conn 10;|" "$conf"
  else
    sed -i -E "s|^([[:space:]]*)(# )?limit_conn df_login_conn .*$|\1limit_conn df_login_conn ${conn};|" "$conf"
  fi
  sed -i -E "s|(add_header Retry-After )[0-9]+( always;)|\1${retry}\2|" "$conf"
  echo "Sign-in request limits per client address: rate ${rate}, burst ${burst}, concurrent ${conn}"

  # Trusted proxies: entries are checked the way DreamFactory checks them (IP address or CIDR range,
  # or * for whatever address a request comes from). Lines from an earlier start are replaced.
  sed -i '/ # from DF_LOGIN_TRUSTED_PROXIES$/d' "$conf"
  proxies="${DF_LOGIN_TRUSTED_PROXIES:-$(env_file_get DF_LOGIN_TRUSTED_PROXIES)}"
  if [ -n "$proxies" ]; then
    entries=$(php -r '
      foreach (explode(",", $argv[1]) as $e) {
          $e = trim($e);
          $p = explode("/", $e, 2);
          if ($e === "") {
              continue;
          } elseif ($e === "*" || $e === "**") {
              echo "ALL $e\n";
          } elseif (false !== filter_var($p[0], FILTER_VALIDATE_IP) && (!isset($p[1]) ||
              (ctype_digit($p[1]) && (int)$p[1] <= (str_contains($p[0], ":") ? 128 : 32)))) {
              echo "OK $e\n";
          } else {
              echo "BAD $e\n";
          }
      }' -- "$proxies") || entries=""
    while read -r status entry; do
      case "$status" in
        ALL) all=1 ;;
        OK)  realip+="    set_real_ip_from ${entry}; # from DF_LOGIN_TRUSTED_PROXIES"$'\n' ;;
        BAD) echo "WARNING: DF_LOGIN_TRUSTED_PROXIES entry ${entry} is not an IP address or CIDR range; nginx ignores it" >&2 ;;
      esac
    done <<< "$entries"
    if [ -n "$all" ]; then
      # Any address may forward requests: the client is the last address in X-Forwarded-For.
      if [ -n "$realip" ]; then
        echo "WARNING: DF_LOGIN_TRUSTED_PROXIES lists * together with other entries; nginx counts each client by the last X-Forwarded-For address and does not skip the other entries. To count clients behind a chain of proxies, list the proxy addresses without *" >&2
      fi
      realip="    set_real_ip_from 0.0.0.0/0; # from DF_LOGIN_TRUSTED_PROXIES"$'\n'"    set_real_ip_from ::/0; # from DF_LOGIN_TRUSTED_PROXIES"$'\n'
      recursive=off
    fi
  fi
  sed -i -E "s#^([[:space:]]*real_ip_recursive )(on|off);#\1${recursive};#" "$conf"
  if [ -n "$realip" ]; then
    entries=$(mktemp)
    printf '%s' "$realip" > "$entries"
    sed -i "/^[[:space:]]*# DF_LOGIN_TRUSTED_PROXIES$/r $entries" "$conf"
    rm -f "$entries"
    echo "Sign-in request limits count clients by X-Forwarded-For for requests from DF_LOGIN_TRUSTED_PROXIES"
  elif [ "$rate" != off ] || [ "$conn" != off ]; then
    echo "Sign-in request limits count each connecting address. Behind a reverse proxy, load balancer or CDN, list its addresses in DF_LOGIN_TRUSTED_PROXIES so that each client is counted separately"
  fi
}
configure_login_limits

# Wait (up to 30 s) for MySQL to accept connections if using MySQL. A TCP check, because the
# image has no mysql client; the df:setup and migration steps below wait for the database itself.
if [ "$DB_CONNECTION" = "mysql" ]; then
    echo "Waiting for MySQL to be ready..."
    mysql_port=3306
    if [ -n "$DB_PORT" ] && [[ $DB_PORT != *":"* ]]; then
        mysql_port=$DB_PORT
    fi
    for _ in {1..30}; do
        # shellcheck disable=SC2016 # host and port are passed as $0/$1 of the inner shell
        if timeout 2 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${DB_HOST:-127.0.0.1}" "$mysql_port" 2>/dev/null; then
            echo "MySQL is ready"
            break
        fi
        echo "MySQL not ready yet... waiting"
        sleep 1
    done
fi

if [ ! -d "/opt/dreamfactory/public/dreamfactory" ]; then
    cd /opt/dreamfactory
    composer install --no-dev --ignore-platform-reqs
fi

# do we have configs for a cache ?
if [ -n "$CACHE_DRIVER" ]; then
  echo "Setting CACHE_DRIVER, CACHE_HOST, CACHE_DATABASE"
  sed -i "s/#CACHE_HOST=/CACHE_HOST=$CACHE_HOST/" .env
  sed -i "s/#CACHE_DATABASE=2/CACHE_DATABASE=$CACHE_DATABASE/" .env
  sed -i "s/CACHE_DRIVER=file/CACHE_DRIVER=$CACHE_DRIVER/" .env
  # 7.x .env-dist and config/cache.php read CACHE_STORE, not CACHE_DRIVER; without this
  # line the compose Redis settings were written but silently ignored (file cache stayed on).
  set_env_var CACHE_STORE "$CACHE_DRIVER"
fi

if [ -n "$CACHE_PORT" ]; then
  echo "Setting CACHE_PORT"
  sed -i "s/#CACHE_PORT=/CACHE_PORT=$CACHE_PORT/" .env
fi

if [ -n "$CACHE_USERNAME" ]; then
  echo "Setting CACHE_USERNAME"
  sed -i "s/#CACHE_USERNAME=/CACHE_USERNAME=$CACHE_USERNAME/" .env
fi

if [ -n "$CACHE_WEIGHT" ]; then
  echo "Setting CACHE_WEIGHT"
  sed -i "s/#CACHE_WEIGHT=/CACHE_WEIGHT=$CACHE_WEIGHT/" .env
fi

if [ -n "$CACHE_PERSISTENT_ID" ]; then
  echo "Setting CACHE_PERSISTENT_ID"
  sed -i "s/#CACHE_PERSISTENT_ID=/CACHE_PERSISTENT_ID=$CACHE_PERSISTENT_ID/" .env
fi

if [ -n "$CACHE_PASSWORD" ]; then
  echo "Setting CACHE_PASSWORD"
  sed -i "s/#CACHE_PASSWORD=/CACHE_PASSWORD=$CACHE_PASSWORD/" .env
fi

# Redis connection and session store. Set before the database steps below, which take a
# cache lock (the redis cache store locks through the default redis connection).
redis_vars=("REDIS_HOST" "REDIS_PORT" "SESSION_DRIVER" "REDIS_CACHE_LOCK_CONNECTION")
for var in "${redis_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    set_env_var "${var}" "${!var}"
  fi
done

# Redis cache configured only through CACHE_HOST/CACHE_PORT (as in docker-compose.yml): take
# cache locks on the cache connection too, since the default connection points at 127.0.0.1.
if [ "$CACHE_DRIVER" = "redis" ] && [ -z "$REDIS_HOST" ] && [ -z "$REDIS_CACHE_LOCK_CONNECTION" ] \
   && [ -z "$(env_file_get REDIS_HOST)" ]; then
  echo "Setting REDIS_CACHE_LOCK_CONNECTION"
  set_env_var REDIS_CACHE_LOCK_CONNECTION cache
fi

# do we have configs for an external DB ?
if [ -n "$DB_DRIVER" ]; then
  echo "Setting DB_DRIVER, DB_HOST, DB_USERNAME, DB_PASSWORD, and DB_DATABASE"
  # set_env_var (not a bare sed) so values with "/" work, e.g. DB_DRIVER=sqlite with an
  # absolute DB_DATABASE path inside the storage volume.
  set_env_var DB_CONNECTION "$DB_DRIVER"
  db_vars=("DB_HOST" "DB_USERNAME" "DB_PASSWORD" "DB_DATABASE")
  for var in "${db_vars[@]}"
  do
    if [ -n "${!var}" ]; then
      set_env_var "${var}" "${!var}"
    fi
  done
fi

if [ -n "$DB_PORT" ] && [[ $DB_PORT != *":"* ]]; then
  echo "Setting DB_PORT"
  set_env_var DB_PORT "$DB_PORT"
fi

ensure_storage_tree

# do we have an existing APP_KEY we should reuse ?
if [ -n "$APP_KEY" ]; then
  echo "Using APP_KEY from the environment"
  sed -i "s#APP_KEY=.*#APP_KEY=$APP_KEY#" .env
else
  # generate AppKey on first run
  if [ ! -e .first_run_done ]; then
    echo "Generating APP_KEY"
    php artisan key:generate
    touch .first_run_done
  fi
fi

# Trial image: fingerprint the APP_KEY this storage volume belongs to (warns on a foreign volume).
if [ "${DF_INSTALL:-}" = "docker_trial" ]; then
  trial_app_key_guard "$TRIAL_APP_KEY_HASH_FILE" "$(env_file_get APP_KEY)"
fi

if [ -n "$LICENSE" ] && [ -f "/opt/dreamfactory/license/$LICENSE/composer.lock" ]; then
    echo "Installing $LICENSE packages..."
    cp /opt/dreamfactory/license/"$LICENSE"/composer.* /opt/dreamfactory
    composer install --no-dev --ignore-platform-reqs
    php artisan migrate --seed --force
    php artisan cache:clear
    php artisan config:clear
fi

require_admin_password_length

# Existing installation (restart or newer image): bring the system database schema up to date.
# Every install type, the trial image (DF_INSTALL=docker_trial) included: its sqlite system
# database lives in the storage volume, so a trial container re-created from a newer image on the
# same volume and APP_KEY has to apply that image's migrations here as well. Runs after the
# APP_KEY steps above (a migration may encrypt stored values with this key) and before df:setup
# and the trial admin check below, so both see the current schema. A new trial volume starts
# with the image's own migrated database, so there is nothing to apply on its first boot.
migrate_existing_install

# do we have first user provided in env?
if [ -n "$ADMIN_EMAIL" ] && [ -n "$ADMIN_PASSWORD" ]; then
    # df:setup requires a phone number but nothing else does; default it so a signup form
    # that only asked for email + password can still bootstrap the first admin.
    ADMIN_PHONE="${ADMIN_PHONE:-not-provided}"
    lastExitCode=1
    echo "Setting up database and creating first admin user"
    while [ "$lastExitCode" != 0 ] ; do
        # --force: with APP_ENV=production (the trial image) migrate/db:seed would otherwise ask
        # for confirmation, get "Command cancelled" without a TTY and leave the DB empty.
        if [ -n "$ADMIN_FIRST_NAME" ] && [ -n "$ADMIN_LAST_NAME" ]; then
            output=$(php artisan df:setup --force --admin_email "$ADMIN_EMAIL" --admin_password "$ADMIN_PASSWORD" --admin_first_name "$ADMIN_FIRST_NAME" --admin_last_name "$ADMIN_LAST_NAME" --admin_phone "$ADMIN_PHONE")
        else
            output=$(php artisan df:setup --force --admin_email "$ADMIN_EMAIL" --admin_password "$ADMIN_PASSWORD" --admin_phone "$ADMIN_PHONE")
        fi

        if [[ "$output" != *"SQLSTATE[HY000]"* ]] && [[ "$output" != *"No suitable servers found"* ]]; then
            lastExitCode=0
        else
            # Show the reason: a missing table or a wrong credential looks exactly like "not ready yet".
            echo "$output" | grep -E "SQLSTATE|No suitable servers" | head -n 2 >&2
            echo "Database connection failed. Wait 5 seconds and retry..."
            sleep 5s
        fi
    done;

    echo "$output"

    # Do we have a package to import?
    if [ -n "$PACKAGE" ]; then
      echo "Importing package $PACKAGE"
      php artisan df:import-pkg "$PACKAGE" --delete
    fi
fi

# Trial image: df:setup above only creates the admin on an EMPTY system DB. When the storage volume
# already holds a database (a restart, or another trial's volume), make sure THIS trial's admin
# exists and is an active system admin, on every boot.
if [ "${DF_INSTALL:-}" = "docker_trial" ] && [ -n "$ADMIN_EMAIL" ] && [ -n "$ADMIN_PASSWORD" ]; then
  trial_ensure_admin
fi

chown -R www-data:www-data storage/
chown -R www-data:www-data bootstrap/cache/

# do we have configs for Session management ? Each is accepted as JWT_TTL or as its .env
# name DF_JWT_TTL (the DF_ name wins when both are set).
jwt_vars=("JWT_TTL" "JWT_REFRESH_TTL" "ALLOW_FOREVER_SESSIONS")
for var in "${jwt_vars[@]}"
do
  df_var="DF_${var}"
  value="${!df_var:-${!var}}"
  if [ -n "$value" ]; then
    echo "Setting DF_${var}"
    set_env_var "DF_${var}" "$value"
  fi
done

if [ -n "$LOG_TO_STDOUT" ]; then
  echo "Also writing dreamfactory.log messages to STDOUT"
  # we cannot ln the log to stdout like with nginx logs, so we continuously tail it
  tail --pid $$ -F /opt/dreamfactory/storage/logs/dreamfactory.log &
fi

if [ -n "$APP_LOG_LEVEL" ]; then
  echo "Setting APP_LOG_LEVEL"
  sed -i "s/#APP_LOG_LEVEL=warning/APP_LOG_LEVEL=$APP_LOG_LEVEL/" .env
fi

if [ -n "$EXTERNAL_IP" ]; then
  echo "Setting EXTERNAL_IP"
  sed -i "s/#EXTERNAL_IP=/EXTERNAL_IP=$EXTERNAL_IP/" .env
fi

logsdb_vars=("LOGSDB_HOST" "LOGSDB_PORT" "LOGSDB_DATABASE" "LOGSDB_USERNAME" "LOGSDB_PASSWORD" "LOGSDB_ENABLED")
for var in "${logsdb_vars[@]}"
do
  if [ -n "${!var}" ]; then
    echo "Setting ${var}"
    sed -i "s/#${var}=.*/${var}=${!var}/" .env
  fi
done

if [ -n "$DF_REGISTER_CONTACT" ]; then
  echo "Setting DF_REGISTER_CONTACT"
  sed -i "s/#DF_REGISTER_CONTACT=/DF_REGISTER_CONTACT=$DF_REGISTER_CONTACT/" .env
fi

if [ -n "$DF_LICENSE_KEY" ]; then
  echo "Setting DF_LICENSE_KEY"
  # 7.7 .env-dist has no #DF_LICENSE_KEY= placeholder, so a plain sed matched
  # nothing and the key was silently dropped (#124).
  set_env_var DF_LICENSE_KEY "$DF_LICENSE_KEY"
fi

if [ -n "$SENDMAIL_DEFAULT_COMMAND" ]; then
  echo "Setting SENDMAIL_DEFAULT_COMMAND=$SENDMAIL_DEFAULT_COMMAND"
  sed -i "s/#SENDMAIL_DEFAULT_COMMAND=.*/SENDMAIL_DEFAULT_COMMAND=\"$(echo "$SENDMAIL_DEFAULT_COMMAND" | sed 's/\//\\\//g')\"/" .env
fi

# Start MCP daemon if enabled
if [ -n "$ENABLE_MCP_DAEMON" ]; then
  MCP_DAEMON_DIR="/opt/dreamfactory/vendor/dreamfactory/df-mcp-server/daemon"
  if [ -f "${MCP_DAEMON_DIR}/package.json" ]; then
    # Ensure node_modules are installed (may be missing if vendor was updated)
    if [ ! -d "${MCP_DAEMON_DIR}/node_modules" ]; then
      echo "Installing MCP daemon dependencies..."
      (cd "${MCP_DAEMON_DIR}" && npm install --production)
    fi
    echo "Starting MCP daemon..."
    /opt/dreamfactory/vendor/dreamfactory/df-mcp-server/scripts/start-daemon.sh &
    MCP_DAEMON_PID=$!
    echo "MCP daemon started (PID: ${MCP_DAEMON_PID})"
  else
    echo "Warning: ENABLE_MCP_DAEMON is set but MCP daemon package not found"
  fi
fi

if [ -n "$ENABLE_SYSTEM_MCP_DAEMON" ]; then
  SYSTEM_MCP_DIR="/opt/dreamfactory/vendor/dreamfactory/df-system-mcp-server"
  if [ -f "${SYSTEM_MCP_DIR}/package.json" ]; then
    # Ensure node_modules are installed (may be missing if vendor was updated)
    if [ ! -d "${SYSTEM_MCP_DIR}/node_modules" ]; then
      echo "Installing System API MCP daemon dependencies..."
      (cd "${SYSTEM_MCP_DIR}" && npm install --production)
    fi
    echo "Starting System API MCP daemon..."
    /opt/dreamfactory/vendor/dreamfactory/df-mcp-server/scripts/start-system-daemon.sh &
    SYSTEM_MCP_DAEMON_PID=$!
    echo "System API MCP daemon started (PID: ${SYSTEM_MCP_DAEMON_PID})"
  else
    echo "Warning: ENABLE_SYSTEM_MCP_DAEMON is set but df-system-mcp-server package not found"
  fi
fi

# start php8.5-fpm
service php8.5-fpm start

# Request statistics roll-up every five minutes, as www-data, so closed days are stored and reports are sent also
# while no requests come in. Only without df-scheduler: its schedule:run entry already starts the same roll-up every
# five minutes. Written on every start, so an image that adds or removes df-scheduler gets the right file.
STATS_CRON=/etc/cron.d/df-stats
if [ -f /opt/dreamfactory/vendor/dreamfactory/df-scheduler/composer.json ]; then
  rm -f "$STATS_CRON" || true
else
  printf '%s\n' \
    '# Request statistics roll-up (written by docker-entrypoint.sh when df-scheduler is not installed)' \
    'SHELL=/bin/sh' \
    'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
    '*/5 * * * * www-data cd /opt/dreamfactory && php artisan df:stats rollup --scheduled >/dev/null 2>&1' \
    > "$STATS_CRON" && chmod 0644 "$STATS_CRON" \
    || echo "WARNING: could not write $STATS_CRON; request statistics are then stored while requests come in" >&2
fi

# start cron service for df-scheduler, the request statistics roll-up (/etc/cron.d/df-stats) and
# /etc/cron.d/df-trial on the trial image
service cron start

# Trial image: one best-effort heartbeat on EVERY container start (cron sends the hourly ones,
# /etc/cron.d/df-trial). It also carries the portal's signed revocation, so a revoked trial locks
# as soon as it is restarted. Detached in the background so it never delays boot (nginx is started
# right away; the heartbeat has a 3 s HTTP timeout and fails silently). Not gated on DF_TRIAL_TOKEN in
# the container environment: the token may live only in /opt/dreamfactory/.env (the package
# reads it from there and skips quietly when there is none). Runs as www-data so any file it
# creates under storage/ stays writable by php-fpm. Only when the dreamfactory/df-trial package
# is installed (a file test, no PHP), so the public image never shells out here.
if [ -f /opt/dreamfactory/vendor/dreamfactory/df-trial/composer.json ]; then
  echo "Sending trial heartbeat (background)"
  ( cd /opt/dreamfactory && runuser -u www-data -- php artisan df:trial heartbeat >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
fi

# start nginx as a child of this script, which stores the buffered request statistics when the container is stopped
/usr/sbin/nginx -g "daemon off;" &
NGINX_PID=$!

# Wait up to $1 seconds for nginx to end.
wait_for_nginx() {
  local i
  for ((i = 0; i < $1 * 10; i++)); do
    kill -0 "$NGINX_PID" 2>/dev/null || return 0
    sleep 0.1
  done
}

# docker stop: requests in progress finish, then everything recorded so far is stored. At most 10 seconds in all, the
# time Docker gives a container by default.
stop_container() {
  trap '' TERM INT QUIT
  kill -s QUIT "$NGINX_PID" 2>/dev/null || true
  wait_for_nginx 2
  ( cd /opt/dreamfactory && timeout -k 1 6 runuser -u www-data -- php artisan df:stats flush --all ) \
    </dev/null >/dev/null 2>&1 || true
  kill -s TERM "$NGINX_PID" 2>/dev/null || true
  wait_for_nginx 1
  exit 0
}
trap stop_container TERM INT QUIT
# nginx reloads its configuration on HUP and opens its logs again on USR1, as when it was the main process
trap 'kill -s HUP "$NGINX_PID" 2>/dev/null || true' HUP
trap 'kill -s USR1 "$NGINX_PID" 2>/dev/null || true' USR1

# a signal ends wait early, so it is called again while nginx runs; nginx's exit code is the container's
while :; do
  NGINX_EXIT=0
  wait "$NGINX_PID" || NGINX_EXIT=$?
  kill -0 "$NGINX_PID" 2>/dev/null || exit "$NGINX_EXIT"
done
