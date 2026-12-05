# Changelog

All notable changes to RMount are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versioning
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- A mount that is still starting can now be cancelled from the menu, and deleting a remote or quitting during start no longer leaves rclone or the volume behind. Edit and Delete are disabled while a remote is starting or stopping.
- Deleting a mounted remote and quitting no longer freeze the menu bar while a volume unmounts: deleting unmounts in the background, quitting unmounts all remotes in parallel with a time limit, and a hung `diskutil` is killed after 30 seconds.
- Unmount no longer force-unmounts a volume that is in use: it says so and offers Force Unmount.
- If rclone exits unexpectedly, a refreshed sign-in token is now saved before its temporary config is deleted, and leftover temporary configs and decrypted keys from a crash are removed at launch.
- Each remote now has its own rclone cache folder (`Application Support/ai.rmount/cache/<id>`), so files waiting to upload can no longer be picked up by a different remote. Deleting a remote removes its cache unless uploads were still pending. Existing remotes keep rclone's old shared cache (never deleted) until a mount with no pending uploads, so nothing waiting to upload is lost on upgrade.
- At launch RMount now stops its own rclone processes left behind by a crashed run and unmounts their localhost volumes, also for remotes renamed or deleted since; other rclone processes are never touched.
### Security

- Passwords, the local WebDAV credentials and the OAuth client secret no longer appear in rclone's command line (visible to other local users in `ps`); they go through stdin and environment variables. A failing `rclone obscure` now errors instead of mounting with an empty password.
- One unreadable entry in `remotes.json` no longer stops RMount from starting: the other remotes load, the unreadable entry is kept as is (after a `remotes.json.bak` backup) and a notice says what was skipped.
### Security

- Remote names are checked on add, edit and import, and the NFS mountpoint is built from a sanitized name that must stay under `~/rmount`, so a name such as `a/b` or `../x` no longer breaks mounting or escapes the folder.
- Line breaks and control characters in host, user and option values are refused instead of being written into the rclone config.
- An SFTP connection is never started without host-key checking.
### Security

- A local process can no longer take the port rclone is about to serve on: the mount now checks that the listener is its own rclone and retries with fresh ports if rclone could not bind.
### Security

- The bundled rclone is now a pinned version (v1.76.0) whose SHA-256 is checked at build time; the build fails on a mismatch.
### Changed

- The Finder badge snapshot now carries a schema version, and the extension ignores snapshots from a newer app.
- After an update, RMount now relaunches only once the old copy has quit, so a second copy no longer starts.
### Security

- The updater now refuses a download that has no SHA-256 checksum, and before swapping the app it checks that the new app has RMount's bundle id, a valid code signature and (stable channel) is not older than the running version.

## [0.2.0] — 2026-11-22

### Changed

- Upload summaries now show estimated bytes left and time remaining, and open the Transfers window when clicked.
- rclone logs are now kept for 30 days (one file per mount, next to the current log) instead of being overwritten on every mount.
- Remotes without change notifications (SFTP, FTP, S3, SMB, WebDAV and the like) now default to an Energy saving mode with a 5 minute directory cache, so rclone stops re-listing the server every 10 seconds and uses far less CPU and battery. Responsive mode (10 seconds, the previous behaviour) can be chosen per remote under Performance > Updates.
- The menu bar icon and the About page use the new RM drive icon (they still showed the old folder icon and a generic drive symbol).

### Fixed

- The Transfers window scrolls long upload lists within bounded remote sections, keeps the remote filter while open, and shows active upload counts in the remote picker.
- A remote whose sign-in has expired (for example Google Drive) is no longer retried every 5 minutes forever; it stops and asks you to sign in again.

### Added

- A first-run notice helps enable the Finder extension when status badges are on, with an option to remind you next launch or dismiss future notices. General settings show the extension's current status and link to System Settings.
- Finder status badges in icon, list and column views for waiting, uploading, uploaded, retrying, error and offline files on NFS and WebDAV mounts. Enable the included Finder extension in System Settings; badges can be switched off in General settings.
- Finder's list view shows a progress circle beside files while they upload to the remote, including files waiting in the upload queue. Enabled by default; configurable in General settings.
- A live Transfers window, available globally and from each remote's menu, shows per-file upload progress, speed, retries and finishing state. Unavailable telemetry is marked while pending uploads remain visible.
- Upload status in the menu and a warning before quitting, unmounting or updating while files are still uploading. Upload counts and sizes exclude Finder's AppleDouble (`._`) sidecar files.
- Homebrew casks moved to the combined tap `fperdigon/homebrew-tap` (`brew install --cask fperdigon/tap/rmount` and `fperdigon/tap/rmount-lite`).

## [0.1.5] — 2026-10-25

### Added

- "Open in Finder" at the top of a mounted remote's submenu opens its mount folder. Clicking a mounted remote in the menu opens it in Finder instead of unmounting it.
- "About RMount" in the menu bar menu opens Settings on the About tab.

### Removed

