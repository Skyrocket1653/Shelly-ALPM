# Declarative system manifests (Triton)

The default manifest is `/etc/shelly/manifest.toml`. A manifest may instead live in
a dotfiles checkout; select it with `--manifest /path/to/manifest.toml`.
Run as root or authenticate once with the configured privilege elevator.
The root coordinator builds AUR and collection PKGBUILDs as nobody. Named
application targets run with the specified NSS account credentials.

```toml
[alpm]
ignore = ["shelly-custom"]

[alpm.aur]
urls = ["https://aur.archlinux.org"]

[alpm.prune]
enabled = true
keep_optional_dependencies = false
keep_unknown_foreign_packages = false

[flatpak.prune]
enabled = false

[appimage.prune]
enabled = false

[pkgbuild]
paths = ["../../../pkgbuilds"]

[[pkgs.boot]]
repo = ["base", { name = "linux", from = "core" }, "linux-firmware", "git"]

[[pkgs.desktop]]
aur = ["example-git", { name = "another-git", from = "https://aur.archlinux.org" }]
# pkgbuild = ["umbriel-custom"]
flatpak = [
    { id = "org.mozilla.firefox", remote = "flathub", users = ["system", "bluewy", "jason"] }
]
appimage = [
    { name = "example", url = "https://example.org/example.AppImage", users = ["system", "bluewy"] },
    { name = "another", github = "owner/repository", asset = "*x86_64.AppImage" }
]
```

These example AUR/AppImage names and URLs are placeholders. Replace them with real
packages before rebuilding. AppImages can also specify `source = "/absolute/file.AppImage"`
and any AppImage can specify a hexadecimal SHA-256 digest. Github asset selection
uses Shelly's existing release resolver.

Both Flatpak and AppImage entries use `users = ["system", "bluewy", "jason"]`.
`system` denotes a system-wide installation, and `root` is an alias for
`system`, not an installation under /root. Omitted users defaults to
`["system"]`. Empty or duplicate lists are invalid; named accounts must
exist and must not resolve to UID 0. Flatpak remotes must exist for that
installation. AppImages use `/opt/shelly/appimages` system-wide, or
`$HOME/.local/share/shelly/appimages` for the named NSS account. Desktop launchers
go to `/usr/share/applications` or `$HOME/.local/share/applications`.
Shelly does not execute AppImages to extract metadata as root; declarative
launchers are generated from the declared name. Receipts under
`/var/lib/shelly/appimages` track actual target UID, file and checksum.
This declarative store is separate from the legacy standalone AppImage
metadata database, which remains a user-scoped workflow.

Cross-user status and update previews also request authorization so they can
inspect each named installation. Flatpak and AppImage pruning is limited
to declared targets, not all accounts found on the system. To explicitly
prune an AppImage target after its last package declaration is removed:

```toml
[appimage.prune]
enabled = true
users = ["system", "bluewy"]
```

See [system package state](system-package-state.md) for shared paths and migration.

```sh
shelly dec config path
shelly dec config init --manifest ./manifest.toml
shelly dec config validate --manifest ./manifest.toml
shelly dec status --manifest ./manifest.toml --json
shelly dec rebuild --manifest ./manifest.toml --dry-run
shelly dec rebuild --manifest ./manifest.toml --no-prune
shelly dec rebuild --manifest ./manifest.toml
shelly dec update list --manifest ./manifest.toml
shelly dec update run --manifest ./manifest.toml
shelly dec export > manifest.toml
```

Options belong to the specific subcommand: --no-confirm and --dry-run are
available on rebuild; --backends, --no-prune and --json are available on both
rebuild and status. Status previews reconciliation without modifying packages.
Export writes TOML to stdout and
does not consume --manifest. Run shelly dec or shelly dec config for help.

To use the system default, inspect the export and copy it to
`/etc/shelly/manifest.toml` with administrator rights. Initialization refuses to
overwrite an existing file. Export uses recognizable explicitly installed ALPM
packages, foreign explicit packages that cannot be identified as AUR become
ignored. A non-root export groups visible Flatpak applications by installed origin
and target. Legacy AppImages are not exported automatically because an installed
binary is not a reproducible release source.

