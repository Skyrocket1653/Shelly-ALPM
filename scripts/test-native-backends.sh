#!/usr/bin/env bash
# Private-root transactions, runtime selection, and installed ELF boundary.
set -euo pipefail
unset LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT
cd "$(dirname "$0")/.."
enabled=${1:-auto}
optimize=${2:-debug}
profile=${3:-pacman}
case "$profile" in pacman|devario) ;; *) echo 'Expected pacman or devario path profile' >&2; exit 2;; esac
case "$enabled" in auto|true|false) ;; *) echo 'Expected auto, true, or false' >&2; exit 2;; esac
stage=$(mktemp -d)
system_config_created=false
cleanup() {
    if [[ "$system_config_created" == true ]]; then
        rm -f /etc/shelly/config.toml /etc/shelly/config.json
        rmdir /etc/shelly
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
# The deployed CLI intentionally uses administrator-owned configuration.
# Only a disposable CI container may exercise writes to the real path.
build_as=()
if [[ ${SHELLY_TEST_SYSTEM_CONFIG:-0} == 1 ]]; then
    [[ $EUID == 0 && ! -e /etc/shelly && ! -L /etc/shelly ]] ||
        { echo 'System config integration requires root and an absent /etc/shelly in a disposable container.' >&2; exit 2; }
    if [[ -n ${SHELLY_TEST_BUILD_USER:-} ]]; then
        chown "$SHELLY_TEST_BUILD_USER" "$stage"
        build_as=(runuser -u "$SHELLY_TEST_BUILD_USER" --)
    fi
fi
# Probe native headers, linking, and runtime loading before choosing a variant.
# Explicit false needs no libalpm tooling; explicit true remains a CI requirement.
if [[ "$enabled" != false ]]; then
    available=false
    pkg_config=$(command -v pkg-config || command -v pkgconf || true)
    if [[ -n "$pkg_config" ]] && "$pkg_config" --exists libalpm; then
        cat > "$stage/alpm-probe.c" <<'PROBE'
#include <alpm.h>
#include <alpm_list.h>
int main(void) { return alpm_version() == 0; }
PROBE
        # pkg-config returns compiler flags separated by shell whitespace.
        read -r -a alpm_flags <<< "$("$pkg_config" --cflags --libs libalpm)"
        if zig cc "$stage/alpm-probe.c" "${alpm_flags[@]}" -o "$stage/alpm-probe" > "$stage/alpm-probe.log" 2>&1 &&
            "$stage/alpm-probe" >> "$stage/alpm-probe.log" 2>&1; then
            available=true
        fi
    fi
    if [[ "$enabled" == auto ]]; then
        enabled=$available
        if [[ "$enabled" == false ]]; then
            echo 'SKIP: libalpm-specific tests (native headers/library unavailable); running RLPM-only tests.' >&2
        fi
    elif [[ "$available" == false ]]; then
        echo 'libalpm=true was requested, but its native headers/library are unavailable. Use auto to skip or false for RLPM-only tests.' >&2
        [[ ! -f "$stage/alpm-probe.log" ]] || cat "$stage/alpm-probe.log" >&2
        exit 1
    fi
fi
build_args=(-Dpath-profile="$profile" -Dlibalpm="$enabled" -Doptimize="$optimize" --summary all)
(cd Shelly.PackageManager && "${build_as[@]}" zig build native-backend-test "${build_args[@]}")
(cd Shelly.Cli.Zig && "${build_as[@]}" zig build test "${build_args[@]}")
(cd Shelly.Cli.Zig && "${build_as[@]}" zig build --prefix "$stage/install" "${build_args[@]}")
# Keep all settings and output in this disposable stage.
export XDG_CONFIG_HOME="$stage/config" XDG_CACHE_HOME="$stage/cache" XDG_DATA_HOME="$stage/data" XDG_STATE_HOME="$stage/state"
unset SUDO_USER SUDO_UID DOAS_USER PKEXEC_UID
cli="$stage/install/bin/shelly"
for name in shelly-rlpm-action-worker shelly-download-worker rlpm-worker-fixture; do
    test ! -e "$stage/install/bin/$name"
done
# Worker protocols must bypass ordinary configuration even when invalid.
if [[ ${SHELLY_TEST_SYSTEM_CONFIG:-0} == 1 ]]; then
    mkdir -m 755 /etc/shelly
    system_config_created=true
    printf '%s\n' 'native_package_backend = "invalid"' > /etc/shelly/config.toml
    chmod 644 /etc/shelly/config.toml
fi
"${build_as[@]}" scripts/test-worker-modes.sh "$cli"
"$cli" --help > "$stage/help"
"$cli" version > /dev/null
"$cli" utils completions bash > "$stage/completions"
"$cli" utils docs > "$stage/docs"
if grep -Eq -- '--internal-(download-worker|rlpm-action-worker)' "$stage/help" "$stage/completions" "$stage/docs"; then
    echo 'Private worker modes appeared in public command documentation' >&2; exit 1
fi
if [[ "$system_config_created" == true ]]; then
    "$cli" config reset > /dev/null
    default=rlpm
    if [[ "$enabled" == true ]]; then default=libalpm; fi
    [[ $("$cli" config get NativePackageBackend) == "$default" ]]
    "$cli" config set NativePackageBackend rlpm > /dev/null
    [[ $("$cli" config get NativePackageBackend) == rlpm ]]
    [[ $("${build_as[@]}" "$cli" config get NativePackageBackend) == rlpm ]]
    grep -Fxq 'native_package_backend = "rlpm"' /etc/shelly/config.toml
    "$cli" config list --json > "$stage/config-list.json"
    "$cli" config list --ui-mode > "$stage/config-ui.txt"
    if [[ "$enabled" == true ]]; then
        "$cli" config set NativePackageBackend libalpm > /dev/null
        [[ $("$cli" config get NativePackageBackend) == libalpm ]]
    else
        if "$cli" config set NativePackageBackend libalpm > "$stage/error" 2>&1; then
            echo 'RLPM-only build accepted libalpm' >&2; exit 1
        fi
        # A saved choice from a different build must remain visible and repairable.
        printf '%s\n' 'native_package_backend = "libalpm"' > /etc/shelly/config.toml
        [[ $("$cli" config get NativePackageBackend) == libalpm ]]
        # Docs and completions skip the backend, so probe with a read-only command.
        if "$cli" alpm query list > "$stage/error" 2>&1; then exit 1; fi
        grep -q 'BackendUnavailable' "$stage/error"
    fi
    printf '%s\n' 'native_package_backend = "unknown"' > /etc/shelly/config.toml
    if "$cli" alpm query list > "$stage/error" 2>&1; then exit 1; fi
    grep -q 'InvalidBackend' "$stage/error"
    "$cli" config set NativePackageBackend rlpm > /dev/null
    [[ $("$cli" config get NativePackageBackend) == rlpm ]]
    # Invalid TOML types must not be silently accepted; reset can recover.
    printf '%s\n' 'native_package_backend = 42' > /etc/shelly/config.toml
    if "$cli" alpm query list > "$stage/error" 2>&1; then exit 1; fi
    "$cli" config reset > /dev/null
    [[ $("$cli" config get NativePackageBackend) == "$default" ]]
    # Omitted settings use the compiled default.
    : > /etc/shelly/config.toml
    [[ $("$cli" config get NativePackageBackend) == "$default" ]]
else
    echo 'Skipping deployed system-config writes; enable only in a disposable root CI container.'
fi
for executable in "$cli"; do
    test -x "$executable"
    readelf -d "$executable" > "$stage/dynamic"
    readelf --dyn-syms --wide "$executable" > "$stage/symbols"
    ldd "$executable" > "$stage/linked"
    if grep -q 'not found' "$stage/linked"; then cat "$stage/linked"; exit 1; fi
    if [[ "$enabled" == false ]]; then
        if grep -Eq 'libalpm|\balpm_' "$stage/dynamic" "$stage/symbols" "$stage/linked"; then
            echo "Unexpected libalpm dependency: $executable" >&2; exit 1
        fi
    else
        grep -q libalpm "$stage/dynamic"
    fi
done
printf 'Native backend matrix passed: libalpm=%s optimize=%s\n' "$enabled" "$optimize"
