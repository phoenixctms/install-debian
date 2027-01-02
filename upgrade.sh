#!/bin/bash

set -euo pipefail

if [ "$EUID" -ne 0 ]
  then echo "Please run as root"
  exit
fi

TAG=master
CONFIG_REPO=
TOKEN=

###read args: options may stand anywhere, what is left is TAG CONFIG_REPO TOKEN
#--maintenance: the services stay stopped and dbtool.sh -ucv is left out, for an upgrade with steps by hand before the system
#is used again (e.g. to check the signatures before -ucv stores them again)
MAINTENANCE=
ARGS=()
for ARG in "$@"; do
  case "$ARG" in
    --maintenance) MAINTENANCE=1 ;;
    --*)
      echo "ERROR: Unknown option '${ARG}'." >&2
      exit 1
      ;;
    *) ARGS+=("$ARG") ;;
  esac
done
set -- "${ARGS[@]}"
TAG=${1:-master}
CONFIG_REPO=${2:-}
TOKEN=${3:-}
if [ "$TOKEN" = "-" ]; then
  # asked for, so it is on no command line (ps, shell history)
  read -r -s -p "GitHub token: " TOKEN
  echo
  if [ -z "$TOKEN" ]; then
    echo "ERROR: No token entered." >&2
    exit 1
  fi
fi

XMS=2048m
XMX=4096m
XSS=1m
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
# IPv4 path that already works.
HTTP_STATUS_DETAIL=
http_status() {
  local url="$1"
  local token="${2:-}"
  local err parsed code status=0
  if [ -n "$token" ]; then
    err=$(wget_with_token "$token" -4 -v --timeout=30 --tries=2 --server-response --output-document=/dev/null "$url" 2>&1) || status=$?
  else
    err=$(wget -4 -v --timeout=30 --tries=2 --server-response --output-document=/dev/null "$url" 2>&1) || status=$?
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

# wget for a request with the token ($1). A --header argument would be visible to every user (ps), so the header is in a
# settings file only root can read, which wget gets in place of ~/.wgetrc.
wget_with_token() {
  local token="$1" wgetrc status=0
  shift
  wgetrc=$(mktemp)
  cat ~/.wgetrc >"$wgetrc" 2>/dev/null || true
  printf 'header = Authorization: token %s\n' "$token" >>"$wgetrc"
  wget --config="$wgetrc" "$@" || status=$?
  rm -f "$wgetrc"
  return $status
}

# $1 status, $2 what was checked, $3 message when the object is missing
accept_http_code() {
  case "$1" in
    200) ;;
    404) die "$3" ;;
    401) die "GitHub rejected the token while checking ${2}." ;;
    000) die "Could not reach GitHub to verify ${2}.${HTTP_STATUS_DETAIL:+ $HTTP_STATUS_DETAIL}" ;;
    *) die "GitHub returned HTTP ${1} while checking ${2}." ;;
  esac
}

