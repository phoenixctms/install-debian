#!/bin/bash

set -euo pipefail

if [ "$EUID" -ne 0 ]
  then echo "Please run as root"
  exit
fi

TAG=master
CONFIG_REPO=
TOKEN=

###read args
TAG=${1:-master}
CONFIG_REPO=${2:-}
TOKEN=${3:-}

XMS=2048m
XMX=4096m
XSS=512k
PERM=256m

ABORT_NOTE="Aborting before any services are stopped or /ctsms is changed."

die() {
  echo "ERROR: $*" >&2
  if [ -n "${ABORT_NOTE:-}" ]; then
    echo "$ABORT_NOTE" >&2
  fi
  exit 1
}

# One-level branch or tag name. Git allows "+", and forbids spaces, ~^:?*[, .., @{, and a trailing dot or .lock.
valid_git_ref() {
  local ref="$1" part
  [[ "$ref" =~ ^[A-Za-z0-9._/+-]+$ ]] || return 1
  [[ "$ref" == /* || "$ref" == */ || "$ref" == *//* || "$ref" == *..* || "$ref" == *@\{* || "$ref" == *. || "$ref" == *.lock ]] && return 1
  local IFS=/
  for part in $ref; do
    [[ -z "$part" || "$part" == .* || "$part" == *.lock ]] && return 1
  done
  return 0
}

urlencode_ref() {
  printf '%s' "$1" | sed -e 's|%|%25|g' -e 's|+|%2B|g' -e 's|/|%2F|g'
}

# HTTP status from a URL this host can reach. 000 if the request did not complete.
# raw.githubusercontent.com answers here; github.com and api.github.com do not.
# wget's exit status is authoritative: a quiet wgetrc, or a progress line split by
# terminal control sequences, can omit the "200" this used to scrape. -4 matches the
# IPv4 path that already works. --no-check-certificate matches the other downloads.
HTTP_STATUS_DETAIL=
http_status() {
  local url="$1"
  local token="${2:-}"
  local err parsed code status=0
  if [ -n "$token" ]; then
    err=$(wget -4 -v --timeout=30 --tries=2 --no-check-certificate --server-response --output-document=/dev/null --header "Authorization: token ${token}" "$url" 2>&1) || status=$?
  else
    err=$(wget -4 -v --timeout=30 --tries=2 --no-check-certificate --server-response --output-document=/dev/null "$url" 2>&1) || status=$?
  fi
  err=$(printf '%s\n' "$err" | tr -d '\r')
  parsed=$(printf '%s\n' "$err" | sed -n 's/.*HTTP\/[0-9.][0-9.]*[[:space:]]*\([0-9][0-9][0-9]\).*/\1/p' | tail -n 1)
  if [ -z "$parsed" ]; then
    parsed=$(printf '%s\n' "$err" | sed -n 's/.*awaiting response\.\.\.[[:space:]]*\([0-9][0-9][0-9]\).*/\1/p' | tail -n 1)
  fi
  if [ "$status" -eq 0 ]; then
    code=200
  elif [ -n "$parsed" ]; then
    code=$parsed
  elif [ "$status" -eq 8 ]; then
    code=404
  else
    code=000
  fi
  HTTP_CODE=$code
  if [ "$code" = "000" ]; then
    HTTP_STATUS_DETAIL=$(printf '%s\n' "$err" | tr '\n' ' ' | sed 's/[[:cntrl:]]//g; s/[[:space:]]\+/ /g; s/^ //; s/ $//')
    HTTP_STATUS_DETAIL=${HTTP_STATUS_DETAIL:0:400}
  else
    HTTP_STATUS_DETAIL=
  fi
}

# $1 status, $2 what was checked, $3 message when the object is missing
accept_http_code() {
  case "$1" in
    200) ;;
    404) die "$3" ;;
    401) die "GitHub rejected the token while checking ${2}." ;;
    000) die "Could not reach raw.githubusercontent.com to verify ${2}.${HTTP_STATUS_DETAIL:+ $HTTP_STATUS_DETAIL}" ;;
    *) die "GitHub returned HTTP ${1} while checking ${2}." ;;
  esac
}

# A file that is present on every branch and tag we ship for that repo.
sentinel_file() {
  case "$1" in
    phoenixctms/install-debian) printf '%s' upgrade.sh ;;
    phoenixctms/ctsms) printf '%s' pom.xml ;;
    *) printf '%s' README.md ;;
  esac
}

