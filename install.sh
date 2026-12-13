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

ABORT_NOTE="Aborting the install."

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

# Non-master installs unpack refs/tags/$TAG. codeload.github.com is the same network as raw.githubusercontent.com.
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
        die "Tag '${TAG}' was not found in phoenixctms/ctsms. '${TAG}' exists there, but a non-master install checks out tags/${TAG}, not a branch."
      fi
      if [ "$tree_code" != "404" ]; then
        accept_http_code "$tree_code" "tag '${TAG}' in phoenixctms/ctsms" "Tag '${TAG}' was not found in phoenixctms/ctsms."
      fi
      die "Tag '${TAG}' was not found in phoenixctms/ctsms."
      ;;
    000)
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

###install some general packages
apt-get -q -o=Dpkg::Use-Pty=0 update
#apt-get -q -y -o=Dpkg::Use-Pty=0 install open-vm-tools
#apt-get -q -y -o=Dpkg::Use-Pty=0 install net-tools
#apt-get -q -y -o=Dpkg::Use-Pty=0 install mc htop pg_activity
apt-get -q -y -o=Dpkg::Use-Pty=0 install sudo wget curl lsb-release gnupg

###verify branch and config repo before creating users or fetching sources
require_upgrade_sources
if [ -n "$CONFIG_REPO" ] && [ -z "$TOKEN" ]; then
  KEY="${CTSMS_CONFIG_SSH_KEY:-/root/.ssh/ctsms_config_deploy}"
  if [ ! -f "$KEY" ]; then
    die "CONFIG_REPO is set without TOKEN, but deploy key not found: ${KEY}. Run /ctsms/setup-config-deploy-key.sh (as your normal user; it will sudo) and add the public key as a read-only GitHub deploy key, or pass a TOKEN for PAT mode."
  fi
  if ! command -v git >/dev/null 2>&1 || ! command -v ssh >/dev/null 2>&1; then
    apt-get -q -y -o=Dpkg::Use-Pty=0 install git openssh-client
  fi
  require_config_repo_ssh "$KEY"
fi

###sync time
apt-get -q -y -o=Dpkg::Use-Pty=0 install openntpd
ntpd -s

###create 'ctsms' user
useradd ctsms
# -p '*' --groups sudo

###logs and bulk-processor working folders live outside /ctsms, so an upgrade (which re-creates /ctsms) keeps them:
###/var/log/ctsms (dbtool.log of cron, install/upgrade logs) and /var/lib/ctsms/bulk_processor/<project> (signup uploads, signup and ETL logs).
###the signup runs as www-data, so the bulk-processor folder is world-writable.
mkdir -p /var/log/ctsms /var/lib/ctsms/bulk_processor
chown ctsms:ctsms /var/log/ctsms /var/lib/ctsms /var/lib/ctsms/bulk_processor
chmod 755 /var/log/ctsms /var/lib/ctsms
chmod 777 /var/lib/ctsms/bulk_processor

###prepare /ctsms directory with default-config and master-data
mkdir /ctsms
rm /ctsms/bulk_processor/ -rf
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/dbtool.sh -O /ctsms/dbtool.sh
chown ctsms:ctsms /ctsms/dbtool.sh
chmod 755 /ctsms/dbtool.sh
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/clearcache.sh -O /ctsms/clearcache.sh
chown ctsms:ctsms /ctsms/clearcache.sh
chmod 755 /ctsms/clearcache.sh
###config: public default | PAT (TOKEN set) | SSH deploy key (CONFIG_REPO set, TOKEN empty)
if [ -z "$CONFIG_REPO" ]; then
  wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/config-default/tar.gz/$TAG -O /ctsms/config.tar.gz
  tar -zxvf /ctsms/config.tar.gz -C /ctsms --strip-components 1
  rm /ctsms/config.tar.gz -f
elif [ -n "$TOKEN" ]; then
  wget -4 --no-verbose --no-check-certificate --header "Authorization: token $TOKEN" --content-disposition https://codeload.github.com/$CONFIG_REPO/tar.gz/$TAG -O /ctsms/config.tar.gz
  tar -zxvf /ctsms/config.tar.gz -C /ctsms --strip-components 1
  rm /ctsms/config.tar.gz -f
