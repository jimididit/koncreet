# Changelog

## Unreleased

## 0.3.0

- upgrade: new `koncreet upgrade` replaces the installed koncreet with a newer release, shows what changed, and never touches server settings. `--check` only looks (exit 10 when there is an update, no root needed), `--to X.Y.Z` picks a release, `--rollback` swaps back to the previous version. 0.2.6 and older need the install one-liner once to get this command
- upgrade: a release is only accepted when its statement (version, date, tarball SHA-256) is signed with one of the two koncreet release keys in `lib/release-keys`, whose private halves are kept offline. Unsigned, altered, older or replayed releases are refused before anything changes
- release: publishes `koncreet-release.txt` (the statement that gets signed) and build provenance; `packaging/new-release-key.ps1` makes the keys and `packaging/sign-release.ps1` checks and signs a published release
- install.sh: can install a local tarball with a given SHA-256 (`KONCREET_ARCHIVE`, used by `koncreet upgrade`)
- tests: `tests/upgrade.sh` covers signatures, replay, tampering, rollback and the signing scripts with throwaway keys

## 0.2.6

- release: the workflow publishes `SHA256SUMS` (tarball and `install.sh`) with every release
- install.sh: verifies the tarball against the release's `SHA256SUMS` before installing; a mismatch or an unreadable checksum file stops the install. From 0.2.6 on a release without `SHA256SUMS` is refused, and so is falling back to the tag's source archive; releases before that have no checksums, so those install with a warning
- install.sh: `latest` is resolved to a concrete release tag first, so the tarball and its checksums always come from the same release; only one installer runs at a time per install dir (`flock`, required: the installer stops with "need flock" rather than skipping the lock; `realpath` is required too); the wget fallback is HTTPS-only too
- install.sh: `latest` no longer falls back to the `main` branch when no release exists; it stops and says to run with `KONCREET_VERSION=main` if unreleased code is wanted (that path prints an "unreleased and unverified" warning)
- install.sh: the upgrade is staged beside the live tree (`/opt/koncreet.new`), the new build must start (`koncreet version`) before anything is replaced, then the old tree moves to `/opt/koncreet.prev` and the new one is renamed into place. A failed download, checksum or smoke test leaves the working install untouched
- install.sh: `KONCREET_INSTALL_DIR` is resolved first (`..` components and symlinks), so `/opt/../etc` or a link to `/usr` is refused like `/etc`; on wget-only machines the latest lookup and the missing-`SHA256SUMS` check no longer lose wget's response headers (they were hidden by `-q`)
- install.sh: `KONCREET_DOWNLOAD_BASE` must be `https://` (a plain http base needs `KONCREET_ALLOW_HTTP=1`, meant for local testing)
- install.sh: refuses to install under a parent directory that group or others can write, or under a group/other-writable ancestor without the sticky bit (the `.new`, `.prev` and `.lock` paths are predictable, so in a place like `/tmp` another user could plant a symlink or swap the parent), and never follows a symlinked lock file (it is opened for append, not truncated)
- install.sh: refuses system directories as `KONCREET_INSTALL_DIR`, validates `KONCREET_VERSION` (`X.Y.Z`, `latest` or `main`), uses HTTPS only when talking to GitHub, and prints "Updated koncreet X to Y"
- docs: the pin examples (README, install.sh header, release notes) put `KONCREET_VERSION=` in front of `curl`, so `sudo bash` never saw it; they now pass it to `sudo` (`| sudo KONCREET_VERSION=X.Y.Z bash`)
- uninstall: also removes the kept `/opt/koncreet.prev`
- tests: `tests/install.sh` runs the installer against a local fake release server (verified install, upgrade, tampered or broken tarball, missing checksums, no main fallback, bad version and directory guards); CI runs it

## 0.2.5

- doctor: always checks the effective SSH settings with `sshd -T` when run as root, not only when a koncreet drop-in exists; with no drop-in and password/root login still on it warns with the live values and points to `sudo koncreet ssh apply` (so it no longer ends with "all clear"), and with no drop-in but everything already off it says so; Match blocks that re-enable password/root login are reported too
- doctor: the admin-user line now reads "ready for ssh apply" instead of "SSH harden ready", which looked like SSH was already hardened; as non-root it says SSH was not checked and points to `sudo koncreet doctor` (never calls sudo)
- ssh status: reports the same facts as doctor (not applied with the effective values, or already off without a koncreet drop-in, plus Match overrides)
- apply / menu "Run everything": when SSH hardening was requested but skipped by the pre-run safety check, the skip is now written to `/var/log/koncreet.log`, the final line says "Done - 1 module skipped (ssh)", and "Before you disconnect" lists "SSH is NOT hardened yet" with the `sudo koncreet ssh apply` step. When SSH hardening runs is unchanged
- baseline: the login MOTD warns while there is no koncreet SSH drop-in and `sshd -T` shows password/root login on (exits at once when the drop-in exists, caps `sshd -T` at 2 seconds, stays silent on errors); existing installs pick this up on the next `baseline apply`
- ssh: `ssh apply` no longer prints the sudo password koncreet generated. While that password is still the user's password (checked against `/etc/shadow` with an exact hash check, so a same-day `passwd` is caught), root login is only disabled when the run comes through sudo as that user: log in as the user, check `sudo -v`, then run `sudo koncreet ssh apply`. That proves key login, sudo rights and the password in one step. A run straight from a root session refuses, even with `--yes`, and `apply -c` / "Run everything" plan a SKIP with that reason instead. If the user already set their own password the run goes ahead and the stale `/root/USER.koncreet-password` is removed; after a successful run through sudo the file is removed too, so no plaintext copy stays on disk. `baseline` still shows the password once when it creates the user
- ssh: a user in the sudo group whose password is locked or unset (and no `NOPASSWD` rule) no longer passes the safety check, since sudo cannot work for them; the error and `doctor` say to run `passwd USER`
- doctor: when the generated password still has to be proven, the admin line says to log in as that user and run `sudo koncreet ssh apply`
- ssh: the Match and conflicting-line scans now follow `Include` lines in `sshd_config` (recursively), understand `Keyword=value`, and treat the old `ChallengeResponseAuthentication` name as keyboard-interactive; the port scan uses the same file list