# $1 owner/repo, $2 ref, $3 token (optional), $4 role phrase such as "config repo" (optional)
require_github_ref() {
  local repo="$1"
  local ref="$2"
  local token="${3:-}"
  local role="${4:-}"
  local place file ref_code master_code missing_repo
  if [ -n "$role" ]; then
    place="${role} '${repo}'"
  else
    place="'${repo}'"
  fi
  file=$(sentinel_file "$repo")
  http_status "https://raw.githubusercontent.com/${repo}/${ref}/${file}" "$token"
  ref_code=$HTTP_CODE
  if [ "$ref_code" = "200" ]; then
    return
  fi
  if [ "$ref_code" = "404" ] && [ "$ref" != "master" ]; then
    http_status "https://raw.githubusercontent.com/${repo}/master/${file}" "$token"
    master_code=$HTTP_CODE
    if [ "$master_code" = "200" ]; then
      die "Branch or tag '${ref}' was not found in ${place}."
    fi
    if [ "$master_code" != "404" ]; then
      accept_http_code "$master_code" "$place" "Branch or tag '${ref}' was not found in ${place}."
    fi
  fi
  if [ -n "$token" ]; then
    missing_repo="Config repo '${repo}' was not found, or the token cannot read it."
  elif [ "$role" = "config repo" ]; then
    missing_repo="Config repo '${repo}' was not found on GitHub."
  else
    missing_repo="Repository '${repo}' was not found on GitHub."
  fi
  if [ "$ref_code" = "404" ]; then
    die "$missing_repo"
  fi
  accept_http_code "$ref_code" "$place" "$missing_repo"
}

# Non-master upgrades unpack refs/tags/$TAG. codeload.github.com is the same network as raw.githubusercontent.com.
require_ctsms_ref() {
  local code tree_code
  if [ "$TAG" = "master" ]; then
    require_github_ref "phoenixctms/ctsms" "master"
    return
  fi
  http_status "https://codeload.github.com/phoenixctms/ctsms/tar.gz/refs/tags/${TAG}"
  code=$HTTP_CODE
  case "$code" in
    200) ;;
    404)
      http_status "https://raw.githubusercontent.com/phoenixctms/ctsms/${TAG}/pom.xml"
      tree_code=$HTTP_CODE
      if [ "$tree_code" = "200" ]; then
        die "Tag '${TAG}' was not found in phoenixctms/ctsms. '${TAG}' exists there, but a non-master upgrade checks out tags/${TAG}, not a branch."
      fi
      if [ "$tree_code" != "404" ]; then
        accept_http_code "$tree_code" "tag '${TAG}' in phoenixctms/ctsms" "Tag '${TAG}' was not found in phoenixctms/ctsms."
      fi
      die "Tag '${TAG}' was not found in phoenixctms/ctsms."
      ;;
    000)
      # codeload did not answer; raw.githubusercontent.com is enough to know the ref exists.
      require_github_ref "phoenixctms/ctsms" "$TAG"
      ;;
    *) accept_http_code "$code" "tag '${TAG}' in phoenixctms/ctsms" "Tag '${TAG}' was not found in phoenixctms/ctsms." ;;
  esac
}

require_config_repo_ssh() {
  local key="$1"
  local err out detail
  err=$(mktemp)
  out=$(mktemp)
  if ! GIT_SSH_COMMAND="ssh -i ${key} -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts" \
      git ls-remote "git@github.com:${CONFIG_REPO}.git" "refs/heads/${TAG}" "refs/tags/${TAG}" >"$out" 2>"$err"; then
    if grep -qi "Repository not found" "$err"; then
      rm -f "$err" "$out"
      die "Config repo '${CONFIG_REPO}' was not found, or the deploy key cannot read it."
    fi
    if grep -qi "Permission denied" "$err"; then
      rm -f "$err" "$out"
      die "GitHub rejected the deploy key (${key}) for config repo '${CONFIG_REPO}'."
    fi
    if grep -qi "Host key verification failed" "$err"; then
      rm -f "$err" "$out"
      die "GitHub host key verification failed while reading config repo '${CONFIG_REPO}'. Run /ctsms/setup-config-deploy-key.sh."
    fi
    detail=$(tr '\n' ' ' < "$err")
    rm -f "$err" "$out"
    die "Could not read config repo '${CONFIG_REPO}' over SSH. ${detail}"
  fi
  if [ ! -s "$out" ]; then
    rm -f "$err" "$out"
    die "Branch or tag '${TAG}' was not found in config repo '${CONFIG_REPO}'."
  fi
  rm -f "$err" "$out"
}