else
  KEY="${CTSMS_CONFIG_SSH_KEY:-/root/.ssh/ctsms_config_deploy}"
  if [ ! -f "$KEY" ]; then
    echo "CONFIG_REPO is set without TOKEN, but deploy key not found: $KEY" >&2
    echo "Run /ctsms/setup-config-deploy-key.sh (as your normal user; it will sudo) and add the public key as a read-only GitHub deploy key, or pass a TOKEN for PAT mode." >&2
    exit 1
  fi
  apt-get -q -y -o=Dpkg::Use-Pty=0 install git openssh-client
  CONFIG_TMP_DIR="$(mktemp -d)"
  chmod 700 "$CONFIG_TMP_DIR"
  GIT_SSH_COMMAND="ssh -i $KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts" \
    git clone --depth 1 --branch "$TAG" "git@github.com:${CONFIG_REPO}.git" "$CONFIG_TMP_DIR/ctsms-config"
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
wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/master-data/tar.gz/$TAG -O /ctsms/master-data.tar.gz
rm /ctsms/master_data -rf
mkdir /ctsms/master_data
tar -zxvf /ctsms/master-data.tar.gz -C /ctsms/master_data --strip-components 1
rm /ctsms/master-data.tar.gz -f
chown ctsms:ctsms /ctsms -R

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
chmod 775 /ctsms
chmod 775 /ctsms/external_files -R
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/update -O /ctsms/update
chmod 755 /ctsms/update
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/setup-config-deploy-key.sh -O /ctsms/setup-config-deploy-key.sh
chmod 755 /ctsms/setup-config-deploy-key.sh

###install OpenJDK 17
#apt-get -q -y -o=Dpkg::Use-Pty=0 install wget apt-transport-https gpg
#wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor | tee /etc/apt/trusted.gpg.d/adoptium.gpg > /dev/null
#echo "deb https://packages.adoptium.net/artifactory/deb $(awk -F= '/^VERSION_CODENAME/{print$2}' /etc/os-release) main" | tee /etc/apt/sources.list.d/adoptium.list
#apt update
#apt-get -q -y -o=Dpkg::Use-Pty=0 install temurin-17-jdk

###install OpenJDK 21
apt-get -q -y -o=Dpkg::Use-Pty=0 install default-jdk