## 0.2.4

- ssh: after apply, also fail closed when a `Match` block re-enables password/root/kbd-interactive auth (global `sshd -T` misses those); probe effective settings with `sshd -T -C` for root and the admin user
- firewall: refuse to enable ufw when SSH listen ports cannot be detected (no more silent default to port 22); dry-run still completes and plans the refuse (CI smoke images often have no sshd Port)
- baseline: restore umask after writing `/root/USER.koncreet-password`; `write_file` forces world-readable modes for `/etc` drop-ins so a tight umask cannot leave apt/sysctl/journald config root-only
- doctor: SSH harden readiness requires keys and sudo (same gate as `ssh apply`); checks `00-koncreet.conf` (and flags legacy `99-*`) and reports when `sshd -T` still shows password/root login on
- doctor: as non-root, warn when `/etc/ssh/sshd_config.d` is unreadable instead of skipping; never block on a sudo password prompt when probing sudoers (`sudo -n`); suggest `chmod` if older koncreet left `/etc` drop-ins root-only
- ssh: drop-in renamed to `00-koncreet.conf` so it wins over `50-cloud-init.conf` (sshd keeps the first value); `ssh apply` verifies effective settings with `sshd -T` and rolls back on override; `ssh status` shows effective values. Legacy `99-koncreet.conf` is migrated.
- ssh: hardening gate now requires the key user to have sudo, and asks you to confirm a koncreet-generated sudo password was saved before root login is disabled
- fail2ban: detect your SSH client IP under `sudo` (walks parent process environment, then `who -m`); warn when it can't; `whitelist` validates the IP
- firewall: parse Ubuntu 24.04 `ListenStream=0.0.0.0:22` as port 22 (was 0, which made `ufw allow` fail)
- Error/warning/info messages (including every `die`) were silently dropped from the terminal; they now print
- apply: SSH hardening is decided once before the run, so a plan that says "SKIP SSH harden" no longer hardens SSH after `baseline` creates the user in the same run
- CI: `tests/integration.sh` runs lockout scenarios against a real sshd, sudo and ufw rule parser on Debian 12/13 and Ubuntu 22.04/24.04
- dry-run: no longer asks the fail2ban whitelist question (shown as a `PLAN:` line instead), no longer prints the "Before you disconnect" checklist, and ends with "Dry-run done - nothing changed"
- log: dry-run as root logs to `/var/log/koncreet.log` (tagged `dry-run`) instead of `/opt/koncreet/koncreet.log`, which `install.sh` and `uninstall` delete; non-root runs log to `~/.local/state/koncreet/`
- Thanks @lord-helicon for [#2](https://github.com/jimididit/koncreet/pull/2) (SSH/sudo lockout and silent-failure fixes) and for reporting the doctor edge cases (unreadable `/etc/ssh`, non-blocking sudoers probe, root-only `/etc` mode hints)

## 0.2.3

- fail2ban: tolerate unset SSH_CONNECTION under `set -u` (CI dry-run / non-SSH shells)

## 0.2.2

- CI: ShellCheck fails on errors only (sourced CFG_* vars trip SC2034 across files)

## 0.2.1

- Mark `koncreet` / `install.sh` executable in git; run version tests via `bash` for CI

## 0.2.0

- `koncreet doctor` - apply-readiness checks
- Post-apply checklist after `apply` / Run everything
- Baseline: `--pubkey` / `--pubkey-file`, `baseline undo`, logrotate + MOTD
- Firewall: custom `N/tcp` / `N/udp` and `firewall_ports=` config
- `koncreet uninstall [--purge]`
- Menu "Run everything" only plans SSH harden when a key user exists
- PR CI (tests + shellcheck) and container smoke dry-run
- Release workflow runs tests before publishing

## 0.1.0

- First tagged toolkit: baseline, firewall, fail2ban, updates, ssh