# $1 owner/repo, $2 ref: a URL that exists if the ref does. Our repos: a file that is present on every branch and tag.
# Any other config repo: the archive that is downloaded later (it need not have a particular file).
ref_url() {
  case "$1" in
    phoenixctms/install-debian) printf '%s' "https://raw.githubusercontent.com/$1/$2/upgrade.sh" ;;
    phoenixctms/ctsms) printf '%s' "https://raw.githubusercontent.com/$1/$2/pom.xml" ;;
    phoenixctms/*) printf '%s' "https://raw.githubusercontent.com/$1/$2/README.md" ;;
    *) printf '%s' "https://codeload.github.com/$1/tar.gz/$2" ;;
  esac
}

# $1 owner/repo, $2 ref, $3 token (optional), $4 role phrase such as "config repo" (optional)
require_github_ref() {
  local repo="$1"
  local ref="$2"
  local token="${3:-}"
  local role="${4:-}"
  local place ref_code master_code missing_repo
  if [ -n "$role" ]; then
    place="${role} '${repo}'"
  else
    place="'${repo}'"
  fi
  http_status "$(ref_url "$repo" "$ref")" "$token"
  ref_code=$HTTP_CODE
  if [ "$ref_code" = "200" ]; then
    return
  fi
  if [ "$ref_code" = "404" ] && [ "$ref" != "master" ]; then
    http_status "$(ref_url "$repo" master)" "$token"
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

###every source is downloaded (and checked) here, before anything on this host is changed: a failed download must not stop a run halfway
# $1 name of the archive, $2 owner/repo, $3 token (optional)
fetch_archive() {
  local file="$DOWNLOADS/$1.tar.gz"
  local url="https://codeload.github.com/$2/tar.gz/$TAG"
  echo "Downloading $2 ($TAG) ..."
  if [ -n "${3:-}" ]; then
    wget_with_token "$3" -4 --no-verbose -O "$file" "$url" || die "Could not download ${url}."
  else
    wget -4 --no-verbose -O "$file" "$url" || die "Could not download ${url}."
  fi
  tar -tzf "$file" >/dev/null || die "The archive of $2 is damaged (${url})."
}
#what has to survive the re-creation of /ctsms is kept here meanwhile, on the same file system (a rename, no copy), for root only.
#A run that stopped halfway leaves it behind, and the next run takes it from here:
STAGING=/ctsms.upgrade
DOWNLOADS="$STAGING/downloads"
INSTALL_FILES="$DOWNLOADS/install-debian"
mkdir -p "$STAGING"
chown root:root "$STAGING"
chmod 700 "$STAGING"
rm -rf "$DOWNLOADS"
mkdir -p "$INSTALL_FILES" "$DOWNLOADS/config"

if ! command -v git >/dev/null 2>&1 || ! command -v ssh >/dev/null 2>&1; then
  apt-get -q -y -o=Dpkg::Use-Pty=0 -o=DPkg::Lock::Timeout=600 install git openssh-client
fi

###config: public default | PAT (TOKEN set) | SSH deploy key (CONFIG_REPO set, TOKEN empty)
if [ -z "$CONFIG_REPO" ]; then
  fetch_archive config phoenixctms/config-default
  tar -xzf "$DOWNLOADS/config.tar.gz" -C "$DOWNLOADS/config" --strip-components 1
elif [ -n "$TOKEN" ]; then
  fetch_archive config "$CONFIG_REPO" "$TOKEN"
  tar -xzf "$DOWNLOADS/config.tar.gz" -C "$DOWNLOADS/config" --strip-components 1
else
  KEY="${CTSMS_CONFIG_SSH_KEY:-/root/.ssh/ctsms_config_deploy}"
  if [ ! -f "$KEY" ]; then
    die "CONFIG_REPO is set without TOKEN, but deploy key not found: ${KEY}. Run /ctsms/setup-config-deploy-key.sh (as your normal user; it will sudo) and add the public key as a read-only GitHub deploy key, or pass a TOKEN for PAT mode."
  fi
  require_config_repo_ssh "$KEY"
  GIT_SSH_COMMAND="ssh -i $KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts" \
    git clone --depth 1 --branch "$TAG" "git@github.com:${CONFIG_REPO}.git" "$DOWNLOADS/config" || die "Could not clone config repo '${CONFIG_REPO}'."
  rm -rf "$DOWNLOADS/config/.git"
fi

fetch_archive install-debian phoenixctms/install-debian
tar -xzf "$DOWNLOADS/install-debian.tar.gz" -C "$INSTALL_FILES" --strip-components 1
fetch_archive master-data phoenixctms/master-data
fetch_archive bulk-processor phoenixctms/bulk-processor
fetch_archive ctsms phoenixctms/ctsms

###the schema scripts of this version: each release has schema-up-<version without dots>.sql (1.9.1: schema-up-191.sql) with
###the steps that came with it, schema-up-master.sql holds what came after the last release. All of them are applied, in
###the order of their steps, so a database that is more than one release behind gets every step. A step only runs when the
###database does not have it yet (if get_database_version() < '<step>'). The scripts of the releases before 1.9.0 have no
###such check and would run again on every upgrade, so they are left out: a database that old is upgraded to 1.8.1 by
###hand first.
SCHEMA_UPS=()
SCHEMA_UPS_SKIPPED=()
SCHEMA_UP_ORDER=
while IFS= read -r SCHEMA_UP_PATH; do
  SCHEMA_UP=${SCHEMA_UP_PATH##*/}
  SCHEMA_UP_SQL=$(tar -xzOf "$DOWNLOADS/ctsms.tar.gz" "$SCHEMA_UP_PATH") || die "Could not read core/db/${SCHEMA_UP} of phoenixctms/ctsms."
  #the first step of the script; an empty script (schema-up-master.sql right after a release) comes last
  SCHEMA_UP_STEP=$(grep -o -E "get_database_version\(\) *< *'[0-9]+'" <<<"$SCHEMA_UP_SQL" | head -n 1 | grep -o -E '[0-9]+' || true)
  if [ -n "$SCHEMA_UP_STEP" ]; then
    SCHEMA_UP_ORDER+="$SCHEMA_UP_STEP $SCHEMA_UP"$'\n'
  elif [ -z "${SCHEMA_UP_SQL//[[:space:]]/}" ]; then
    SCHEMA_UP_ORDER+="~ $SCHEMA_UP"$'\n'
  else
    SCHEMA_UPS_SKIPPED+=("$SCHEMA_UP")
  fi
