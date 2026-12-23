Phoenix CTMS
=====

This repository is a supplemental part of the Phoenix CTMS platform, see [https://github.com/phoenixctms/ctsms](https://github.com/phoenixctms/ctsms).

## Private site config

`install.sh` / `upgrade.sh` (via `/ctsms/update`) accept:

```text
TAG  [CONFIG_REPO]  [TOKEN]
```

| Args | Config source |
|------|----------------|
| *(none / no CONFIG_REPO)* | Public `phoenixctms/config-default` |
| `CONFIG_REPO` + `TOKEN` | Private repo via GitHub PAT. Pass `-` to be asked for it: a token on the command line is visible to every user of the host (`ps`) and stays in the shell history |
| `CONFIG_REPO` only | Private repo via read-only SSH **deploy key** |

Passing a `TOKEN` always uses PAT mode.

### Upgrade with steps by hand (`--maintenance`)

```bash
/ctsms/update master OWNER/config-repo --maintenance
```

The upgrade runs as usual, but leaves out `dbtool.sh -ucv` and ends with Tomcat, Apache and cron stopped, so nobody can log in and no job runs until you start them. It prints the steps that are left, in their order. Do not reboot meanwhile: that starts the services.

Use it if something has to be checked before `-ucv`, e.g. the signatures (`dbtool.sh -vs`): `-ucv` recreates them, and stores keys, passwords and encrypted values again. Take a backup of the database and of `/ctsms/secrets` first, the upgrade does not make one. The option is for upgrades only, `install.sh` does not know it.

### Certificates

The downloads check the certificates of GitHub. If `update` reports that a certificate cannot be verified, the CA certificates of the host are outdated (`apt-get install --reinstall ca-certificates`), or a proxy replaces them: add its CA to `/usr/local/share/ca-certificates` and run `update-ca-certificates`.

### Deploy key setup

`/ctsms/update` is normally run as a regular user (it sudo’s `upgrade.sh`). After install/upgrade, `/ctsms/setup-config-deploy-key.sh` is present and can be run the same way — it re-execs with `sudo` for key/`known_hosts` setup under `/root/.ssh`.

On an existing host, one PAT update ships the script:

```bash
/ctsms/update master OWNER/config-repo -
/ctsms/setup-config-deploy-key.sh
```

Add the printed public key as a **read-only** deploy key on the private config repo, then omit `TOKEN` on later runs:

```bash
/ctsms/update master OWNER/config-repo
```

Default key path: `/root/.ssh/ctsms_config_deploy` (override with `CTSMS_CONFIG_SSH_KEY`). The key lives as root because `upgrade.sh` runs as root. Host keys are pinned into `/root/.ssh/known_hosts` (GitHub’s published SSH fingerprints).