require_upgrade_sources() {
  if ! valid_git_ref "$TAG"; then
    die "Branch or tag '${TAG}' is not a valid git ref."
  fi
  if [ -n "$CONFIG_REPO" ] && [[ ! "$CONFIG_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    die "Config repo '${CONFIG_REPO}' must look like OWNER/repo."
  fi
  echo "Verifying branch or tag '${TAG}' ..."
  require_github_ref "phoenixctms/install-debian" "$TAG"
  require_github_ref "phoenixctms/master-data" "$TAG"
  require_github_ref "phoenixctms/bulk-processor" "$TAG"
  require_ctsms_ref
  if [ -z "$CONFIG_REPO" ]; then
    require_github_ref "phoenixctms/config-default" "$TAG" "" "config repo"
  elif [ -n "$TOKEN" ]; then
    require_github_ref "$CONFIG_REPO" "$TAG" "$TOKEN" "config repo"
  fi
}

###verify branch and config repo before stopping services or replacing /ctsms
require_upgrade_sources

###fetch config before wiping /ctsms: public default | PAT (TOKEN set) | SSH deploy key (CONFIG_REPO set, TOKEN empty)
CONFIG_FROM_TAR=
CONFIG_FROM_DIR=
CONFIG_TMP_DIR=
if [ -z "$CONFIG_REPO" ]; then
  wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/config-default/tar.gz/$TAG -O /ctsms/config.tar.gz
  CONFIG_FROM_TAR=1
elif [ -n "$TOKEN" ]; then
  wget -4 --no-verbose --no-check-certificate --header "Authorization: token $TOKEN" --content-disposition https://codeload.github.com/$CONFIG_REPO/tar.gz/$TAG -O /ctsms/config.tar.gz
  CONFIG_FROM_TAR=1
else
  KEY="${CTSMS_CONFIG_SSH_KEY:-/root/.ssh/ctsms_config_deploy}"
  if [ ! -f "$KEY" ]; then
    echo "CONFIG_REPO is set without TOKEN, but deploy key not found: $KEY" >&2
    echo "Run /ctsms/setup-config-deploy-key.sh (as your normal user; it will sudo) and add the public key as a read-only GitHub deploy key, or pass a TOKEN for PAT mode." >&2
    exit 1
  fi
  if ! command -v git >/dev/null 2>&1 || ! command -v ssh >/dev/null 2>&1; then
    apt-get -q -y -o=Dpkg::Use-Pty=0 install git openssh-client
  fi
  require_config_repo_ssh "$KEY"
  CONFIG_TMP_DIR="$(mktemp -d)"
  chmod 700 "$CONFIG_TMP_DIR"
  GIT_SSH_COMMAND="ssh -i $KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts" \
    git clone --depth 1 --branch "$TAG" "git@github.com:${CONFIG_REPO}.git" "$CONFIG_TMP_DIR/ctsms-config"
  CONFIG_FROM_DIR=1
fi

###stop services
systemctl stop cron
systemctl stop apache2
if [ -f /etc/default/tomcat10 ]; then
  systemctl stop tomcat10
else
  systemctl stop tomcat9
fi

###logs and bulk-processor working folders live outside /ctsms, so the re-creation below keeps them:
###/var/log/ctsms (dbtool.log of cron, install/upgrade logs) and /var/lib/ctsms/bulk_processor/<project> (signup uploads, signup and ETL logs).
###the signup runs as www-data, so the bulk-processor folder stays world-writable like the former /ctsms/bulk_processor/output.
mkdir -p /var/log/ctsms /var/lib/ctsms/bulk_processor
chown ctsms:ctsms /var/log/ctsms /var/lib/ctsms /var/lib/ctsms/bulk_processor
chmod 755 /var/log/ctsms /var/lib/ctsms
chmod 777 /var/lib/ctsms/bulk_processor
#one-time move of what an older version kept in /ctsms (an entry whose name exists in the new place already is left alone):
for OLD_FILE in /ctsms/dbtool.log /ctsms/dbtool.log.*; do
  if [ -f "$OLD_FILE" ] && [ ! -e "/var/log/ctsms/$(basename "$OLD_FILE")" ]; then
    mv "$OLD_FILE" /var/log/ctsms/
    echo "$OLD_FILE moved to /var/log/ctsms"
  fi
done
if [ -d /ctsms/bulk_processor/output ] && [ ! -L /ctsms/bulk_processor/output ]; then
  for OLD_FILE in /ctsms/bulk_processor/output/*; do
    if [ -e "$OLD_FILE" ] && [ ! -e "/var/lib/ctsms/bulk_processor/$(basename "$OLD_FILE")" ]; then
      mv "$OLD_FILE" /var/lib/ctsms/bulk_processor/
      echo "$OLD_FILE moved to /var/lib/ctsms/bulk_processor"
    fi
  done
fi
OLD_FILE=
#tomcat runs the bulk-processor jobs, so its sandbox (ReadWritePaths of the drop-in installed by install.sh) follows the working folders:
if [ -f /etc/systemd/system/tomcat10.service.d/ctsms.conf ]; then
  wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/tomcat/ctsms.conf -O /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp
  chmod 644 /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp
  mv -f /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp /etc/systemd/system/tomcat10.service.d/ctsms.conf
  systemctl daemon-reload
fi

###re-create /ctsms directory with default-config and master-data
if [ -n "$CONFIG_FROM_TAR" ]; then
  mv /ctsms/config.tar.gz /tmp/config.tar.gz
fi
mv /ctsms/external_files /tmp/external_files/
# the secrets are kept like the external files (mv keeps owner and modes), in a private staging directory:
SECRETS_STAGING=
if [ -d /ctsms/secrets ] && [ ! -L /ctsms/secrets ]; then
  SECRETS_STAGING=$(mktemp -d /tmp/ctsms-secrets.XXXXXX)
  mv /ctsms/secrets "$SECRETS_STAGING/secrets"
  echo "secrets kept in $SECRETS_STAGING/secrets during the upgrade"
fi
POM_FILE="/ctsms/build/ctsms/pom.xml"
UUID=
if [ -f "$POM_FILE" ]; then
    UUID=$(sed -n "s/^\s*<application\.uuid>\([^<]\+\)<\/application\.uuid>\s*$/\1/p" "$POM_FILE")
fi
if [ -z "$UUID" ]; then
    echo "WARN: Valid UUID not found in $POM_FILE. Generating a fresh UUID..." >&2
    UUID=$(cat /proc/sys/kernel/random/uuid)
fi
rm /ctsms/ -rf
mkdir /ctsms
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/dbtool.sh -O /ctsms/dbtool.sh
chown ctsms:ctsms /ctsms/dbtool.sh
chmod 755 /ctsms/dbtool.sh
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/clearcache.sh -O /ctsms/clearcache.sh
chown ctsms:ctsms /ctsms/clearcache.sh
chmod 755 /ctsms/clearcache.sh
if [ -n "$CONFIG_FROM_TAR" ]; then
  mv /tmp/config.tar.gz /ctsms/config.tar.gz
  tar -zxvf /ctsms/config.tar.gz -C /ctsms --strip-components 1
  rm /ctsms/config.tar.gz -f
elif [ -n "$CONFIG_FROM_DIR" ]; then
  rm -rf "$CONFIG_TMP_DIR/ctsms-config/.git"
  cp -a "$CONFIG_TMP_DIR/ctsms-config/." /ctsms/
  rm -rf "$CONFIG_TMP_DIR"
fi
if [ -f /ctsms/install/environment ]; then
  source /ctsms/install/environment
fi
sed -r -i "s/-Xms[^ ]+/-Xms$XMS/" /ctsms/dbtool.sh
sed -r -i "s/-Xmx[^ ]+/-Xmx$XMX/" /ctsms/dbtool.sh
sed -r -i "s/-Xss[^ ]+/-Xss$XSS/" /ctsms/dbtool.sh
sed -r -i "s/-XX:ReservedCodeCacheSize=[^ ]+/-XX:ReservedCodeCacheSize=$PERM/" /ctsms/dbtool.sh
if [ -f /etc/default/tomcat10 ]; then
  sed -r -i "s/^JAVA_OPTS.+/JAVA_OPTS=\"-server -Djava.awt.headless=true --add-opens=java.base\/java.lang=ALL-UNNAMED --add-opens=java.base\/java.util=ALL-UNNAMED --add-opens=java.sql\/java.sql=ALL-UNNAMED -XX:-UseBASE64Intrinsics -Xms$XMS -Xmx$XMX -Xss$XSS -XX:+UseParallelGC -XX:MaxGCPauseMillis=1500 -XX:GCTimeRatio=9 -XX:ReservedCodeCacheSize=$PERM\"/" /etc/default/tomcat10
else
  sed -r -i "s/^JAVA_OPTS.+/JAVA_OPTS=\"-server -Djava.awt.headless=true --add-opens=java.base\/java.lang=ALL-UNNAMED --add-opens=java.base\/java.util=ALL-UNNAMED --add-opens=java.sql\/java.sql=ALL-UNNAMED -XX:-UseBASE64Intrinsics -Xms$XMS -Xmx$XMX -Xss$XSS -XX:+UseParallelGC -XX:MaxGCPauseMillis=1500 -XX:GCTimeRatio=9 -XX:ReservedCodeCacheSize=$PERM\"/" /etc/default/tomcat9
fi
wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/master-data/tar.gz/$TAG -O /ctsms/master-data.tar.gz
mkdir /ctsms/master_data
tar -zxvf /ctsms/master-data.tar.gz -C /ctsms/master_data --strip-components 1
rm /ctsms/master-data.tar.gz -f
chown ctsms:ctsms /ctsms -R
chmod 775 /ctsms
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/update -O /ctsms/update
chmod 755 /ctsms/update
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/setup-config-deploy-key.sh -O /ctsms/setup-config-deploy-key.sh
chmod 755 /ctsms/setup-config-deploy-key.sh
rm /ctsms/external_files/ -rf
mv /tmp/external_files /ctsms/
# only the secrets this upgrade saved:
if [ -n "$SECRETS_STAGING" ] && [ -d "$SECRETS_STAGING/secrets" ] && [ ! -L "$SECRETS_STAGING/secrets" ]; then
  rm /ctsms/secrets/ -rf
  mv "$SECRETS_STAGING/secrets" /ctsms/secrets
  rmdir "$SECRETS_STAGING"
fi
###secrets (cron JWTs, passwords): for ctsms and its group (tomcat, and apache for the signup web app), files ctsms:ctsms 0640;
###cron/ (JWTs of the cron users), departments/ (site passwords of the account creator) and signup/ (credentials of the
###signup users) are group-writable (setgid), so tomcat can update their secrets after a password change in the UI. The trade-off: every member of group ctsms (tomcat,
###apache) can read and replace them; tomcat sees every password at login and issues job JWTs anyway.
###The secrets directory itself (database_password) stays read-only for the group.
mkdir -p /ctsms/secrets/cron /ctsms/secrets/departments /ctsms/secrets/signup
chown ctsms:ctsms /ctsms/secrets /ctsms/secrets/cron /ctsms/secrets/departments /ctsms/secrets/signup
chmod 750 /ctsms/secrets
chmod 2770 /ctsms/secrets/cron /ctsms/secrets/departments /ctsms/secrets/signup
find /ctsms/secrets/cron /ctsms/secrets/departments /ctsms/secrets/signup -type f -exec chgrp ctsms {} + -exec chmod 640 {} +
for TOMCAT_DEFAULT in /etc/default/tomcat10 /etc/default/tomcat9; do
  if [ -f "$TOMCAT_DEFAULT" ] && ! grep -q '^CTSMS_SECRETS=' "$TOMCAT_DEFAULT"; then
    echo 'CTSMS_SECRETS=/ctsms/secrets' >>"$TOMCAT_DEFAULT"
  fi
done

###database password in the secret store: once the config refers to it (database_password=secret:database_password),
###an installation without the secret gets a new random password now, while tomcat, apache and cron are stopped
if grep -q '^database_password *= *secret:database_password' /ctsms/properties/ctsms-applicationcontext.properties 2>/dev/null     && [ ! -f /ctsms/secrets/database_password ]; then
  DATABASE_PASSWORD=$(head -c 1024 /dev/urandom | tr -dc 'A-Za-z0-9')
  DATABASE_PASSWORD=${DATABASE_PASSWORD:0:32}
  sudo -u postgres psql postgres -c "ALTER USER ctsms WITH PASSWORD '$DATABASE_PASSWORD';"
  (umask 077 && printf '%s' "$DATABASE_PASSWORD" >/ctsms/secrets/database_password)
  unset DATABASE_PASSWORD
  echo "new database password stored as secret database_password"
fi
if [ -f /ctsms/secrets/database_password ]; then
  chown ctsms:ctsms /ctsms/secrets/database_password
  chmod 640 /ctsms/secrets/database_password
fi

###build phoenix
mkdir /ctsms/build
cd /ctsms/build
# github.com does not answer from this network. codeload is on the same network as raw.githubusercontent.com.
wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/ctsms/tar.gz/$TAG -O /ctsms/build/ctsms.tar.gz
mkdir -p /ctsms/build/ctsms
tar -xzf /ctsms/build/ctsms.tar.gz -C /ctsms/build/ctsms --strip-components 1
rm -f /ctsms/build/ctsms.tar.gz
cd /ctsms/build/ctsms
VERSION=$(grep -oP '<application.version>\K[^<]+' /ctsms/build/ctsms/pom.xml)
[ -z "$VERSION" ] && { echo "ERROR: Could not read version from pom.xml"; exit 1; }
if git rev-parse --short HEAD >/dev/null 2>&1; then
  COMMIT=$(git rev-parse --short HEAD)
else
  COMMIT="$TAG"
fi
sed -r -i "s/<application.version>([^<]+)<\/application.version>/<application.version>\1 [$COMMIT]<\/application.version>/" /ctsms/build/ctsms/pom.xml
if [ -z "$UUID" ] || [ "$UUID" = "test" ]; then
  UUID=$(cat /proc/sys/kernel/random/uuid)
fi
sed -r -i "s/<application\.uuid>(test)?<\/application\.uuid>/<application.uuid>$UUID<\/application.uuid>/" /ctsms/build/ctsms/pom.xml
mvn install -DskipTests --no-transfer-progress -c
if [ ! -f /ctsms/build/ctsms/web/target/ctsms-$VERSION.war ]; then
  # maybe we have more luck with dependency download on a 2nd try:
  mvn install -DskipTests --no-transfer-progress -c
fi
if [ ! -f /ctsms/build/ctsms/web/target/ctsms-$VERSION.war ]; then
  echo "ERROR: Build failed, aborting."
  exit 1
fi
mvn -f core/pom.xml org.andromda.maven.plugins:andromdapp-maven-plugin:schema -Dtasks=create --no-transfer-progress -c
mvn -f core/pom.xml org.andromda.maven.plugins:andromdapp-maven-plugin:schema -Dtasks=drop --no-transfer-progress -c

###install or remove packages
#apt-get -q -y -o=Dpkg::Use-Pty=0 install postgresql-plperl-17
if ! dpkg-query -W -f='${Status}' libgd-perl 2>/dev/null | grep -q 'install ok installed'; then
  # optional (signup FILE image thumbnails), so a failed install does not abort the upgrade:
  apt-get -q -y -o=Dpkg::Use-Pty=0 install libgd-perl || echo "WARN: libgd-perl could not be installed, the signup shows no image thumbnails." >&2
fi
if ! dpkg-query -W -f='${Status}' libspreadsheet-parsexlsx-perl 2>/dev/null | grep -q 'install ok installed'; then
  apt-get -q -y -o=Dpkg::Use-Pty=0 install libspreadsheet-parsexlsx-perl
fi
sudo -u postgres psql ctsms < /ctsms/build/ctsms/core/db/dbtool.sql

###apply database changes
sudo -u ctsms psql -U ctsms ctsms < /ctsms/build/ctsms/core/db/schema-up-$TAG.sql

###apply additional database changes from config (optional)
for sql in /ctsms/install/sql/*.sql; do
  if [ -f "$sql" ]; then
    echo "Applying $sql ..."
    sudo -u ctsms psql -U ctsms ctsms < "$sql"
  fi
done

###deploy .war
if [ -f /etc/default/tomcat10 ]; then
  /usr/share/java/jakartaee-migration-1.0.8/bin/migrate.sh /ctsms/build/ctsms/web/target/ctsms-$VERSION.war /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war
  chmod 755 /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war
  rm /var/lib/tomcat10/webapps/ROOT/ -rf
  cp /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war /var/lib/tomcat10/webapps/ROOT.war
  systemctl start tomcat10
else
  chmod 755 /ctsms/build/ctsms/web/target/ctsms-$VERSION.war
  rm /var/lib/tomcat9/webapps/ROOT/ -rf
  cp /ctsms/build/ctsms/web/target/ctsms-$VERSION.war /var/lib/tomcat9/webapps/ROOT.war
  systemctl start tomcat9
fi

###update bulk-processor
wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/bulk-processor/tar.gz/$TAG -O /ctsms/bulk-processor.tar.gz
mkdir -p /ctsms/bulk_processor
tar -zxvf /ctsms/bulk-processor.tar.gz -C /ctsms/bulk_processor --strip-components 1
perl /ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/minify.pl --folder=/ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/Signup
chown ctsms:ctsms /ctsms/bulk_processor -R
chmod 755 /ctsms/bulk_processor -R
rm /ctsms/bulk-processor.tar.gz -f
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/ecrfdataexport.sh -O /ctsms/ecrfdataexport.sh
chown ctsms:ctsms /ctsms/ecrfdataexport.sh
chmod 755 /ctsms/ecrfdataexport.sh
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/ecrfdataimport.sh -O /ctsms/ecrfdataimport.sh
chown ctsms:ctsms /ctsms/ecrfdataimport.sh
chmod 755 /ctsms/ecrfdataimport.sh
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/inquirydataexport.sh -O /ctsms/inquirydataexport.sh
chown ctsms:ctsms /ctsms/inquirydataexport.sh
chmod 755 /ctsms/inquirydataexport.sh
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/inquirydataimport.sh -O /ctsms/inquirydataimport.sh
chown ctsms:ctsms /ctsms/inquirydataimport.sh
chmod 755 /ctsms/inquirydataimport.sh

###update permissions and criterions
sudo -u ctsms /ctsms/dbtool.sh -icp /ctsms/master_data/criterion_property_definitions.csv
sudo -u ctsms /ctsms/dbtool.sh -ipd /ctsms/master_data/permission_definitions.csv
sudo -u ctsms /ctsms/dbtool.sh -imifv /ctsms/master_data/mime.types -e ISO-8859-1
/ctsms/clearcache.sh

###per-site cron files -> secret store and site jobs (ctsms 1.9.1 department module):
#the per-site cron files ran dbtool with the password of the site's cron user. The cron user's JWT is stored as
#secret cron/<site> instead, the job dispatcher runs the jobs of all sites with it (global cron lines with -asd cron),
#and the other per-site lines became site jobs (created by the config's install/sql). A file whose credentials fail
#is kept (the dispatcher skips a site without secret, so nothing runs twice).
#the value of a cron command option (-u/-p), also when quoted ("..." or '...'), without running the command:
cron_option_value() {
  printf '%s\n' "$2" | awk -v OPT="$1" '{ for (i = 1; i <= NF; i++) if ($i == OPT && i < NF) { v = $(i + 1); q = substr(v, 1, 1); if (q == "\"" || q == "'\''") { while (length(v) < 2 || substr(v, length(v), 1) != q) { if (i + 2 > NF) break; i++; v = v " " $(i + 1) } v = substr(v, 2, length(v) - 2) } print v; exit } }'
}
for CRON_FILE in /etc/cron.d/*; do
  SITE=$(basename "$CRON_FILE")
  if [ "$SITE" = "ctsms" ] || [ ! -f "$CRON_FILE" ]; then
    continue
  fi
  #cron ignores a file whose name has other characters than letters, digits, - and _ (e.g. a copy like mysite.bak or
  #mysite.disabled): it never ran, so it is no site and stays as it is:
  case "$SITE" in
    *[!A-Za-z0-9_-]*)
      continue
      ;;
  esac
  #no match is no error (set -e):
  CRON_LINE=$(grep -h -- "/ctsms/dbtool.sh -rdj -u " "$CRON_FILE" | grep -v "^\s*#" | head -n 1 || true)
  if [ -z "$CRON_LINE" ]; then
    continue
  fi
  CRON_USER=$(cron_option_value -u "$CRON_LINE")
  CRON_PASSWORD=$(cron_option_value -p "$CRON_LINE")
  #the password goes in through stdin, not the command line:
  if printf '%s\n' "$CRON_PASSWORD" | sudo -u ctsms /ctsms/dbtool.sh -cjwt "cron/$SITE" -u "$CRON_USER" >/dev/null 2>&1; then
    echo "$CRON_FILE: JWT of cron user $CRON_USER stored as secret cron/$SITE, file removed"
    rm -f "$CRON_FILE"
  elif [ -f "/ctsms/secrets/cron/$SITE" ]; then
    #a secret of the site exists already (e.g. from an earlier upgrade): the job dispatcher runs the site with it, so the file
    #is disabled (cron ignores file names with a dot), not run beside it:
    mv -f "$CRON_FILE" "$CRON_FILE.disabled"
    echo "WARNING: $CRON_FILE: JWT of cron user $CRON_USER could not be stored, the existing secret cron/$SITE is used - file disabled as $CRON_FILE.disabled"
  else
    echo "WARNING: $CRON_FILE: JWT of cron user $CRON_USER could not be stored (wrong password?), file kept - run dbtool -cjwt cron/$SITE -u $CRON_USER and remove it"
  fi
done
CRON_USER=
CRON_PASSWORD=
#the JWT secrets stored above are read and updated by tomcat through the group:
find /ctsms/secrets/cron -type f -exec chgrp ctsms {} + -exec chmod 640 {} +

###setup cron
chmod +rwx /ctsms/install/install_cron.sh
/ctsms/install/install_cron.sh

###setup logrotate (on every upgrade, so a changed log path reaches existing installs)
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/logrotate/ctsms -O /etc/logrotate.d/ctsms
chown root:root /etc/logrotate.d/ctsms
chmod 644 /etc/logrotate.d/ctsms

###journal: tomcat's console output (the ctsms application log) goes to the systemd journal; keep it up to 3 years.
###MaxRetentionSec is only an upper limit, the size cap decides how far back the journal reaches: JOURNAL_MAX_USE of the
###config's install/environment (e.g. 20G), else journald's default (10% of the file system, at most 4G).
JOURNAL_CONF_TMP=$(mktemp)
{
  echo '[Journal]'
  echo 'Storage=persistent'
  echo 'MaxRetentionSec=3year'
  if [ -n "${JOURNAL_MAX_USE:-}" ]; then
    if ! [[ "$JOURNAL_MAX_USE" =~ ^[0-9]+[KMGT]?$ ]]; then
      echo "ERROR: JOURNAL_MAX_USE '$JOURNAL_MAX_USE' is no size like 20G." >&2
      rm -f "$JOURNAL_CONF_TMP"
      exit 1
    fi
    echo "SystemMaxUse=$JOURNAL_MAX_USE"
  fi
} >"$JOURNAL_CONF_TMP"
mkdir -p /etc/systemd/journald.conf.d
install -o root -g root -m 644 "$JOURNAL_CONF_TMP" /etc/systemd/journald.conf.d/ctsms.conf
rm -f "$JOURNAL_CONF_TMP"
systemctl restart systemd-journald

### Setup kernel tuning via sysctl.d
cp /ctsms/install/sysctl/99-ctsms.conf /etc/sysctl.d/99-ctsms.conf
chown root:root /etc/sysctl.d/99-ctsms.conf
chmod 644 /etc/sysctl.d/99-ctsms.conf
sysctl -p /etc/sysctl.d/99-ctsms.conf

###apache2 conf from config (vhosts are left as they are)
#ctsms_fcgid: mod_fcgid limits of the signup web app; zz_ctsms_security: response headers, no server version
install_apache_conf() {
  # copy next to the destination and rename, so a failed copy leaves the enabled conf intact
  local name="$1"
  local tmp="/etc/apache2/conf-available/.$name.conf.tmp"
  if ! cp "/ctsms/install/apache/$name.conf" "$tmp"; then
    rm -f "$tmp"
    exit 1
  fi
  chown root:root "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "/etc/apache2/conf-available/$name.conf"
  a2enconf "$name"
}
if [ -f /ctsms/install/apache/ctsms_fcgid.conf ]; then
  install_apache_conf ctsms_fcgid
fi
if [ -f /ctsms/install/apache/zz_ctsms_security.conf ]; then
  a2enmod headers
  install_apache_conf zz_ctsms_security
fi
#a conf that does not load would keep apache down: say so here, the start below then fails
if ! apache2ctl configtest; then
  echo "ERROR: the apache configuration has errors (see above), apache will not start." >&2
fi

###ready (restart: the running tomcat was started before the permissions were updated)
if [ -f /etc/default/tomcat10 ]; then
  systemctl restart tomcat10
else
  systemctl restart tomcat9
fi
systemctl start apache2
#systemctl start cron
echo "Phoenix CTMS $VERSION [$COMMIT] update finished."