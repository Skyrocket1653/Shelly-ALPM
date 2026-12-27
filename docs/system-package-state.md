# System package state and build identity

The native CLI uses shared administrator-owned configuration and receipts:

| Purpose | Path |
| --- | --- |
| Package-manager settings | `/etc/shelly/config.toml` |
| Build policy | `/etc/shelly/build.toml` |
| Default declarative manifest | `/etc/shelly/manifest.toml` |
| CLI local recipe collections | `/etc/shelly/pkgbuild-paths.toml` |
| AUR VCS tracking | `/var/lib/shelly/vcs.json` |
| Local build receipts | `/var/lib/shelly/pkgbuild/` |
| AUR checkout/cache | `/var/cache/shelly/aur/` |
| Local recipe snapshots | `/var/cache/shelly/pkgbuild/` |
| Unprivileged build home and reusable local sources | `/var/cache/shelly/build-home/` |
| Temporary executable snapshots | `/var/cache/shelly/runtime/` |

The administrator directories must be root-owned and not group- or world-writable.
The AUR checkout directory, build home, and individual local recipe snapshots
belong to the NSS account `nobody`. Their administrative parent directories
remain root-owned. They are created on demand by privileged native operations.
Known managed directories with valid ownership but missing access bits are
repaired without recursively changing ownership. Actual access to writable
workspaces is checked after dropping to the build account. Do not recursively
chown existing directories to repair them; inspect the ownership first. GTK's
own settings remain per-user; its legacy AppImage install-path preference is
still read for standalone user AppImage operations. Read-only ALPM preview
databases and application/UI caches remain disposable per-user caches.

Native AUR installs and upgrades, declarative changes and collection PKGBUILD
builds use a root coordinator to install dependencies and packages, and use
the existing unprivileged builder boundary for recipe code. The coordinator
uses nobody's credentials, not the login user's credentials. Managed worker
processes drop supplementary groups and cannot gain new privileges through exec. Local recipes
are snapshotted without changing ownership of the original checkout. Direct
root `alpm build` snapshots and retains the workspace; use an ordinary user for
direct source-tree metadata edits. The root coordinator stages its own running executable as a root-owned
read/execute-only file in the runtime cache. This also supports an executable
built inside a private home directory. The account requires access to that
snapshot and installed toolchain, not to the original checkout. Existing source approval, build
sandbox, signing/key and dependency policies remain applicable.

```sh
run0 shelly dec update run -n
run0 shelly pkgbuild install example --no-confirm
run0 shelly alpm build ./PKGBUILD --sync-deps --install --no-confirm
```

Normal non-root mutating collection/declarative operations request elevation
once. `--no-confirm` does not bypass authentication, unsafe review decisions
or signing key requirements. Builds using nobody cannot access private user
SSH/GPG credentials; configure approved public sources and build keys
appropriately. The nobody account is shared on many distributions; avoid
running unrelated untrusted services with the same UID, or use isolation for
untrusted builds.

## Configuration formats

The administrator-editable settings and registered local collections are TOML.
For example, the collection file contains `paths = ["/srv/pkgbuilds"]`.
TOML has no null value; omit optional settings to use defaults.
System TOML uses lowercase snake_case keys (such as `aur_urls` and
`parallel_download_count`). The existing CLI property names (such as
`AurUrls`) and JSON interfaces are unchanged. Previously written PascalCase
TOML keys are accepted and normalized on the next save; specifying both
spellings of one setting is rejected. JSON remains the format for machine-written receipts, VCS state,
and frontend interoperability. AppImage-specific launch settings use
`shelly appimage config NAME --set-env KEY=VALUE`.

Existing system `config.json` is read if TOML does not exist and migrated
on the first privileged read; `pkgbuild-paths.json` is read until the first
registry change writes TOML. Both legacy files are retained. The new TOML
files take precedence; malformed TOML fails instead of silently falling
back to old JSON. Standalone per-user AppImage configuration still uses the
GTK-compatible user JSON override.

## Migration

No legacy user directory is automatically copied into privileged state. Inspect
your old configuration, copy only trusted package-policy settings into
`/etc/shelly/config.toml`, and register the desired collections again with
`shelly pkgbuild path add /absolute/collection`. Keep source recipes and
manifests under trusted administrator control: installing a package is a
privileged act even when its build steps are unprivileged. Existing packages
remain installed; use `--rebuild-untracked` to establish verified local receipts.