###install tomcat10
apt-get -q -y -o=Dpkg::Use-Pty=0 install libservlet3.1-java tomcat10
systemctl stop tomcat10
#allow tomcat writing to /ctsms/external_files:
usermod --append --groups ctsms tomcat
#allow ctsms user to load jars from exploded .war:
usermod --append --groups tomcat,adm ctsms
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/tomcat/workers.properties -O /etc/tomcat10/workers.properties
chown root:tomcat /etc/tomcat10/workers.properties
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/tomcat/server.xml -O /etc/tomcat10/server.xml
chown root:tomcat /etc/tomcat10/server.xml
chmod 640 /etc/tomcat10/workers.properties
chmod 770 /var/log/tomcat10
if [ -n "$(ls -A /var/log/tomcat10/)" ]; then
    chmod g+w /var/log/tomcat10/*
fi
chmod 775 /var/lib/tomcat10/webapps
sed -r -i "s/^JAVA_OPTS.+/JAVA_OPTS=\"-server -Djava.awt.headless=true --add-opens=java.base\/java.lang=ALL-UNNAMED --add-opens=java.base\/java.util=ALL-UNNAMED --add-opens=java.sql\/java.sql=ALL-UNNAMED -XX:-UseBASE64Intrinsics -Xms$XMS -Xmx$XMX -Xss$XSS -XX:+UseParallelGC -XX:MaxGCPauseMillis=1500 -XX:GCTimeRatio=9 -XX:ReservedCodeCacheSize=$PERM\"/" /etc/default/tomcat10
echo 'CTSMS_PROPERTIES=/ctsms/properties' >>/etc/default/tomcat10
echo 'CTSMS_JAVA=/ctsms/java' >>/etc/default/tomcat10
echo 'CTSMS_SECRETS=/ctsms/secrets' >>/etc/default/tomcat10
mkdir /etc/systemd/system/tomcat10.service.d
chmod 755 /etc/systemd/system/tomcat10.service.d
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/tomcat/ctsms.conf -O /etc/systemd/system/tomcat10.service.d/ctsms.conf
chmod 644 /etc/systemd/system/tomcat10.service.d/ctsms.conf
systemctl daemon-reload
systemctl start tomcat10
wget -4 --no-verbose --no-check-certificate https://raw.githubusercontent.com/phoenixctms/install-debian/$TAG/tomcat/jakartaee-migration-1.0.8-bin.tar.gz -O /ctsms/jakartaee-migration-1.0.8-bin.tar.gz
tar -xvzf /ctsms/jakartaee-migration-1.0.8-bin.tar.gz -C /usr/share/java

###build phoenix
apt-get -q -y -o=Dpkg::Use-Pty=0 install git maven
rm /ctsms/build/ -rf
mkdir /ctsms/build
cd /ctsms/build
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
UUID=$(cat /proc/sys/kernel/random/uuid)
sed -r -i "s/<application\.uuid><\/application\.uuid>/<application.uuid>$UUID<\/application.uuid>/" /ctsms/build/ctsms/pom.xml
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

###install postgres 17
apt-get -q -y -o=Dpkg::Use-Pty=0 install postgresql postgresql-plperl
###database password: random, kept in the secret store as database_password (the config refers to it with
###secret:database_password); readable by tomcat and the signup web app through the ctsms group
DATABASE_PASSWORD=$(head -c 1024 /dev/urandom | tr -dc 'A-Za-z0-9')
DATABASE_PASSWORD=${DATABASE_PASSWORD:0:32}
sudo -u postgres psql postgres -c "CREATE USER ctsms WITH PASSWORD '$DATABASE_PASSWORD';"
(umask 077 && printf '%s' "$DATABASE_PASSWORD" >/ctsms/secrets/database_password)
chown ctsms:ctsms /ctsms/secrets/database_password
chmod 640 /ctsms/secrets/database_password
unset DATABASE_PASSWORD
sudo -u postgres psql postgres -c "CREATE DATABASE ctsms;"
sudo -u postgres psql postgres -c "GRANT ALL PRIVILEGES ON DATABASE ctsms to ctsms;"
sudo -u postgres psql postgres -c "ALTER DATABASE ctsms OWNER TO ctsms;"
sudo -u postgres psql ctsms < /ctsms/build/ctsms/core/db/dbtool.sql
sudo -u ctsms psql -U ctsms ctsms < /ctsms/build/ctsms/core/db/schema-create.sql
sudo -u ctsms psql -U ctsms ctsms < /ctsms/build/ctsms/core/db/index-create.sql
sudo -u ctsms psql -U ctsms ctsms < /ctsms/build/ctsms/core/db/schema-set-version.sql

###apply additional database changes from config (optional)
for sql in /ctsms/install/sql/*.sql; do
  if [ -f "$sql" ]; then
    echo "Applying $sql ..."
    sudo -u ctsms psql -U ctsms ctsms < "$sql"
  fi
done

sed -r -i "s|#*join_collapse_limit.*|join_collapse_limit = 1|" /etc/postgresql/17/main/postgresql.conf
systemctl restart postgresql

###enable ssh and database remote access
#apt-get -q -y -o=Dpkg::Use-Pty=0 install ssh
#sed -r -i "s|#*listen_addresses.*|listen_addresses = '*'|" /etc/postgresql/17/main/postgresql.conf
#echo -e "host\tall\tall\t0.0.0.0/0\tmd5\nhost\tall\tall\t::/0\tmd5" >> /etc/postgresql/17/main/pg_hba.conf
#systemctl restart postgresql

###deploy .war
/usr/share/java/jakartaee-migration-1.0.8/bin/migrate.sh /ctsms/build/ctsms/web/target/ctsms-$VERSION.war /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war
chmod 755 /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war
rm /var/lib/tomcat10/webapps/ROOT/ -rf
cp /ctsms/build/ctsms/web/target/ctsms-$VERSION-migrated.war /var/lib/tomcat10/webapps/ROOT.war

####install memcached
#apt-get -q -y -o=Dpkg::Use-Pty=0 install memcached
#chmod 777 /var/run/memcached
#sed -r -i 's/-p 11211/#-p 11211/' /etc/memcached.conf
#sed -r -i 's/-l 127\.0\.0\.1/-s \/var\/run\/memcached\/memcached.sock -a 0666/' /etc/memcached.conf
#systemctl restart memcached

####install redis
apt-get -q -y -o=Dpkg::Use-Pty=0 install redis-server
sudo sed -i 's/^port .*/port 0/' /etc/redis/redis.conf
sudo sed -i 's/^# unixsocket \/.*$/unixsocket \/var\/run\/redis\/redis-server.sock/' /etc/redis/redis.conf
sudo sed -i 's/^# unixsocketperm .*$/unixsocketperm 770/' /etc/redis/redis.conf
sudo usermod -aG redis www-data
sudo systemctl restart redis-server
sudo systemctl enable redis-server

