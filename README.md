# Koncreet

<p align="center">
  <img src="assets/banner.svg" alt="koncreet - first-hour server hardening" width="832" />
</p>

<p align="center">
  <a href="https://github.com/jimididit/koncreet/releases/latest"><img src="https://img.shields.io/github/v/release/jimididit/koncreet?label=version" alt="version" /></a>
  <a href="https://github.com/jimididit/koncreet/actions/workflows/ci.yml"><img src="https://github.com/jimididit/koncreet/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
</p>

First-hour hardening for a fresh Linux VPS. Plain Bash, change plans before it touches anything, and defaults that try not to lock you out.

**Debian 12/13 and Ubuntu 22.04/24.04 only.**

## Install

```bash
curl -fsSL https://github.com/jimididit/koncreet/releases/latest/download/install.sh | sudo bash
sudo koncreet doctor
sudo koncreet
```

Pin a version by passing `KONCREET_VERSION` to `sudo` (`... | sudo KONCREET_VERSION=0.2.6 bash`). The installer checks the download against the release's `SHA256SUMS`, stages the new tree beside the old one, tests that it starts, then swaps it in (the old tree stays at `/opt/koncreet.prev`). Releases before 0.2.6 publish no checksums, so pinning one of those installs with a warning.

### Upgrade

```bash
sudo koncreet upgrade              # newest release; shows what changed
koncreet upgrade --check           # only look (exit 0 up to date, 10 update available, 1 error)
sudo koncreet upgrade --to X.Y.Z   # a specific newer release
sudo koncreet upgrade --rollback   # back to the version before the last upgrade
```

Every upgrade must be signed with a koncreet release key. The private keys are kept offline, the public ones ship in [`lib/release-keys`](lib/release-keys), and a release that is unsigned, altered or older than what you have is refused before anything changes. Upgrading replaces koncreet only: it never re-applies modules or touches your server settings, and nothing checks for updates in the background.

The first install has no key to check against, so it trusts GitHub over HTTPS. Version 0.2.6 and older have no `upgrade` command: run the install command above once to get it. A release cannot be installed with `upgrade` until it has been signed by hand, which can be a little after it is published.

To install unreleased code from `main` (unverified), say so explicitly:

```bash
curl -fsSL https://raw.githubusercontent.com/jimididit/koncreet/main/install.sh | sudo KONCREET_VERSION=main bash
```

Or clone: `git clone https://github.com/jimididit/koncreet.git && cd koncreet && sudo ./koncreet`

## What you get

| Module | |
|--------|--|
| **baseline** | Sudo user + SSH keys, sysctl, swap, journald cap, logrotate/MOTD, timezone/NTP |
| **firewall** | ufw default-deny; real SSH ports first; named services or `8080/tcp` |
| **fail2ban** | systemd backend; ufw bans when ufw is active |
| **updates** | Distro-correct unattended security updates; auto-reboot off unless you ask |
| **ssh** | Disables password auth + root login only if a non-root sudo user already has keys; verifies the result with `sshd -T` |

Not CIS/STIG, not fleet management, and not public MySQL/FTP without `--public`.

## Usage

```bash
sudo koncreet doctor
sudo koncreet status
sudo koncreet baseline apply --user deploy --pubkey-file ~/.ssh/id_ed25519.pub
sudo koncreet firewall apply https,8080/tcp
sudo koncreet fail2ban apply ssh
sudo koncreet updates apply
sudo koncreet ssh apply
```

Config-driven:

```bash
cp /opt/koncreet/share/koncreet.conf.example ./koncreet.conf
sudo koncreet --dry-run apply -c ./koncreet.conf
sudo koncreet apply -c ./koncreet.conf --yes
```

SSH hardening only runs if a non-root sudo user with SSH keys exists *before* the run. On a fresh server where `baseline` creates that user, the plan says SKIP: log in as the new user, check `sudo -v`, then run `sudo koncreet ssh apply`. Until you do, the run ends with `Done - 1 module skipped (ssh)`, the skip is in the log, and `sudo koncreet doctor` warns that password/root login are still on. While that user still has the password koncreet generated, `ssh apply` only runs through `sudo` as that user (proving the key login, sudo and the password together) and never prints the password; from a root session it refuses, even with `--yes`.

Flags: `-n` dry-run, `-y` assume yes, `-c` config, `-v` verbose, `-V` version.

`sheriff` is an alias for `fail2ban`. Uninstall: `sudo koncreet uninstall` (add `--purge` to undo drop-ins too).

## If something goes wrong

Keep the session you hardened from open. Test a **new** SSH login before you disconnect.

| Problem | Fix |
|---------|-----|
| Can't SSH after harden | `sudo koncreet ssh undo` |
| Locked out by ufw | Console: `sudo ufw disable` |
| Banned by fail2ban | `sudo koncreet fail2ban unban YOUR.IP` |
| Undo baseline drop-ins | `sudo koncreet baseline undo` (keeps users/swap/timezone) |
| Need the new user password | `cat /root/USER.koncreet-password` from the root session (removed after `sudo koncreet ssh apply` succeeds) |
| `ssh apply` refuses from root | Log in as the new user, `sudo -v`, then `sudo koncreet ssh apply` (or set your own: `passwd USER`) |
| Locked password blocks `ssh apply` | `passwd USER`, then re-run |
| Forced password change fails | `chage -d $(date -I) USER` then reconnect with your key |
| Too many authentication failures | `ssh -o IdentitiesOnly=yes -i ~/.ssh/your_key user@host` |

Logs: `/var/log/koncreet.log`. Backups: `*.koncreet.bak`.

## Config

See [`share/koncreet.conf.example`](share/koncreet.conf.example) (`pubkey`, `pubkey_file`, `firewall_ports`, …).

## Development

```bash
bash tests/run.sh
bash tests/smoke-dry-run.sh
sudo bash tests/install.sh   # installer, against a local fake release server
sudo bash tests/upgrade.sh   # koncreet upgrade, with throwaway keys
# real sshd/sudo/ufw scenarios - rewrites /etc/ssh, so only in a throwaway container:
docker run --rm -v "$PWD":/k -w /k -e KONCREET_INTEGRATION_OK=1 ubuntu:24.04 bash tests/integration.sh
shellcheck koncreet install.sh lib/*.sh modules/*.sh
```

Version is in [`VERSION`](VERSION). Tag as `v` + that number for a GitHub Release, then sign it offline with `packaging/sign-release.ps1` (keys come from `packaging/new-release-key.ps1`). See [`CHANGELOG.md`](CHANGELOG.md).

## License

[MIT](LICENSE)