## Semantics

- Categories under `[[pkgs.<name>]]` are arbitrary organizational labels.
  The longer `[[packages.<name>]]` spelling is also accepted. Each accepts any combination of repo, aur, pkgbuild, flatpak and appimage.
  Duplicate package declarations are rejected across categories. See
  [local PKGBUILDs](local-pkgbuilds.md) for collection discovery and builds.
- Omitted backends are unmanaged. ALPM pruning defaults to **enabled**, with
  both keep options false to match Triton's original required-dependency
  closure. Empty ALPM pruning declarations are rejected. Export and init
  deliberately disable pruning so an exported configuration is safe to inspect.
- ALPM protects declared packages, their transitive mandatory dependencies,
  held/ignored packages and Shelly packages. Optional-only dependencies and
  unknown foreign packages are protected only when their respective keep
  options are true. Flatpak/AppImage pruning defaults to disabled.
- Migrate previous scalar `prune = true/false` settings to
  `[alpm.prune]`, `[flatpak.prune]` or `[appimage.prune]` with `enabled`.
  The former ALPM repo/AUR package-list tables remain accepted, but their
  per-source prune switches are replaced by the single ALPM policy.
  Removals use the native transaction with dependency cascading disabled.
  Repository installations synchronize and perform a full upgrade rather than
  a partial upgrade.
- Each Flatpak source is unique by user target and remote. Pruning touches only
  application IDs from that source (not runtimes). Explicitly empty lists may
  remove the source's managed applications. Removal uses an exact application ref and rechecks its origin.
- AppImage pruning requires a receipt created by a successful manifest
  installation and an exact target, path and checksum match. Unregistered and manually
  installed files are not adopted or pruned automatically. An existing image
  at the managed path without a receipt is a conflict.
- Rebuild confirms installation, refreshes the installed state, and confirms
  removals against the refreshed plan. If installations have not converged,
  removals are refused. Native backends still enforce their transaction checks.
  `--no-confirm` skips both prompts; `--no-prune` disables all removal.
- ALPM removal previews are intentionally deferred if any ALPM install is
  pending, because new packages may require existing dependencies.
- Rebuild installs missing software and reconciles pruning; it does not upgrade
  every installed package.

## Updates

`shelly dec update list` previews updates; `shelly dec update run` applies
them. Both use the same manifest and accept `--backends`
and `--no-devel`. The list command supports `--json`; run supports
`--no-confirm`, `--no-check`, `--reviewed` and `--rebuild-untracked`.
Rebuild also accepts `--no-check`, `--reviewed` and `--aur-urls`.
Both build-capable commands accept `--check`, `--sign` and `--nosign`;
these apply to local and AUR builds. Conflicting check or signing overrides
are rejected. Local builds also support `--prefer-repo-deps` and
`--compression-level 1..5`; those options are not passed to AUR.
`--reviewed` applies only to local PKGBUILD recipes; it skips their builder
review prompt and does not approve AUR package or dependency reviews. Use it
only after independently reviewing the local recipes.

`--no-confirm` is forwarded to the underlying ALPM, AUR and local build
operations. The shared renderer still requests a review when a PKGBUILD review
has security findings; missing signing-key imports are declined automatically.
Authentication is requested once by the coordinator. Starting with run0 avoids further escalation prompts.
The separate `--auto-confirm-cache-clean` option applies to aggregate updates,
not declarative updates.

- ALPM performs a full synchronized repository upgrade, including dependencies
  and installed repository packages outside the manifest. Partial upgrades
  are not supported.
- AUR and local PKGBUILD updates are restricted to declared packages. Local
  collections come only from the manifest, not the CLI registry. Use
  `--rebuild-untracked` once if an existing installation has no trustworthy
  local build receipt. An unknown remote check is shown with its failure reason
  and is not rebuilt automatically. Missing Git revision baselines count as
  untracked. Human-readable plans and updates use tables; JSON stays available.