- The `macsh-*.dmg` / `macsh-lite-*.dmg` copies are no longer published; releases and nightlies carry only `rmount-*` and `rmount-lite-*`. Installed copies of macsh can no longer update in place; install RMount from the releases page.

### Changed

- New app icon: a drive labeled "RM" on an indigo tile, generated by `scripts/make-icon.sh`.
- Nightly builds show "nightly (commit)" after the version in About, Settings and the update dialog; releases and local builds show only the version.
- The version is shown without a trailing build number or commit in parentheses.
- **Renamed from macsh to RMount.** The app is now `rmount.app` / `rmount-lite.app`, the DMGs are
  `rmount-<version>.dmg` / `rmount-lite-<version>.dmg`, the repository is `fperdigon/rmount`, the Swift
  module is `RMountCore`, and NFS mounts live in `~/rmount/<name>`. Credit to the original author is in
  the README, `NOTICE` and `CONTRIBUTORS.md`.
- **Identifiers renamed too, with the old ones kept as aliases.** The bundle ids are now
  `ai.rmount` / `ai.rmount.lite` and the preference keys `rmount.*`. On first launch the app copies
  `~/Library/Application Support/ai.macsh*` (remotes, known hosts, logs) to the new folder, reads
  Keychain secrets stored under the old service name and copies them forward, copies the old
  `macsh.*` preferences, and still cleans up leftover NFS mounts under `~/macsh`. The old data is
  never modified or removed, so going back to an older version works.
- **Updating from macsh is automatic.** Releases also carry `macsh-<version>.dmg` and
  `macsh-lite-<version>.dmg` (the same RMount build under the old names); an installed macsh
  finds them with its old updater and upgrades in place. RMount renames `macsh.app` to
  `rmount.app` on its next update. The updater also still accepts releases that only have `macsh-*`
  assets, and CI accepts the old `MACSH_IT_*` secret names.
- **One manual step after upgrading:** re-enable "Launch at login" in Settings, because macOS ties
  that setting to the bundle id.
- The aliases are temporary: see "Legacy aliases" in `AGENTS.md` for the list and when they go.

## [0.1.4] — 2026-10-17

### Added

- **More places to mount.** WebDAV / Nextcloud / ownCloud, Google Drive (sign in through the
  browser; choose full, read-only or per-file access, a shared drive or root folder, or your
  own OAuth client), SMB / Windows shares (NAS, Samba), Azure Blob Storage, Backblaze B2 and
  Google Cloud Storage. Passwords and keys stay in the Keychain.
- **"Other rclone backend".** Mount any other rclone backend by typing its type and options;
  secret options are kept in the Keychain and never written to a file.
- **Test connection.** A button in the Add/Edit window checks your settings against the server
  (without saving or mounting) and explains failures: wrong password, host unreachable, folder
  or bucket not found, untrusted certificate.
- **Import from rclone.conf.** "Import from rclone…" in the menu reads your existing rclone
  config (SFTP, S3, FTP, WebDAV/Nextcloud, Google Drive, SMB) and stores the passwords in the
  Keychain. Unsupported types (crypt, alias, ...) are listed as such.
- **Read-only mounts** and an optional **bandwidth limit** per remote.
- **Updates from inside the app.** Settings → Updates lets you follow tagged releases or the
  nightly builds, and "Check for updates…" downloads, verifies and installs the new version
  and relaunches.
- **Google Drive and other cloud mounts browse much faster.** A Drive root listing went from
  43-47 s (and a timeout) to under 0.1 s. New per-remote settings: poll interval, prefetch,
  parallel read streams (off by default) and, for Google Drive, an opt-in for files flagged as
  malware.
- **Google client ID guidance** in the Drive form: an empty client ID uses rclone's shared,
  rate-limited client (being retired in 2026).

### Changed

- NFS mounts wait up to 60 s per request instead of 3 s, so slow servers no longer drop the
  mount.

### Fixed

- **"macsh is damaged and can't be opened" after installing.** The app's signature did not
  cover its own contents, so macOS rejected a downloaded copy. You now get the normal
  "unidentified developer" prompt (right-click → Open, or Privacy & Security → Open Anyway).
- **Stale NFS mounts.** A crashed rclone left its mount behind, so macOS showed "Server
  connections interrupted" and the next mount became `<name>-2`, `-3`, ... Leftovers are
  cleaned up at launch, an rclone that dies while mounted is detected (the remote is marked
  failed and retried if auto-mount is on), and quitting by signal now exits cleanly.
- **Google Drive stopped working an hour after "Sign in again".** Half-filled client
  credentials silently used rclone's shared client, whose token could not be refreshed. They
  are now refused, and changing the client ID requires signing in again.
- Deleting an S3 remote now also removes its Keychain items.

### For developers

- `scripts/verify-dmg.sh` checks a built DMG the way a user's Mac will (checksum, layout,
  version, arm64, signature, bundled rclone, Gatekeeper) and runs at the end of
  `build-release.sh`, so the release workflow fails on a bad DMG.
- `scripts/bench-mount.py` benchmarks a live mount (listing time, upload and cold-read speed).
- New rclone backends are declared as data (`BackendDescriptor`, stored as `Backend.rclone`)
  instead of new `switch` arms; `remotes.json` of existing remotes is unchanged.