done < <(tar -tzf "$DOWNLOADS/ctsms.tar.gz" | grep -E '^[^/]*/core/db/schema-up-[^/]+\.sql$' || true)
while IFS=' ' read -r SCHEMA_UP_STEP SCHEMA_UP; do
  if [ -n "$SCHEMA_UP" ]; then
    SCHEMA_UPS+=("$SCHEMA_UP")
  fi
done < <(LC_ALL=C sort <<<"$SCHEMA_UP_ORDER")
SCHEMA_UP_SQL=
if [ "${#SCHEMA_UPS[@]}" -eq 0 ]; then
  die "phoenixctms/ctsms has no schema-up script for '${TAG}'."
fi
echo "Schema scripts to apply: ${SCHEMA_UPS[*]}"
if [ "${#SCHEMA_UPS_SKIPPED[@]}" -gt 0 ]; then
  echo "Left out (no check of the database version, releases before 1.9.0): ${SCHEMA_UPS_SKIPPED[*]}"
fi

###from here on the host is changed
ABORT_NOTE=
UPGRADE_DONE=
on_exit() {
  local status=$?
  if [ "$status" -ne 0 ] && [ -z "$UPGRADE_DONE" ]; then
    if [ -n "$MAINTENANCE" ]; then
      # it may have been started for the imports already, and nobody may log in
      systemctl stop tomcat10 2>/dev/null || systemctl stop tomcat9 2>/dev/null || true
    fi
    echo "ERROR: the upgrade stopped halfway (exit status $status, see the messages above)." >&2
    echo "Phoenix CTMS may be down (cron, apache2 and tomcat were stopped). Fix the cause and run the upgrade again." >&2
    if [ -e "$STAGING/external_files" ] || [ -e "$STAGING/secrets" ]; then
      echo "external_files and/or secrets are kept in $STAGING. Do not delete it: the next upgrade puts them back." >&2
    fi
  fi
}
trap on_exit EXIT
#a config repo's SQL file that failed (the upgrade goes on):
FAILED_SQL=()

###stop services (which of them ran is kept: when the upgrade gives up before it changed anything, it starts those again,
###and not a service that was stopped already, e.g. in a maintenance window)
if [ -f /etc/default/tomcat10 ]; then
  TOMCAT=tomcat10