- Flatpak updates match declared application IDs, target user, origin, architecture
  and branch, and pin the selected commit. Ambiguous branches are refused.
- AppImage updates follow the declared release source and asset selection.
  Local-file sources and SHA-256-pinned images are not automatically advanced.
- Updating does not prune or install missing declarations. Use `dec rebuild`
  for reconciliation. Unmanaged backends are not updated.

This is a non-atomic reconciler across separate package systems: a backend failure
can leave earlier successful installs, updates or removals applied. No rollback is implied.

### Select package sources

`dec status`, `dec rebuild`, `dec update list`, and `dec update run` accept
`--backends` with comma-separated source names or repeated flags, in either
form. Valid names: `repo`, `aur`, `pkgbuild`, `flatpak`, `appimage`, and `alpm`
(a shorthand for `repo,aur,pkgbuild`). With no selector all managed sources
are used. Empty values and unknown names are errors.

```sh
shelly dec status --backends=repo,aur
shelly dec rebuild --backends=pkgbuild --backends=flatpak
shelly dec update run --backends=aur --aur-urls='https://first.example|https://second.example'
shelly dec update list --backends=alpm --aur-urls=https://first.example --aur-urls=https://second.example
```

Only selecting `repo` (directly or through `alpm`) previews the full ALPM
repository upgrade. AUR/local builds may still install required dependencies.
Partial ALPM reconciliation protects packages belonging to unselected sources
and their required dependencies. A matching local receipt establishes local
PKGBUILD provenance; AUR publication alone does not establish how an installed
foreign package was acquired. Ambiguous foreign packages are retained and
reported during partial pruning. Select all ALPM sources to apply the complete
ALPM pruning policy.

`--aur-urls` is ordered. Repeat it or quote a pipe-separated list; encoded
`%7C` remains URL content. Only confirmed package absence triggers a lookup on
the next service. The chosen service supplies package metadata and Git origin.
AUR updates report their source URL in previews.

An explicit per-package `from` accepts a single AUR base URL or native
repository name. It wins over the CLI and manifest default list. Ordinary
strings use the CLI `--aur-urls` if supplied, then `[alpm.aur].urls`, then
the system `aur_urls` configuration, whose default is the official AUR.
An explicit source never falls back. Existing foreign package installations
do not by themselves establish provenance; future build and update selection
uses the declared source. Native repository pins remain explicit targets in
full system upgrades and can trigger a reinstall or downgrade to the pinned
repository's version.

## Explicit package actions during update

`dec update list` previews and `dec update run` applies forced targets alongside
ordinary selected updates. The target must be an installed declared package
in a selected backend, and protected native packages cannot be forced.

```sh
shelly dec update list --rebuild='shelly-custom|umbriel-custom'
shelly dec update run -n -r --rebuild=shelly-custom --rebuild=umbriel-custom
shelly dec update run --clean-build=shelly-custom --redownload=shelly-custom
shelly dec update run --reinstall=linux-cachyos
```

| Option | Supported targets |
| --- | --- |
| `--rebuild` | AUR, local PKGBUILD |
| `--clean-build` | AUR, local PKGBUILD; fresh work directory |
| `--redownload` | AUR, local PKGBUILD; fresh source downloads; remote AppImage |
| `--reinstall` | Repository, Flatpak, AppImage |
| `--rebuild-untracked` | All selected untracked local PKGBUILD packages |

Use `--rebuild` rather than `--reinstall` for buildable packages: a reusable
binary archive is not guaranteed. Repository reinstall uses the full system
upgrade transaction; downloading by itself is not a separate repository
force option. Flatpak reinstalls use the exact installed remote, architecture,
branch and declared user. AppImage reinstall uses the declared source and
retains checksum and file verification. A remote AppImage can also use
`--redownload`. No force option disables review or signature checks.

The `all update` and source-specific `aur update`, `pkgbuild update` and
`repo update` commands offer the corresponding native force options.
Cross-user application reinstalls are scoped through the declarative manifest.