- CI runs real servers (Nextcloud, SFTP, FTP, S3, SMB/Samba, Azure/Azurite) through macsh's
  own pipeline, compiles the app, and fails a PR with under 80% coverage of its new lines.
- Nightly builds publish again: each push to `main` makes one `nightly-YYYYMMDD-<sha>`
  pre-release (immutable releases forbid reusing a tag) and only the newest is kept.

## [0.1.3] — 2026-10-16

### Added

- **Per-remote performance settings.** Cache mode, read-ahead, buffer size,
  max cache size, directory-cache time and write-back delay can be tuned per
  remote and are validated before saving.
- **Faster NFS.** NFS remotes default to a full read cache with read-ahead and
  a 1s write-back (measured ~2.5 MB/s with `writes` vs ~17 MB/s).
- **GitHub Actions CI** (build, test, coverage report) and a **release
  workflow**: a `v*` tag publishes a release with DMGs and a commit list, and
  every push to `main` refreshes a rolling `nightly` pre-release whose notes
  keep a running change history.
- **Test coverage of `MacshCore` raised from ~13% to ~89%** (SessionManager,
  Mounter, RcloneProcess, HostKeyVerifier, config building and more).

### Changed

- NFS remotes now mount under `~/macsh/<name>` instead of the root-owned
  `/Volumes`.
- Mounting and unmounting no longer block the main thread, so the menu bar
  item stays responsive; a second mount request while one is in flight is
  ignored. rclone gets up to 30s to start listening and is cleaned up on
  failure.
- Editing an SFTP remote shows the saved key file path.

### Fixed

- The SFTP key passphrase is now passed to rclone.
- Mount errors are readable (with the tail of the rclone log) and key files
  are validated up front.
- Unmounting something already unmounted (ejected in Finder, rclone killed) is
  treated as success instead of an error.
- The whole Settings tab button is clickable, not just its label.

## [0.1.1] — 2026-05-04

### Fixed

- **Crash-recovery: no more duplicate `/Volumes/<name>-1`, `<name>-2`
  pileups.** When macsh died ungracefully (SIGKILL, force-quit, crash),
  its child `rclone serve` process and the corresponding `/Volumes/`
  mount survived. On next launch, `autoMountAll` would mount again,
  and NetFS auto-numbered the colliding name. Each subsequent launch
  added another duplicate.

  Startup now reconciles: for each remote, parses `mount` output for an
  existing `/Volumes/<name>` mounted from `http://127.0.0.1:<port>/...`,
  unmounts it, and SIGTERMs the orphan rclone matched by `--addr` port.
  Per-port matching keeps it safe for `macsh-lite` users who may have
  unrelated rclone processes running.

  Verified end-to-end: launch → mount → `kill -9` → relaunch → single
  `/Volumes/<name>`, single rclone child.

## [0.1.0] — 2026-05-04

Initial public release.

### Added

- SFTP/SSH backend: password, existing key file, app-generated ed25519.
- S3-compatible backend: AWS, Cloudflare R2, Backblaze B2, Wasabi,
  MinIO, DigitalOcean Spaces, custom endpoint.
- FTP / FTPS backend: off / explicit / implicit TLS.
- WebDAV mount transport via Apple's `NetFS.framework`
  (`NetFSMountURLSync`). NFS mount transport via `/sbin/mount_nfs`.
  Per-remote toggle plus a global default in Settings.
- Live-updates toggle: when on, rclone serves with
  `--dir-cache-time 10s --vfs-fast-fingerprint` so server-side changes
  appear in ~10 seconds instead of rclone's 5-minute default.
- Edit existing remotes (disabled while mounted). Backend type is
  locked on edit; password fields stay blank with "leave blank to keep"
  semantics.
- Custom rclone path field in Settings — overrides the bundled binary
  for users who want to point at a specific install.
- Login items via `SMAppService.mainApp`. Auto-mount remotes flagged
  `autoMount=true` with exponential backoff (1s → 5s → 30s → 5min cap).
- Host-key TOFU: `ssh-keyscan` on first connect with fingerprint
  confirmation; loud blocking warning if a known key changes.
- Per-remote tailing log window.
- Two build variants from one source tree:
  - `macsh` — bundles `rclone` in `Resources/` (~32 MB DMG).
  - `macsh-lite` — uses `brew install rclone` or any PATH rclone (~600 KB DMG).
- `scripts/build-release.sh` produces both DMGs unsigned, ready to
  upload to GitHub Releases.

### Notes

- Apple Silicon only (arm64). Intel Macs not supported.
- macOS 14 (Sonoma) deployment target.
- Releases are unsigned. First-launch requires
  `xattr -dr com.apple.quarantine /Applications/macsh.app` to clear
  Gatekeeper. Notarized signing is a planned follow-up.

[0.1.1]: https://github.com/AyonPal/macsh/releases/tag/v0.1.1
[0.1.0]: https://github.com/AyonPal/macsh/releases/tag/v0.1.0