else
  TOMCAT=tomcat9
fi
SERVICES_RUNNING=()
for SERVICE in $TOMCAT apache2 cron; do
  if systemctl is-active --quiet "$SERVICE"; then
    SERVICES_RUNNING+=("$SERVICE")
  fi
done
systemctl stop cron
systemctl stop apache2
systemctl stop $TOMCAT
###stopping cron and tomcat does not end the dbtool runs they started (job dispatcher, jobs from the Jobs tab). A run that
###goes on while /ctsms and the database are changed fails or works with half of the old version, so they finish first.
DBTOOL_RUNNING='org\.phoenixctms\.ctsms\.executable\.DBTool'
DBTOOL_WAITED=0
while pgrep -f "$DBTOOL_RUNNING" >/dev/null; do
  if [ "$DBTOOL_WAITED" -eq 0 ]; then
    echo "Waiting for running dbtool jobs to finish:"
    pgrep -f "$DBTOOL_RUNNING" | tr '\n' ' ' || true
    echo
  fi
  if [ "$DBTOOL_WAITED" -ge "${DBTOOL_WAIT_MAX:-3600}" ]; then
    #nothing in /ctsms or the database was changed yet
    for SERVICE in "${SERVICES_RUNNING[@]}"; do
      systemctl start "$SERVICE"
    done
    UPGRADE_DONE=1
    die "dbtool jobs are still running after ${DBTOOL_WAITED} seconds (see: pgrep -af DBTool). Nothing in /ctsms or the database was changed. The services that ran before are started again (${SERVICES_RUNNING[*]:-none}). Let the jobs finish or end them, then run the upgrade again."
  fi
  sleep 5
  DBTOOL_WAITED=$((DBTOOL_WAITED + 5))
done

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
  cp "$INSTALL_FILES/tomcat/ctsms.conf" /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp
  chmod 644 /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp
  mv -f /etc/systemd/system/tomcat10.service.d/.ctsms.conf.tmp /etc/systemd/system/tomcat10.service.d/ctsms.conf
  systemctl daemon-reload
fi

###re-create /ctsms directory with default-config and master-data
# $1 external_files or secrets: move it from /ctsms to the staging directory (mv keeps owner and modes; a
# symlink to a directory elsewhere is moved as the link)
stage_directory() {
  local source="/ctsms/$1" staged="$STAGING/$1"
  if [ ! -L "$source" ] && [ ! -d "$source" ]; then
    if [ -L "$staged" ] || [ -d "$staged" ]; then
      echo "$1: taken from $staged (kept by an upgrade that did not finish)"
    fi
    return
  fi
  if [ -L "$staged" ] || [ -d "$staged" ]; then
    # an earlier run stopped after it had moved the real one here; what is in /ctsms now came from the config repo. Nothing is deleted:
    local aside="$staged.ctsms.$(date +%Y%m%d%H%M%S)"
    mv "$source" "$aside"
    echo "$1: taken from $staged (kept by an upgrade that did not finish); the one in /ctsms was moved to $aside"
    return
  fi
  mv "$source" "$staged"
}
stage_directory external_files
stage_directory secrets
POM_FILE="/ctsms/build/ctsms/pom.xml"
UUID=
# the one kept by an upgrade that did not finish comes first: the pom.xml may be a new one already, with a placeholder
if [ -s "$STAGING/application.uuid" ]; then
    UUID=$(cat "$STAGING/application.uuid")
elif [ -f "$POM_FILE" ]; then
    UUID=$(sed -n "s/^\s*<application\.uuid>\([^<]\+\)<\/application\.uuid>\s*$/\1/p" "$POM_FILE")
    if [ -n "$UUID" ]; then
        printf '%s' "$UUID" >"$STAGING/application.uuid"
    fi
