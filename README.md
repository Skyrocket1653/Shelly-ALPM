![shelly_banner.png](shelly_banner.png)
 
### Powered by

<a href="https://jb.gg/OpenSource">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://www.jetbrains.com/company/brand/img/logo_jb_dos_3.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://resources.jetbrains.com/storage/products/company/brand/logos/jetbrains.svg">
    <img alt="JetBrains logo." src="https://resources.jetbrains.com/storage/products/company/brand/logos/jetbrains.svg">
  </picture>
</a>

## About

Shelly is a modern package manager for Arch Linux designed to be a more user-friendly alternative. Offering a visual interface with a focus on user experience and ease of use. Shelly supports native package operations through `libalpm` or `Shelly.Rlpm`, with libalpm selected by default. It is a complete reimagination of how a user interacts with their Arch Linux system, providing a more intuitive experience.

## Native backend selection

Default builds include both engines. Select RLPM with
`shelly config set NativePackageBackend rlpm`, or restore libalpm with
`shelly config set NativePackageBackend libalpm`. Build the CLI with
`zig build -Dlibalpm=false` for an RLPM-only binary. See the
[backend guide](https://seafoam-labs.org/shelly-alpm/docs/rlpm/) for defaults, packaging,
verification and the remaining release acceptance gates.

## Quick Install

The recommended installation method for Shelly is for CachyOS or using CachyOS packages

```bash
sudo pacman -S shelly
```

This will download and install the latest release, including the UI and CLI tools.

To install with an AUR helper like yay or paru.

```bash
yay -S shelly
```

or

```bash
paru -S shelly
```

## Uninstall

### For standard package removal

```bash
sudo pacman -Rns shelly
```

#### If installed from AUR

```bash
yay -Rns shelly
```

or

```bash
paru -Rns shelly
```

## Features

- **Modern-CLI**: Provides a command-line interface for advanced users and automation, with a focus on ease of use.
- **Native Arch Integration**: Configurable libalpm or RLPM backend, retaining CachyOS extensions.
- **Native Wayland Support**: Front end built using GTK4.
- **Package Management**: Supports searching and filtering for, installing, updating, and removing packages.
- **Repository Management**: Synchronizes with official repositories to keep package lists up to date.
- **AUR Support**: Integration with the Arch User Repository for a wider range of software.
- **Optional Flatpak Support**: Install `shelly-flatpak-backend` to manage
  Flatpak applications alongside native packages without making Flatpak a
  runtime dependency of the base Shelly package.
- **Optional Firmware Support**: Install `fwupd` to update device firmware
  (UEFI/BIOS and peripherals) from the Firmware page without making fwupd a
  runtime dependency of the base Shelly package.

## AUR package availability

`shelly aur install` requires the requested package and any AUR
build dependencies to be listed by the configured AUR service. Cached checkouts
and surviving Git repositories do not authorize building a removed package.
This also applies to `--version` installs. If availability cannot be verified
because the service is unreachable, retry once the connection is restored.

When an unavailable AUR package has an exact match in a configured repository,
Shelly suggests `shelly repo install <package>`. Explicit local builds with
`shelly alpm build /path/to/PKGBUILD` and removal of installed packages remain
available without an AUR availability check.

To build an AUR package in a fresh native build root before installing it:

```bash
shelly aur install --isolated <package>
```

Repository build dependencies stay in the guest; the exported package and its
runtime dependencies are installed on the host. This also supports `--needed`
and `--version`. As with `shelly alpm build --isolated`, AUR-only build dependencies
and package signing are not yet supported. `--isolated` cannot be combined with
`--chroot` or dependency-only installation. See [isolated builds](https://seafoam-labs.org/shelly-alpm/docs/build/#isolated-container-builds--i---isolated)
for requirements and limitations.

## CLI file size display

To select units automatically in CLI size listings and transaction summaries:

```bash
shelly config set FileSizeDisplay Auto
```

`Auto` uses B, KiB, MiB, GiB, or TiB according to the magnitude. Bytes are shown
as integers; larger units are rounded to two decimal places. Negative size
changes retain their sign. Values that round to 1024 in a scaled unit are
shown in the next unit, up to TiB.

The existing `Bytes`, `Megabytes` (MiB), and `Gigabytes` (GiB) options remain
available. `Megabytes` remains the default; restore it with
`shelly config set FileSizeDisplay Megabytes`. This setting affects human-readable
CLI output; structured output keeps numeric byte counts.

## CLI progress animation

`ProgressBarStyle` defaults to `Shell`: a small `<` / `=` shell opens and closes
as progress advances through a line of dots. Completed bars use `=` throughout.
To select it in an existing configuration:

```bash
shelly config set ProgressBarStyle Shell
```

`Blocks` and `Pacman` remain available, and saved style choices are preserved.
Redirected output prints completed progress lines without animation.

## PKGBUILD review

Terminal PKGBUILD reviews show changed lines with three unchanged lines of
context before and after each change. Nearby changes share their context;
omitted sections are marked with the number of hidden lines. First reviews
without a previous PKGBUILD show the complete file.

`CollapsePkgbuildDiff` defaults to `true`, including for existing configurations
that do not contain the setting. To show the full file during review:

```bash
shelly config set CollapsePkgbuildDiff false
```

Restore the collapsed view with `shelly config set CollapsePkgbuildDiff true`.
Security warnings, attached source files, and approval prompts are always
handled as before. This setting controls terminal review output; GUI reviews
continue to receive the complete diff.

## AppImage checks during combined upgrades

To skip AppImage update checks and upgrades during `shelly all update run`:

```bash
shelly config set DisableAppImageUpdateCheck true
```

This applies to `shelly all update run`. Bare `shelly` displays help. The setting defaults to `false`; restore AppImage checks with
`shelly config set DisableAppImageUpdateCheck false`. Explicit
`shelly appimage update run` and `shelly all update list` checks remain available.
The one-time `shelly all update run --no-appimage` flag also skips AppImages.

## Flatpak checks during combined upgrades

To skip Flatpak update checks and upgrades during `shelly all update run`:

```bash
shelly config set DisableFlatpakUpdateCheck true
```

This applies to `shelly all update run`. Bare `shelly` displays help. The setting defaults to `false`; restore Flatpak checks with
`shelly config set DisableFlatpakUpdateCheck false`. Explicit
`shelly flatpak update run` and `shelly all update list` checks remain available.
The one-time `shelly all update run --no-flatpak` flag also skips Flatpak.
This preference can be used together with `DisableAppImageUpdateCheck`.

Flatpak removal accepts mutually exclusive `--user` and `--system` flags; omitting both keeps automatic installation lookup.

## Upgrade cache cleaning

To skip the package-cache cleanup prompt and deletion during `shelly all update run`:

```bash
shelly config set DisableCacheClean true
```

This also applies to upgrade-all aliases and takes precedence over
`AutoConfirmCacheClean`. The setting defaults to `false`; restore the existing
cleanup behavior with `shelly config set DisableCacheClean false`.
Standalone `shelly repo update run` keeps its existing cleanup behavior.
You can still clean the cache manually with `shelly alpm clean --cache`.

Add `--aur-cache` to also delete **everything inside** the shared native AUR
cache (`/var/cache/shelly/aur`):

```bash
shelly alpm clean --cache --aur-cache --dry-run
shelly alpm clean --cache --aur-cache
```

The command previews each cache entry and asks for confirmation before deleting
it. Previewed directories are removed with all their contents, including AUR
PKGBUILDs, checkout history, sources, build trees, package archives, and metadata.
This also removes caches for packages that are no longer installed. The cache
root directory is retained; symlinks are removed without following their targets.
Files outside Shelly's cache are not included.

The shared native AUR cache and managed build home belong to `nobody`.
The root coordinator may remove AUR cache entries; the cache root is retained
and must not be group- or world-writable. Per-user preview and application
caches remain separate. Existing unexpected ownership is rejected rather than
recursively reassigned. Failed build-user delegation never falls back to root.

`--aur-cache` can also be used without `--cache`; standard purify still checks
for corrupted archives. The `--cache` retention count applies only to repository
package archives, not to Shelly's cache. The UI's **Clean Package Cache** action
performs both operations and clears the entire Shelly cache regardless of the
selected repository retention count.

## Roadmap

Upcoming features and development targets:

- **Repository Modification**: Allow modification of supported repositories (In progress).
- **Offline Updates**: Similar functionality to pacman-offline script
- **Layout Customization**: Allow for customization of the individual user experience.

## Prerequisites

- **Devario**, or Arch Linux for the libalpm-enabled variant
- **zig 0.17.1** (for building)
- **vala** (for building)
- **libalpm** (provided by `pacman`; omitted from the CLI build with `-Dlibalpm=false`)

CI installs Zig from the Arch repositories with `pacman -S zig` after a full
system update. Use a Zig version at least as new as the one listed above.

### Optional Prerequisites

- **Flatpak support**: Install both `flatpak` and
  `shelly-flatpak-backend`. The backend is loaded only for a Flatpak operation.
  A base-only Shelly installation keeps ALPM, AUR, AppImage, help, version, and
  completion commands available.

## Installation

### Using PKGBUILD

Since Shelly is designed for Arch Linux, you can build and install it using the provided git `PKGBUILD`:

```bash
git clone https://github.com/Seafoam-Labs/Shelly-ALPM.git
cd Shelly-ALPM
cp PKGBUILD-git PKGBUILD
makepkg -si
```

### Manual Build

Use Zig 0.17.1. Third-party libraries are pinned by URL and content hash in each
component's `build.zig.zon`; Zig downloads them into its package cache on the
first build. Dependencies use unchanged upstream sources, including transitive
dependencies. No vendored copies or dependency source patches are maintained.

To populate the dependency cache before building offline, run
`zig build --fetch=all` in each component you intend to build. Subsequent builds
reuse the downloaded packages.

The native Zig components can be built and tested independently:

```bash
(cd Shelly.Flatpak.Backend && zig build integration-test)
(cd Shelly.Http && zig build test)
(cd Shelly.PackageManager && zig build test)
(cd Shelly.Cli.Zig && zig build test)
(cd Shelly.Ui.Gtk && zig build test)
```

To build both optional configurations and verify their ELF boundaries:

```bash
scripts/test-flatpak-separation.sh
```

## Usage

Run the application from your terminal:

For ui:

```bash
shelly-ui
```

For cli:

```bash
shelly
```

Notifications will be started with the ui, or it can be configured to launch at startup using your systems startup
configuration to run:

```bash
shelly-notifications
```

## Shelly-CLI

Shelly also includes a command-line interface (`shelly-cli`) for users who prefer terminal-based package management. The
CLI provides the same core functionality as the UI but in a scriptable, terminal-friendly format.

### CLI Commands

Full documentation can be viewed on the [Shelly CLI Reference](https://seafoam-labs.org/shelly-alpm/docs/cli-reference/) page.

Clam requires an explicit command path. Running Shelly with no arguments
shows help; a bare package name is an error with help, never an installation.
Use -h, --help or -? on any command, or shelly help alpm build.
Help exits successfully without running the command; malformed arguments report
errors to stderr with command-specific usage and exit status 2.
The utilities group is named utils; util remains a compatibility alias.
Use the command's own help to discover which flags it supports. Operation
flags such as --no-confirm, --aur-urls, --config and --json belong to the
applicable leaf command, not the root or intermediate command groups.

CLI table headers, package-detail fields, and fixed status/action identifiers
use lowercase snake_case (for example `current_version`, `required_by`, and
`update_available`). Command and option names use kebab-case. Package names,
application IDs, paths, URLs, descriptions, units, and diagnostic prose retain
their original spelling. The framed GUI protocol is unchanged, while public
query JSON uses snake_case keys and structured relationships. Scripts should
use `--json` instead of parsing display tables.

### Table and JSON output

The shared CLI table renderer uses `grid` by default, drawing separators
between logical rows. Select a different style in `/etc/shelly/config.toml`:

```toml
table_style = "grid" # grid, compact, rounded, ascii, plain
```

Or use `shelly config set table_style rounded`. The compact style omits
inter-row rules; rounded uses curved outer corners; ascii uses ASCII borders;
plain removes borders. All retain responsive wrapping and a narrow-terminal
fallback. Configuration names are also accepted in their legacy spelling.

Structured reports use nested, width-aware tables for records and arrays.
A list of records becomes a table with named columns; a list of primitive
values has an index and value column. Nested cells reflow into labelled fields
when the terminal is too narrow for their borders. JSON preserves the native
types, including null, booleans and numeric counts. Flat summaries and interactive
transaction prompts retain their concise presentation.

Declarative status/rebuild plans group `install` and `remove` by backend;
update plans group `updates` by backend. Both render the same hierarchy for
`--json` and tables, with a `summary` record. This replaces the earlier
flat declarative action arrays; for example `install.repo` is the list of
repository installations and `summary.install` is the total count.
Fields absent from an entire backend group are omitted and missing values in
other rows are null. Package information includes nested dependency categories,
licenses, reverse relationships and repository origins. Human-readable size
and date formatting is retained for terminal detail views. Public query results represent versioned
relationships as objects, for example
`{"name":"libfoo","operator":">=","version":"2:1.0"}`. Unconstrained
relationships use null for operator/version; optional dependencies also
include description and installed (null if unknown). Lists use arrays, and
mixed-source searches return a single object with separate source arrays.
`shelly config list --json` returns the typed settings using TOML key names.
`--long` pretty-prints query JSON; `--raw` emits compact JSON. These public
schemas are distinct from the stable GUI and internal build-worker protocols.

    shelly repo install minecraft --no-confirm
    shelly repo search minecraft
    shelly repo info minecraft
    shelly alpm query search minecraft
    shelly aur search minecraft --json
    shelly repo install --help

The local ALPM database is selected by the alpm query commands, and exact
repository metadata is selected by repo info. Use `shelly version` for the
version or `shelly version --json` for machine-readable capabilities. Only
`--help`, `-h` and `-?` are inherited; JSON is selected on supporting commands.

Use `--needed` with standard installs to skip same-version reinstalls while still
installing missing packages and allowing upgrades. The flag works before or after
package names, and `-n` remains the separate no-confirm option:

```bash
shelly repo install zed --needed
shelly repo install --needed zed git -n
```

This also applies to local Arch package archives. URL archives are downloaded
before their package metadata can be checked. Without `--needed`, reinstall
behavior is unchanged; Shelly binary archives are unaffected.

For AUR installs, `--needed` skips building and reinstalling packages with the
same installed version, including individual members of split packages:

```bash
shelly aur install --needed yay
shelly aur install yay --needed -n
```

Shelly fetches and reviews the PKGBUILD before checking its generated package
metadata. Dynamic versions and VCS packages may still require a build; the
resulting archives also use `--needed` when installed. With `--version`, the
comparison uses the selected Git commit. Dependency-only installs still check
the requested dependencies even when the parent package is already installed.

Build a PKGBUILD and install the resulting packages in one command, including
any missing build dependencies:

```bash
shelly alpm build -s -l
```

This mirrors `makepkg -si`. Administrator credentials are requested once, up
front: the build itself runs as your regular user, and the elevated
coordinator installs the built archives after the build completes. Like
`makepkg -i`, the install transaction adds only the built archives, so
combine it with `--sync-deps` when the package's dependencies may be missing.

Choose package compression with `shelly alpm build --compression-level 3` (also
supported with `--isolated`). Presets 1–5 range from conservative resource use
to maximum compression effort. Set `package.compression_level` in
`build.toml` for a persistent preference; omission preserves library
defaults. See the [preset mappings and tradeoffs](docs/build.toml.md#package-compression).

Versioned JSON contracts for unattended package-building services are
available. Probe an installed binary with `shelly version --json` before
scheduling a build.

Generate makepkg-compatible SRCINFO from a reviewed PKGBUILD without running
its build lifecycle:

```bash
shelly alpm build --makesrcinfo --reviewed PKGBUILD > .SRCINFO
```

Update source checksums and the adjacent `.SRCINFO` together:

```bash
shelly alpm build PKGBUILD --updpkgsums --reviewed --redownload
```

The path defaults to `./PKGBUILD`. Shelly downloads missing sources, preserves
existing checksum algorithms and `SKIP` entries, and updates generic and
architecture-specific arrays. Recipes without checksum arrays get SHA-256.
Pinned Git tags/commits use deterministic archive checksums; moving references
use `SKIP`. Git sources whose every selected checksum is `SKIP` (including
moving references) are not downloaded: Shelly only probes that the branch or
tag still exists with `git ls-remote`, without transferring objects. Commit
pins cannot be probed this way and are not existence-checked when skipped.
Existing cached downloads are reused; remove a cached file first
when intentionally refreshing a URL whose contents changed.

Both files are staged before publication. Metadata uses the same native
generator as `--makesrcinfo`, including `prepare()` and `pkgver()` when a version
function exists; checksums are refreshed for the resulting sources. Generation
failures leave the original files intact. Progress goes to stderr, and `--json`
reports success. This mode runs as a regular user and cannot be combined with
building, installation, or `--makesrcinfo`.

The AUR builder extracts source archives and decompresses standalone gzip/Unix
compress (`.gz`, `.z`, `.Z`), bzip2 (`.bz2`, `.bz`), xz (`.xz`), and zstd (`.zst`)
files before running `prepare()`. Standalone files must have matching compression
content and extensions. The output uses the source alias with its compression
extension removed: `dsearch-x86_64-1.6.0.gz` becomes `dsearch-x86_64-1.6.0`.
The original compressed file remains in `src`, and `noextract` entries stay
compressed. Decompression rejects output collisions and files exceeding 4 GiB;
failed source preparation discards the staging tree.

Downgrades accept more than one installed package so a package and its
dependencies can move to older versions together in a single transaction:

```bash
shelly alpm downgrade --list-options linux mesa
shelly alpm downgrade --oldest linux mesa
```

`--oldest` selects the oldest candidate for every package, `--no-confirm`
selects the newest candidate for each without prompting, and interactive mode
prompts per package. `--ignore` adds every downgraded package to `IgnorePkg`.
`--target` remains a single-package option and cannot be combined with
multiple packages.

### Declarative package management (Triton)

Use shelly dec to manage a TOML package manifest. See the [declarative
manifest reference](docs/system-manifest.md) for the schema and pruning rules.

    shelly dec status --manifest ./manifest.toml
    shelly dec rebuild --manifest ./manifest.toml --dry-run
    shelly dec rebuild --manifest ./manifest.toml --no-confirm

### CLI Configuration

Shelly-CLI uses administrator-owned TOML configuration at
`/etc/shelly/config.toml`. A privileged first read initializes defaults or
migrates the former system JSON file without removing it. Unprivileged
readers can use defaults or legacy settings without creating system files.
The GTK preferences and standalone user AppImage install-path override remain
per-user.

#### Configuration Options

These are listed on the [Shelly Configuration](https://seafoam-labs.org/shelly-alpm/docs/config/) page.

## Development

Shelly is structured into several components:

- **Shelly.Ui.Gtk**: The native GTK4 desktop application.
- **Shelly.Cli.Zig**: Command-line interface for terminal and UI operations.
- **Shelly.Flatpak.Backend**: Optional versioned shared library containing all
  libflatpak/GLib-native implementation details.
- **Shelly.Http**: Standalone HTTP client with a compatibility TLS implementation.
- **Shelly-Notifications**: Tray service to manage notifactions the Shelly-UI.
- **Shelly.PackageManager**: Configurable libalpm/RLPM plus AUR/AppImage logic plus the
  backend-neutral Flatpak facade and secure loader.

### Building for Development

```bash
scripts/test-flatpak-separation.sh
```

### Running Tests

```bash
(cd Shelly.Flatpak.Backend && zig build test abi-test parity-test integration-test)
(cd Shelly.Http && zig build test)
(cd Shelly.PackageManager && zig build test)
(cd Shelly.Cli.Zig && zig build test)
```

The backend ABI, memory ownership, discovery rules, and version-bump procedure
are documented in [docs/flatpak-backend-abi.md](docs/flatpak-backend-abi.md).

## License

This project is licensed under the GPL-3.0 License – see the [LICENSE](LICENSE) file for details.

### Ordered AUR services and source selection

For commands accepting `--aur-urls`, supply one or several HTTP(S) AUR-compatible
base URLs, in priority order. Repeat the flag or separate the URLs with a literal
pipe (`|`); quote a pipe-separated argument in your shell. A percent-encoded
`%7C` is part of the URL and is not a separator. For example:

```sh
shelly aur install demo --aur-urls=https://first.example --aur-urls=https://second.example
shelly aur update list --aur-urls='https://first.example|https://second.example'
```

The CLI setting `AurUrls` accepts pipe-separated URLs or a JSON array. It is
stored as the TOML array `aur_urls` in `/etc/shelly/config.toml`. Its default is
`["https://aur.archlinux.org"]`. Older `AurUrl` strings are migrated on the
next configuration write; the old CLI setting name remains a compatibility alias.

```sh
shelly config set AurUrls 'https://first.example|https://aur.archlinux.org'
shelly config get AurUrls
``` The first service publishing an exact package name
wins. Missing packages are looked up on later services; RPC/transport errors
stop the lookup. Metadata and checkout origins are matched; incompatible split
package bases from different services are rejected. There is no implicit
official-AUR fallback when a list is supplied.

Declarative manifests can override the default ordered list and pin an
individual package to a repository or a single AUR service:

```toml
[alpm.aur]
urls = ["https://first.example", "https://aur.archlinux.org"]

[pkgs]
list = [
   # Desktop
   { from = "repo", name = "wl-clipboard" },
   { from = "repo", name = "mesa", repository = "extra" },
   { from = "aur", name = "rewaita" },
   { from = "aur", name = "custom-git", url = "https://other.example" },
   { from = "pkgbuild", name = "umbriel-custom", ignore = true },
]
```

The `list` array under `[pkgs]` holds typed package objects and can be organized
with comments. The source discriminator is `from`; repository pins use
`repository`, and AUR pins use `url`. The list must be explicit, even when
empty: a blank or settings-only file is rejected instead of pruning applications.
Pruning defaults to true for declared ALPM packages and system-wide Flatpak
and receipt-managed AppImage installations, even when no application packages
are declared. Named user installations require non-ignored declarations.
Flatpak pruning covers every remote in each managed installation.
Set `enabled = false` under `[alpm.prune]` or `prune = false` under
`[flatpak]` or `[appimage]` to disable it.
For unpinned AUR packages, the precedence is command-line `--aur-urls`,
manifest `alpm.aur.urls`, system `aur_urls`, then the built-in official default.
A per-package override always wins and never falls back to another service.
Use `ignore = true` to leave a package unmanaged and protected from declarative
pruning. Full repository upgrades still include repository packages.
Pinned AUR operations are grouped by their selected service; dependencies
must already be installed, be available in repositories, or be resolvable
by that operation's AUR service list. Existing foreign packages do not
provide proof of their original AUR service; the pin controls future builds
and update checks, not automatic same-version replacement of every existing
foreign package. Repository pins are supplied as explicit native targets in
the full system-upgrade transaction; this can reinstall a pinned package
during another native upgrade to prevent priority-based replacement. A pin
is not a version hold and can select an older version from the chosen repo.

Aggregate and declarative operations accept `--backends` with comma-separated
values or repeated flags: `repo`, `aur`, `pkgbuild`, `flatpak`, `appimage`; `alpm`
selects all three native package sources. For example:

```sh
shelly all update list --backends=aur,pkgbuild --backends=flatpak
shelly dec update run --backends=repo,aur
```

A selected repository update is a full system upgrade. Local/AUR builds can
still install necessary repository dependencies.

### Running a development CLI with systemd run0

```sh
run0 ./zig-out/bin/shelly dec update run --no-confirm --rebuild-untracked
# Or choose run0 for Shelly's own root elevation:
SHELLY_ELEVATOR=run0 ./zig-out/bin/shelly dec update run --no-confirm
```

Root-coordinated build operations use the unprivileged managed build account.
When a child needs to execute Shelly, the coordinator copies its running image
once into a unique root-owned directory under `/var/cache/shelly/runtime`.
The copy is read/execute-only for the builder, and survives replacement of the
original executable during the operation. Actual read, execute and non-write
access are checked under the build UID. Recipe snapshots and source caches
are explicitly writable by the build account, with access checked before use. Normal completion removes the copy;
an abrupt kill can leave a root-owned snapshot behind. No permission changes
to the development checkout or home directory are required.

The elevation backend is separate from dropping privileges: `run0` may be
selected for elevation using `SHELLY_ELEVATOR`; the already-root coordinator
uses `setpriv` to drop to the build account without authentication or opening
a separate PAM session. A failed drop never retries the build as root.
