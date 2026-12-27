# Local PKGBUILD collections

A collection is a directory whose immediate child directories each contain a
PKGBUILD. The package name comes from the recipe's static package-name metadata,
not from its directory name. Split packages are indexed individually. When several collections provide the same name, the first registered or declared
collection takes priority. Duplicate names within a single collection are errors;
unrelated directories without a PKGBUILD are skipped. Re-registering an existing
collection does not change its priority.

```sh
shelly pkgbuild path add ~/exports/git/linux-setup/pkgbuilds
shelly pkgbuild path list
shelly pkgbuild search shelly
shelly pkgbuild list --json
shelly pkgbuild install shelly-custom
shelly pkgbuild install shelly-custom --no-check
shelly pkgbuild install shelly-custom --reviewed
shelly pkgbuild update list
shelly pkgbuild update run
shelly pkgbuild path remove ~/exports/git/linux-setup/pkgbuilds
```

The path registry is stored in
`/etc/shelly/pkgbuild-paths.toml` (administrator-owned, shared across users). Removing a path unregisters it; it does
not delete the recipes or uninstall packages. The declarative manifest has its
own independent `[pkgbuild].paths` list, relative to the manifest's directory.
It does not modify or inherit this registry.

Run as your regular user (Shelly elevates once), or start the root coordinator
directly using `run0`. Shelly copies the recipe and regular auxiliary files
into a private build-account-owned directory under the shared cache
(`/var/cache/shelly/pkgbuild`). The parent remains root-owned. The managed
build account must be able to read, write and traverse the snapshot.
Git internals, top-level `src/` and `pkg/` build directories, Shelly's
staging directories and step scripts, and generated package archives and their
signatures are excluded from both the snapshot and its fingerprint. Keep actual
recipe inputs outside these reserved output names (for example, in `assets/`).
Relative links to retained regular files inside the recipe directory are copied
as regular files, so they can be reviewed and hashed like other inputs. Links
outside the recipe, absolute or dangling links, directory links and special
files are refused with the offending path reported. The per-recipe source directory under `/var/cache/shelly/build-home/sources`
is reused across builds unless the normal Shelly build configuration
specifies a source destination. The original recipe is never rewritten.

Builds go through the ordinary Shelly PKGBUILD coordinator with dependency
synchronization and installation enabled. This retains source review, integrity
checks, package checks (unless explicitly skipped), unprivileged managed-user builds and
native installation. Direct dependencies between explicitly selected local
recipes are ordered before building. Other dependencies use the existing
repository/AUR resolver; unselected local recipes and virtual local providers
are not automatically resolved.

## Updates

- For recipes without a record, a newer static epoch/pkgver/pkgrel is detected
  using the native version comparator. Moving Git recipes without a record
  are reported as untracked. Bootstrap with an explicit install or
  `--rebuild-untracked`. This is an explicit rebuild, which may install a lower
  version if the recipe supplies one.
- After a successful local install, Shelly records the installed package version
  and timestamps, the original recipe's content fingerprint, and moving Git
  commits actually acquired by that build. Records live in
  `/var/lib/shelly/pkgbuild/`.
- Changes to recipe files (including patches) trigger a rebuild candidate. A
  static-version downgrade is not automatically selected.
- Moving Git sources compare the acquired commit with the configured upstream
  branch or HEAD. Tag and commit pins are not automatically advanced.
- Failed remote checks are unknown, not current. Untracked installations need
  an explicit rebuild to establish a trustworthy baseline. Unknown updates
  are not applied automatically, including moving recipes whose acquired Git
  revisions could not be recorded. If installation timestamps
  cannot distinguish a reinstall from cancellation, the receipt is not updated.
- Local recipe sources are never automatically rewritten or git-pulled.
  Update a fixed-release recipe yourself, then run the local update command.

Registered local recipes participate in ordinary CLI `shelly all update list`
and `shelly all update run`. Use `--no-pkgbuild` to skip this source.
A registered local recipe takes precedence over AUR for the same installed
foreign package; packages supplied by a native repository are left to ALPM.
The existing GUI update interface is unchanged.

```sh
shelly pkgbuild update run --rebuild-untracked
shelly all update run --rebuild-untracked
shelly dec update run --rebuild-untracked
```

The declarative command uses its independent manifest paths and updates only
declared local recipes. Each update command supports `--no-devel` to skip
moving-source checks. Declarative rebuild installs missing packages only.

The `--reviewed` flag skips the local recipe review prompt after you have
reviewed the recipe yourself. It does not approve AUR dependency reviews.
`--no-confirm` uses the ordinary safe automatic answers; it does not grant
approval to unreviewed content or unknown signing keys.

Local install and update commands also accept `--check`, `--no-check`,
`--sign` and `--nosign`. Opposing check or signing overrides cannot be combined.

`--prefer-repo-deps` and `--compression-level 1..5` are also available on local
install/update, declarative rebuild/update and aggregate update commands. They
apply to local builds only; AUR uses its own build configuration.

## Explicit rebuild and download requests

Updates normally select packages only when their tracked source or version
changes. To explicitly rebuild an installed package, use a named target:

```sh
shelly pkgbuild update list --rebuild=shelly-custom
shelly pkgbuild update run --rebuild='shelly-custom|umbriel-custom'
shelly pkgbuild update run --clean-build=shelly-custom --redownload=shelly-custom
shelly all update run --backends=pkgbuild --rebuild=shelly-custom
```

All package-list options accept repeated occurrences or a quoted
pipe-separated list. They do not accept an empty list or a wildcard. An
explicit rebuild selects current, unknown and untracked packages, but not
missing, held, ignored or repository-provided packages. Split members selected
from the same local recipe share one build and get independent install receipts.

`--clean-build` selects a new work directory while retaining existing source
caches; `--redownload` uses a separate fresh source destination without deleting
shared download caches. Neither skips checksums, PGP, PKGBUILD approval or the
unprivileged worker. Direct `alpm build`, `pkgbuild install` and `aur install`
already have explicit operands, so these two options are switches there.
AUR custom clean-chroot, historical-commit and dependency-only installs do not
accept those switches; use the normal native AUR build path.