fi
if [ -z "$UUID" ]; then
    echo "WARN: Valid UUID not found in $POM_FILE. Generating a fresh UUID..." >&2
    UUID=$(cat /proc/sys/kernel/random/uuid)
fi
rm /ctsms/ -rf
mkdir /ctsms
#first, so the upgrade can be started again if this one stops:
cp "$INSTALL_FILES/update" /ctsms/update
chmod 755 /ctsms/update
cp "$INSTALL_FILES/dbtool.sh" /ctsms/dbtool.sh
chown ctsms:ctsms /ctsms/dbtool.sh
chmod 755 /ctsms/dbtool.sh
cp "$INSTALL_FILES/clearcache.sh" /ctsms/clearcache.sh
chown ctsms:ctsms /ctsms/clearcache.sh
chmod 755 /ctsms/clearcache.sh
cp -a "$DOWNLOADS/config/." /ctsms/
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
mkdir /ctsms/master_data
tar -zxvf "$DOWNLOADS/master-data.tar.gz" -C /ctsms/master_data --strip-components 1
chown ctsms:ctsms /ctsms -R
chmod 775 /ctsms
cp "$INSTALL_FILES/setup-config-deploy-key.sh" /ctsms/setup-config-deploy-key.sh
chmod 755 /ctsms/setup-config-deploy-key.sh
if [ -L "$STAGING/external_files" ] || [ -d "$STAGING/external_files" ]; then
  rm -rf /ctsms/external_files
  mv "$STAGING/external_files" /ctsms/external_files
fi
if [ -L "$STAGING/secrets" ] || [ -d "$STAGING/secrets" ]; then
  rm -rf /ctsms/secrets
  mv "$STAGING/secrets" /ctsms/secrets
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
mkdir -p /ctsms/build/ctsms
tar -xzf "$DOWNLOADS/ctsms.tar.gz" -C /ctsms/build/ctsms --strip-components 1
cd /ctsms/build/ctsms
VERSION=$(grep -oP '<application.version>\K[^<]+' /ctsms/build/ctsms/pom.xml)
[ -z "$VERSION" ] && { echo "ERROR: Could not read version from pom.xml"; exit 1; }
# the commit the archive was made from (GitHub writes it into the archive), shown with the version:
COMMIT=$(gzip -dc "$DOWNLOADS/ctsms.tar.gz" 2>/dev/null | git get-tar-commit-id 2>/dev/null | cut -c1-9 || true)
COMMIT=${COMMIT:-$TAG}
sed -r -i "s|<application.version>([^<]+)</application.version>|<application.version>\1 [$COMMIT]</application.version>|" /ctsms/build/ctsms/pom.xml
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
###schema-create.sql and schema-drop.sql from the mappings of this version
if grep -q '<id>schema-scripts</id>' core/pom.xml; then
  mvn -f core/pom.xml exec:java@schema-scripts --no-transfer-progress -c
else
  # versions before the schema-scripts call
  mvn -f core/pom.xml org.andromda.maven.plugins:andromdapp-maven-plugin:schema -Dtasks=create --no-transfer-progress -c
  mvn -f core/pom.xml org.andromda.maven.plugins:andromdapp-maven-plugin:schema -Dtasks=drop --no-transfer-progress -c
fi

###install or remove packages
#apt-get -q -y -o=Dpkg::Use-Pty=0 -o=DPkg::Lock::Timeout=600 install postgresql-plperl-17
if ! dpkg-query -W -f='${Status}' libgd-perl 2>/dev/null | grep -q 'install ok installed'; then
  # optional (signup FILE image thumbnails), so a failed install does not abort the upgrade:
  apt-get -q -y -o=Dpkg::Use-Pty=0 -o=DPkg::Lock::Timeout=600 install libgd-perl || echo "WARN: libgd-perl could not be installed, the signup shows no image thumbnails." >&2