###install bulk-processor
apt-get -q -y -o=Dpkg::Use-Pty=0 install \
libarchive-zip-perl \
libconfig-any-perl \
libdata-dump-perl \
libdata-dumper-concise-perl \
libdata-uuid-perl \
libdata-validate-ip-perl \
libdate-calc-perl \
libdate-manip-perl \
libdatetime-format-iso8601-perl \
libdatetime-format-strptime-perl \
libdatetime-perl \
libdatetime-timezone-perl \
libdbd-csv-perl \
libdbd-mysql-perl \
libdbd-sqlite3-perl \
tdsodbc \
libdigest-md5-perl \
libemail-mime-attachment-stripper-perl \
libemail-mime-perl \
libgearman-client-perl \
libhtml-parser-perl \
libintl-perl \
libio-compress-perl \
libio-socket-ssl-perl \
libjson-xs-perl \
liblog-log4perl-perl \
libmail-imapclient-perl \
libmime-base64-perl \
libmime-lite-perl \
libmime-tools-perl \
libnet-address-ip-local-perl \
libnet-smtp-ssl-perl \
libole-storage-lite-perl \
libphp-serialization-perl \
libexcel-writer-xlsx-perl \
libspreadsheet-parseexcel-perl \
libspreadsheet-parsexlsx-perl \
libstring-mkpasswd-perl \
libtext-csv-xs-perl \
libtie-ixhash-perl \
libtime-warp-perl \
liburi-find-perl \
libuuid-perl \
libwww-perl \
libxml-dumper-perl \
libxml-libxml-perl \
libyaml-libyaml-perl \
libyaml-tiny-perl \
libtemplate-perl \
libdancer-perl \
libdbd-pg-perl \
libredis-perl \
libjson-perl \
libplack-perl \
libgd-perl \
unixodbc \
unixodbc-dev \
build-essential \
cpanminus
#libcache-memcached-perl \
#libdancer-session-memcached-perl \
if [ "$(lsb_release -d | grep -Ei 'debian')" ]; then
  apt-get -q -y -o=Dpkg::Use-Pty=0 install libsys-cpuaffinity-perl
else
  cpanm Sys::CpuAffinity
  cpanm threads::shared
fi
cpanm --notest DBD::ODBC
cpanm --notest Dancer::Plugin::I18N
cpanm --notest Dancer::Session::Redis
cpanm --notest DateTime::Format::Excel
wget -4 --no-verbose --no-check-certificate --content-disposition https://codeload.github.com/phoenixctms/bulk-processor/tar.gz/$TAG -O /ctsms/bulk-processor.tar.gz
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

###setup apache2
chmod +rwx /ctsms/install/install_apache.sh
export TAG
/ctsms/install/install_apache.sh

###initialize database
chmod +rwx /ctsms/install/init_database.sh
/ctsms/install/init_database.sh
/ctsms/clearcache.sh

###setup cron
chmod +rwx /ctsms/install/install_cron.sh
/ctsms/install/install_cron.sh

### Setup kernel tuning via sysctl.d
cp /ctsms/install/sysctl/99-ctsms.conf /etc/sysctl.d/99-ctsms.conf
chown root:root /etc/sysctl.d/99-ctsms.conf
chmod 644 /etc/sysctl.d/99-ctsms.conf
sysctl -p /etc/sysctl.d/99-ctsms.conf

###setup logrotate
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

###ready (restart: the running tomcat was started before the database was initialized)
systemctl restart tomcat10
echo "Phoenix CTMS $VERSION [$COMMIT] installation finished."
#repeat the login line of init_database.sh from the newest install log (phoenix_install writes it):
INSTALL_LOG=$(ls -1t /var/log/ctsms/install_*.log 2>/dev/null | head -n 1 || true)
if [ -n "$INSTALL_LOG" ]; then
  grep 'Log in' "$INSTALL_LOG" || true
fi
