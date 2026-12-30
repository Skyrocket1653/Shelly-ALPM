# Declarative system manifests (Triton)

The default manifest is `/etc/shelly/manifest.toml`. A manifest may instead live in
a dotfiles checkout; select it with `--manifest /path/to/manifest.toml`.
Run as root or authenticate once with the configured privilege elevator.
The root coordinator builds AUR and collection PKGBUILDs as nobody. Named
application targets run with the specified NSS account credentials.

```toml
[alpm.prune]
enabled = true
keep_optional_dependencies = false
keep_unknown_foreign_packages = false

[alpm.aur]
urls = ["https://aur.archlinux.org"]

[pkgbuild]
paths = ["../../../pkgbuilds"]

[flatpak]
prune = true

[appimage]
prune = true

[pkgs]
list = [
    # Boot
    { from = "repo", name = "base" },
    { from = "repo", name = "linux", repository = "core" },
    { from = "repo", name = "linux-firmware" },
    { from = "repo", name = "git" },

    # Desktop
    { from = "aur", name = "example-git" },
    { from = "aur", name = "another-git", url = "https://aur.archlinux.org" },
    { from = "pkgbuild", name = "umbriel-custom" },
    { from = "flatpak", id = "org.mozilla.firefox", remote = "flathub", users = ["system", "bluewy", "jason"] },
    { from = "appimage", name = "example", url = "https://example.org/example.AppImage", users = ["system", "bluewy"] },
    { from = "appimage", name = "another", github = "owner/repository", asset = "*x86_64.AppImage" },

    # Manual packages
    { from = "alpm", name = "shelly-custom", ignore = true },
    { from = "flatpak", id = "org.mozilla.firefox", users = ["aitor"], ignore = true },
    { from = "appimage", name = "manual-image", ignore = true },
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
inspect each named installation. The system-wide installation is always a
managed pruning target, even when there are no Flatpak or AppImage entries
or corresponding settings tables. Named user installations are only managed
when a non-ignored declaration targets that user; removing the last such
declaration leaves that user's installation unmanaged. Shelly never enumerates
all local accounts for pruning. Flatpak pruning covers all remotes within a
managed target, including remotes whose last declaration was removed.
An empty system-wide desired state therefore removes all undeclared system
Flatpak applications and receipt-managed system AppImages, subject to ignores.
Use `[flatpak]` or `[appimage]` with `prune = false` to preserve undeclared
applications, or `--no-prune` for one rebuild/status.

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

## Package object properties

| Source | Identifier | Optional properties |
| --- | --- | --- |
| `repo` | `name` | `repository`, `ignore` |
| `aur` | `name` | `url`, `ignore` |
| `pkgbuild` | `name` | `ignore` |
| `alpm` | `name` | `ignore = true` (required) |
| `flatpak` | `id` | `remote`, `arch`, `branch`, `users`, `ignore` |
| `appimage` | `name` | `source`, `url`, `github`, `asset`, `sha256`, `users`, `ignore` |

Unknown or source-inappropriate properties are invalid. A managed AppImage
requires exactly one of `source`, `url`, or `github`; an ignored AppImage
does not require a download source. Managed Flatpak entries default to
`flathub`; optional architecture and branch pins constrain installs and
updates. A conflicting installed ref is not silently replaced.

### Ignored packages

`ignore = true` protects a declaration from declarative pruning and removes
it from installation, source-specific update and force selections. Ignored
native names protect their mandatory dependency closure irrespective of
native provenance; use `from = "alpm"` when the origin is unknown.
Ignored local recipes do not need a registered PKGBUILD.

The exception is repository updates: the full ALPM system upgrade still
includes ignored repository packages. Ignore does not create a native
hold or alter standalone Shelly commands.

Flatpak and AppImage ignores apply to the specified `users` (default
`["system"]`). A Flatpak ignore without `remote`, `arch` or `branch`
protects any matching application ID in that target; supplied fields
constrain the match. An ignored AppImage protects its named receipt in that
target without requiring a source or verifying or modifying the image.
Ignored application declarations alone do not introduce new named-user prune scopes; they can protect applications in the default system scope.
A name cannot be both managed and ignored in the same native namespace or
application target.

## Semantics

- Use one explicit `list` array under `[pkgs]`. The table may appear before or after backend settings.
  A missing list (including a blank, comment-only or settings-only file) is
  invalid and cannot trigger reconciliation. An explicitly empty `list = []`
  is a valid desired state: it leaves ALPM unmanaged unless configured and
  reconciles system Flatpak and receipt-managed AppImage installations when
  their pruning switches are enabled.
  Organize the list using comments; comments never select a backend or a user.
  The previous root-level package array, category tables, dotted category keys
  and backend-specific package arrays are no longer supported. Move every package into the array
  using the appropriate source discriminator and override properties. Migrate
  old ignored names to entries with `ignore = true`.
- Every object requires `from` and a source-appropriate identifier.
  Duplicate native names and duplicate application IDs/names in the same
  installation target are rejected, including conflicting ignored and managed
  declarations. See [local PKGBUILDs](local-pkgbuilds.md) for collection
  discovery and builds.
- Pruning defaults to **enabled** for declared ALPM packages and for the
  system-wide Flatpak and AppImage scopes, even if those application backends
  have no entries. Set `enabled = false` under `[alpm.prune]`, or
  `prune = false` under `[flatpak]` or `[appimage]` to opt out.
  ALPM keep options default to false. Omitted ALPM is unmanaged.
  Explicit empty ALPM pruning declarations are rejected; an implicit
  ignore-only ALPM policy does not enable pruning. Export and init explicitly
  disable pruning for every backend, even if no applications can be exported,
  so an automatically captured configuration is safe to inspect before opting in.
- ALPM protects declared packages, their transitive mandatory dependencies,
  held/ignored packages and Shelly packages. Optional-only dependencies and
  unknown foreign packages are protected only when their respective keep
  options are true.
  Removals use the native transaction with dependency cascading disabled.
  Repository installations synchronize and perform a full upgrade rather than
  a partial upgrade.
- Each Flatpak source is unique by user target and remote. Pruning touches
  applications across all remotes in a managed installation, not runtimes.
  Removal uses an exact application ref and rechecks its origin. When Flatpak
  is not installed, an empty desired state is skipped; a declared Flatpak
  package still requires the Flatpak utility.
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
  untracked. Human-readable plans use distinct installation and removal tables; updates use
  the shared configured table style. Status JSON contains install/remove arrays,
  a numeric summary, and pruning diagnostics. Rebuild JSON reports the initial
  plan; subsequent human-readable progress is directed to stderr.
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

An explicit per-package `url` accepts a single AUR base URL;
`repository` pins a native repository. An AUR URL wins over the CLI and
manifest default list. Unpinned AUR entries use the CLI `--aur-urls` if supplied, then `[alpm.aur].urls`, then
the system `aur_urls` configuration, whose default is the official AUR.
An explicit source never falls back. Existing foreign package installations
do not by themselves establish provenance; future build and update selection
uses the declared source. Native repository pins remain explicit targets in
full system upgrades and can trigger a reinstall or downgrade to the pinned
repository's version.

## Explicit package actions during update

`dec update list` previews and `dec update run` applies forced targets alongside
ordinary selected updates. The target must be an installed declared package
in a selected backend, and ignored declarations or protected native packages
cannot be forced. Where an application has both managed and ignored user targets,
only the managed targets are eligible.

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