fi
if ! dpkg-query -W -f='${Status}' libspreadsheet-parsexlsx-perl 2>/dev/null | grep -q 'install ok installed'; then
  apt-get -q -y -o=Dpkg::Use-Pty=0 -o=DPkg::Lock::Timeout=600 install libspreadsheet-parsexlsx-perl
fi
sudo -u postgres psql -v ON_ERROR_STOP=1 ctsms < /ctsms/build/ctsms/core/db/dbtool.sql

###apply database changes (an error stops the upgrade: the new version must not run on an old schema)
for SCHEMA_UP in "${SCHEMA_UPS[@]}"; do
  echo "Applying $SCHEMA_UP ..."
  sudo -u ctsms psql -v ON_ERROR_STOP=1 -U ctsms ctsms < "/ctsms/build/ctsms/core/db/$SCHEMA_UP"
done

###apply additional database changes from config (optional)
apply_config_sql() {
  local sql
  for sql in /ctsms/install/sql/*.sql; do
    if [ -f "$sql" ]; then
      echo "Applying $sql ..."
      if ! sudo -u ctsms psql -v ON_ERROR_STOP=1 -U ctsms ctsms < "$sql"; then
        FAILED_SQL+=("$sql")
        echo "WARNING: $sql failed (see above), the upgrade goes on." >&2
      fi
    fi
  done
}
apply_config_sql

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
mkdir -p /ctsms/bulk_processor
tar -zxvf "$DOWNLOADS/bulk-processor.tar.gz" -C /ctsms/bulk_processor --strip-components 1
perl /ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/minify.pl --folder=/ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/Signup
chown ctsms:ctsms /ctsms/bulk_processor -R
chmod 755 /ctsms/bulk_processor -R
cp "$INSTALL_FILES/ecrfdataexport.sh" /ctsms/ecrfdataexport.sh
chown ctsms:ctsms /ctsms/ecrfdataexport.sh
chmod 755 /ctsms/ecrfdataexport.sh
cp "$INSTALL_FILES/ecrfdataimport.sh" /ctsms/ecrfdataimport.sh
chown ctsms:ctsms /ctsms/ecrfdataimport.sh
chmod 755 /ctsms/ecrfdataimport.sh
cp "$INSTALL_FILES/inquirydataexport.sh" /ctsms/inquirydataexport.sh
chown ctsms:ctsms /ctsms/inquirydataexport.sh
chmod 755 /ctsms/inquirydataexport.sh
cp "$INSTALL_FILES/inquirydataimport.sh" /ctsms/inquirydataimport.sh
chown ctsms:ctsms /ctsms/inquirydataimport.sh
chmod 755 /ctsms/inquirydataimport.sh

###update permissions and criterions
sudo -u ctsms /ctsms/dbtool.sh -icp /ctsms/master_data/criterion_property_definitions.csv
sudo -u ctsms /ctsms/dbtool.sh -ipd /ctsms/master_data/permission_definitions.csv
sudo -u ctsms /ctsms/dbtool.sh -imifv /ctsms/master_data/mime.types -e ISO-8859-1

###password key derivation (ctsms 1.9.1, crypto version): the site keys, the private keys and the passwords of the users are
###stored with the current derivation, for every site whose password is in the secret store (departments/<site>). A site
###without that secret is only listed: the password of a user there is stored again when the user logs in. A second run
###changes nothing, and everything stays readable if it fails: the upgrade goes on.
if [ -z "$MAINTENANCE" ]; then
  sudo -u ctsms /ctsms/dbtool.sh -ucv || echo "WARNING: dbtool.sh -ucv failed (see above), the upgrade goes on. Run 'sudo -u ctsms /ctsms/dbtool.sh -ucv' again later." >&2
  /ctsms/clearcache.sh
else
  echo "dbtool.sh -ucv is left out (--maintenance)."
fi

###per-site cron files -> secret store and site jobs (ctsms 1.9.1 department module):
#the per-site cron files ran dbtool with the password of the site's cron user. The cron user's JWT is stored as
#secret cron/<site> instead, the job dispatcher runs the jobs of all sites with it (global cron lines with -asd cron),
#and the other per-site lines became site jobs (created by the config's install/sql). A file whose credentials fail
#is kept (the dispatcher skips a site without secret, so nothing runs twice).
#the value of a cron command option (-u/-p), also when quoted ("..." or '...'), without running the command:
cron_option_value() {
  printf '%s\n' "$2" | awk -v OPT="$1" '{ for (i = 1; i <= NF; i++) if ($i == OPT && i < NF) { v = $(i + 1); q = substr(v, 1, 1); if (q == "\"" || q == "'\''") { while (length(v) < 2 || substr(v, length(v), 1) != q) { if (i + 2 > NF) break; i++; v = v " " $(i + 1) } v = substr(v, 2, length(v) - 2) } print v; exit } }'
}
CRON_LOGIN_STORED=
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
    CRON_LOGIN_STORED=1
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

#the config creates the site jobs of a site only once its login is stored:
if [ -n "$CRON_LOGIN_STORED" ]; then
  apply_config_sql
fi

###settings of this host in the config files, which the upgrade replaced by the original ones (optional)
if [ -f /ctsms/install/local_settings.sh ]; then
  chmod +rwx /ctsms/install/local_settings.sh
  /ctsms/install/local_settings.sh
fi

###cron jobs get a small share of the processor time while tomcat and postgresql need it (install_cron.sh restarts cron):
mkdir -p /etc/systemd/system/cron.service.d
cp "$INSTALL_FILES/cron/ctsms.conf" /etc/systemd/system/cron.service.d/ctsms.conf
chmod 644 /etc/systemd/system/cron.service.d/ctsms.conf
systemctl daemon-reload

###setup cron (the script of the config also starts cron, so with --maintenance it is run by hand at the end)
chmod +rwx /ctsms/install/install_cron.sh
if [ -z "$MAINTENANCE" ]; then
  /ctsms/install/install_cron.sh
fi

###setup logrotate (on every upgrade, so a changed log path reaches existing installs)
cp "$INSTALL_FILES/logrotate/ctsms" /etc/logrotate.d/ctsms
chown root:root /etc/logrotate.d/ctsms
chmod 644 /etc/logrotate.d/ctsms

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
  TOMCAT=tomcat10
else
  TOMCAT=tomcat9
fi
if [ -z "$MAINTENANCE" ]; then
  systemctl restart $TOMCAT
  systemctl start apache2
  #systemctl start cron
  echo "Phoenix CTMS $VERSION [$COMMIT] update finished."
else
  #dbtool.sh needs the unpacked web application only, not a running tomcat
  systemctl stop $TOMCAT
  echo "Phoenix CTMS $VERSION [$COMMIT] update finished, the system is kept DOWN (--maintenance)."
  echo "$TOMCAT, apache2 and cron are stopped (do not reboot, that starts them). Left to do, in this order:"
  echo "  sudo -u ctsms /ctsms/dbtool.sh -vs    (optional: lists the signatures -ucv leaves or cannot recreate)"
  echo "  sudo -u ctsms /ctsms/dbtool.sh -ucv   (nobody may log in before it ended without an error)"
  echo "  sudo systemctl start $TOMCAT"
  echo "  sudo systemctl start apache2"
  echo "  sudo /ctsms/install/install_cron.sh   (installs the cron files and starts cron)"
fi
UPGRADE_DONE=1
rm -rf "$DOWNLOADS" "$STAGING/application.uuid"
rmdir "$STAGING" 2>/dev/null || echo "Kept in $STAGING: $(ls -A "$STAGING" | tr '\n' ' ')"
if [ "${#FAILED_SQL[@]}" -gt 0 ]; then
  echo "WARNING: these SQL files of the config repo failed (see above): ${FAILED_SQL[*]}" >&2
  exit 1
fi
