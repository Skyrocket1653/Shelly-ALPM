const force = @import("force_options.zig");
const structured = @import("../output/structured.zig");
const std = @import("std");
const pm = @import("PackageManager");
const schema = @import("system_manifest.zig");
const parser = @import("../cli/parser.zig");
const spec = @import("../cli/spec.zig");
const runtime = @import("../runtime/context.zig");
const list = @import("list.zig");
const list_updates = @import("list_updates.zig");
const local_pkgbuild = @import("local_pkgbuild.zig");
const elevation = @import("../runtime/elevation.zig");
const Target = @import("application_target.zig").Target;
const images = @import("scoped_appimage.zig");
const aur_config = @import("../config/aur_url.zig");
const xdg = @import("../runtime/xdg.zig");

const eql = schema.eql;
const contains = schema.contains;
const Backend = enum { repo, aur, pkgbuild, alpm, flatpak, appimage };
const Action = struct {
    backend: Backend,
    name: []const u8,
    scope: []const u8 = "system",
    remote: []const u8 = "",
    directory: []const u8 = "",
    ref: []const u8 = "",
    arch: []const u8 = "",
    recipe: []const u8 = "",
};
const Plan = struct {
    install: std.ArrayList(Action) = .empty,
    remove: std.ArrayList(Action) = .empty,
    alpm_prune_deferred: bool = false,
    ambiguous_foreign_retained: usize = 0,
};

pub fn dispatch(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !?u8 {
    if (!std.mem.startsWith(u8, invocation.command.path, "shelly dec ")) return null;
    return execute(context, invocation) catch |err| {
        try context.stderr.print("Declarative operation failed: {s}. No further actions will be applied.\n", .{@errorName(err)});
        return 1;
    };
}

fn option(invocation: *const parser.Invocation, name: []const u8) ?[]const u8 {
    for (invocation.options) |value| if (eql(value.name, name)) return value.value orelse "true";
    return null;
}
fn enabled(invocation: *const parser.Invocation, name: []const u8) bool {
    return if (option(invocation, name)) |value| !eql(value, "false") else false;
}
const selected = parser.backendSelected;
fn anyAlpm(invocation: *const parser.Invocation) bool {
    return selected(invocation, "repo") or selected(invocation, "aur") or selected(invocation, "pkgbuild");
}
fn allAlpm(invocation: *const parser.Invocation) bool {
    return selected(invocation, "repo") and selected(invocation, "aur") and selected(invocation, "pkgbuild");
}

fn effectiveAurUrls(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, alpm: ?schema.Alpm) ![]const u8 {
    if (aur_config.overrideValue(invocation)) |value| return aur_config.resolve(context, value);
    if (alpm) |config| if (config.aur) |source| if (source.urls) |urls|
        return std.mem.join(context.allocator, "|", urls);
    return aur_config.resolve(context, null);
}

const AurGroup = struct {
    remote: []const u8,
    pinned: bool,
    names: std.ArrayList([]const u8) = .empty,
};

fn addAurGroup(a: std.mem.Allocator, groups: *std.ArrayList(AurGroup), remote: []const u8, pinned: bool, name: []const u8) !void {
    for (groups.items) |*group| {
        if (group.pinned == pinned and eql(group.remote, remote)) {
            try group.names.append(a, name);
            return;
        }
    }
    var group: AurGroup = .{ .remote = remote, .pinned = pinned };
    try group.names.append(a, name);
    try groups.append(a, group);
}

fn execute(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !u8 {
    const command = invocation.command.path["shelly dec ".len..];
    if (eql(command, "rebuild") or eql(command, "update run")) _ = try local_pkgbuild.localBuildOverrides(context, invocation);
    const path = option(invocation, "--manifest") orelse schema.default_path;
    if (eql(command, "config path")) {
        try context.stdout.print("{s}\n", .{path});
        return 0;
    }
    if (eql(command, "export") or eql(command, "config init")) {
        if (eql(command, "config init")) if (try elevation.relaunchIfNeeded(context, invocation.arguments)) |code| return code;
        try @import("../config/native_backend.zig").apply(context);
        var buffer = std.Io.Writer.Allocating.init(context.allocator);
        defer buffer.deinit();
        try exportState(context, &buffer.writer);
        const content = buffer.writer.buffered();
        const checked = try schema.parse(context.allocator, content);
        defer checked.deinit();
        if (eql(command, "export")) {
            try context.stdout.writeAll(content);
        } else {
            if (eql(path, schema.default_path) and !@import("builtin").is_test) {
                try pm.user_account.managed_build.ensureConfigDirectory(context.allocator, context.io);
            } else if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(context.io, parent);
            var file = try std.Io.Dir.cwd().createFile(context.io, path, .{ .exclusive = true });
            defer file.close(context.io);
            if (eql(path, schema.default_path) and !@import("builtin").is_test) try file.setPermissions(context.io, .fromMode(0o644));
            try file.writeStreamingAll(context.io, content);
            try context.stdout.print("Initialized {s} (pruning disabled).\n", .{path});
        }
        return 0;
    }
    const content = try std.Io.Dir.cwd().readFileAlloc(context.io, path, context.allocator, .limited(1024 * 1024));
    defer context.allocator.free(content);
    const parsed = try schema.parse(context.allocator, content);
    defer parsed.deinit();
    if (eql(command, "config show")) {
        try context.stdout.writeAll(content);
        return 0;
    }
    if (eql(command, "config validate")) {
        try validateApplicationUsers(context, parsed.value);
        try context.stdout.print("Valid manifest: {s}\n", .{path});
        return 0;
    }
    // Named users may be offline or different from the invoking account.
    // Elevate once before planning cross-user state or mutating any store.
    const reconcile_prune = (eql(command, "status") or eql(command, "rebuild")) and !enabled(invocation, "--no-prune");
    const flatpak_access = if (parsed.value.flatpak) |config| config.sources.len != 0 or (reconcile_prune and config.prune) else false;
    const appimage_access = if (parsed.value.appimage) |config| config.packages.len != 0 or (reconcile_prune and config.prune) else false;
    if (eql(command, "update run") or (eql(command, "rebuild") and !enabled(invocation, "--dry-run")) or
        (flatpak_access and selected(invocation, "flatpak")) or
        (appimage_access and selected(invocation, "appimage")))
    {
        if (try elevation.relaunchIfNeeded(context, invocation.arguments)) |code| return code;
    }
    try validateApplicationUsers(context, parsed.value);
    try @import("../config/native_backend.zig").apply(context);
    if (option(invocation, "--backends") != null) {
        if ((anyAlpm(invocation) and parsed.value.alpm == null) or
            (selected(invocation, "flatpak") and parsed.value.flatpak == null) or
            (selected(invocation, "appimage") and parsed.value.appimage == null)) return error.UnmanagedBackend;
    }
    var local_index = local_pkgbuild.Index.init(context.allocator);
    defer local_index.deinit();
    const needs_local_index = if (parsed.value.alpm) |alpm|
        (if (alpm.pkgbuild) |source| source.packages.len != 0 else false) or alpm.prune.keep_unknown_foreign_packages
    else
        false;
    if (selected(invocation, "pkgbuild") and needs_local_index and parsed.value.pkgbuild.paths.len != 0) {
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(context.io, path, context.allocator);
        local_index = try local_pkgbuild.discover(context, parsed.value.pkgbuild.paths, std.fs.path.dirname(absolute).?);
    }
    if (eql(command, "update list") or eql(command, "update run")) {
        return executeUpdates(context, invocation, parsed.value, &local_index, eql(command, "update run"));
    }
    const plan = try makePlan(context, invocation, parsed.value, &local_index);
    try showPlan(context, plan, invocation.globals.json);
    if (!eql(command, "rebuild") or enabled(invocation, "--dry-run")) return 0;
    const plan_output = context.stdout;
    defer context.stdout = plan_output;
    if (invocation.globals.json) context.stdout = context.stderr;
    if (plan.install.items.len + plan.remove.items.len == 0) return 0;
    if (!invocation.globals.no_confirm and !try confirm(context, "Apply installations and recheck pruning?")) return 0;
    // Install repository targets together with a full supported system upgrade,
    // before AUR builds, not a partial upgrade.
    try installAll(context, parsed.value, plan.install.items, invocation.globals.no_confirm, enabled(invocation, "--no-check"), enabled(invocation, "--reviewed"), try effectiveAurUrls(context, invocation, parsed.value.alpm), try local_pkgbuild.buildOverrides(context, invocation), try local_pkgbuild.localBuildOverrides(context, invocation));
    const fresh = try makePlan(context, invocation, parsed.value, &local_index);
    if (fresh.install.items.len != 0) return error.InstallationIncomplete;
    if (fresh.remove.items.len == 0) return 0;
    try showPlan(context, fresh, false);
    if (!invocation.globals.no_confirm and !try confirm(context, "Remove the listed undeclared packages?")) return 0;
    try removeAll(context, fresh.remove.items);
    const final = try makePlan(context, invocation, parsed.value, &local_index);
    if (final.install.items.len != 0 or final.remove.items.len != 0) return error.ReconciliationIncomplete;
    return 0;
}

fn confirm(context: *runtime.RuntimeContext, prompt: []const u8) !bool {
    const reader = context.stdin orelse return false;
    try context.stdout.print("{s} [y/N] ", .{prompt});
    try context.stdout.flush();
    const input = (try reader.takeDelimiter('\n')) orelse return false;
    const answer = std.mem.trim(u8, input, " \t\r\n");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

const UpdateRow = struct {
    backend: Backend,
    name: []const u8,
    state: []const u8 = "update_available",
    current_version: []const u8 = "",
    new_version: []const u8 = "",
    scope: []const u8 = "system",
    remote: []const u8 = "",
    recipe: []const u8 = "",
    detail: []const u8 = "",
};

fn validateApplicationUsers(context: *runtime.RuntimeContext, manifest: schema.Manifest) !void {
    var names: std.AutoHashMap(u32, []const u8) = .init(context.allocator);
    defer names.deinit();
    if (manifest.flatpak) |config| {
        for (config.sources) |group| try validateTarget(context, &names, group.users[0]);
        for (config.ignores) |entry| try validateTarget(context, &names, entry.users[0]);
    }
    if (manifest.appimage) |config| {
        for (config.packages) |package| try validateTarget(context, &names, package.users[0]);
    }
}

fn validateTarget(context: *runtime.RuntimeContext, names: *std.AutoHashMap(u32, []const u8), name: []const u8) !void {
    const target = try Target.resolve(context, name);
    defer target.deinit(context.allocator);
    if (target.account) |account| {
        if (names.get(account.uid)) |existing| {
            if (!eql(existing, name)) return error.AmbiguousApplicationUser;
        } else try names.put(account.uid, name);
    }
}

const FlatpakRef = struct {
    id: []const u8,
    remote: []const u8,
    arch: []const u8,
    branch: []const u8,
    commit: []const u8,
};

const FlatpakRefSource = enum { installed, remote };

fn parseFlatpakRefs(a: std.mem.Allocator, output: []const u8, source: FlatpakRefSource) ![]FlatpakRef {
    var refs: std.ArrayList(FlatpakRef) = .empty;
    errdefer refs.deinit(a);
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = fields.next() orelse return error.InvalidFlatpakOutput;
        const remote = fields.next() orelse return error.InvalidFlatpakOutput;
        const arch = fields.next() orelse return error.InvalidFlatpakOutput;
        const branch = fields.next() orelse return error.InvalidFlatpakOutput;
        const commit = switch (source) {
            .installed => "",
            .remote => fields.next() orelse return error.InvalidFlatpakOutput,
        };
        if (fields.next() != null or !schema.token(id) or !schema.token(remote) or !schema.token(arch) or !schema.token(branch)) return error.InvalidFlatpakOutput;
        try refs.append(a, .{ .id = id, .remote = remote, .arch = arch, .branch = branch, .commit = commit });
    }
    return refs.toOwnedSlice(a);
}

// Installed refs use a different column vocabulary from remote refs:
// list has active/latest, while remote-ls has commit. Only updates need a commit.
const flatpak_installed_columns = "--columns=application:f,origin:f,arch:f,branch:f";
const flatpak_remote_columns = flatpak_installed_columns ++ ",commit:f";

fn flatpakRefs(context: *runtime.RuntimeContext, target: Target) ![]FlatpakRef {
    return parseFlatpakRefs(context.allocator, try target.flatpak(context, &.{ "list", "--app", flatpak_installed_columns }), .installed);
}

fn fullRef(a: std.mem.Allocator, ref: FlatpakRef) ![]const u8 {
    return std.fmt.allocPrint(a, "app/{s}/{s}/{s}", .{ ref.id, ref.arch, ref.branch });
}

fn validateFlatpakCommit(commit: []const u8, length: usize) !void {
    if (commit.len != length) return error.InvalidFlatpakCommit;
    for (commit) |c| if (!std.ascii.isHex(c)) return error.InvalidFlatpakCommit;
}

fn resolveFlatpakCommit(context: *runtime.RuntimeContext, target: Target, ref: FlatpakRef) ![]const u8 {
    if (ref.commit.len == 64) {
        try validateFlatpakCommit(ref.commit, 64);
        return ref.commit;
    }
    // Some Flatpak versions abbreviate remote-ls commits even for machine output.
    // Obtain the full hash for this exact ref, and reject a changed publication.
    try validateFlatpakCommit(ref.commit, 12);
    const output = try target.flatpak(context, &.{ "remote-info", "--show-commit", ref.remote, try fullRef(context.allocator, ref) });
    return checkedFlatpakCommit(ref.commit, output);
}

fn checkedFlatpakCommit(prefix: []const u8, output: []const u8) ![]const u8 {
    const commit = std.mem.trim(u8, output, " \t\r\n");
    try validateFlatpakCommit(commit, 64);
    if (!std.mem.startsWith(u8, commit, prefix)) return error.InvalidFlatpakCommit;
    return commit;
}

fn flatpakPin(group: schema.FlatpakSource, id: []const u8) schema.FlatpakPin {
    for (group.pins) |pin| if (eql(pin.id, id)) return pin;
    return .{ .id = id };
}

fn matchesOptional(expected: ?[]const u8, actual: []const u8) bool {
    return if (expected) |value| eql(value, actual) else true;
}

fn flatpakPinMatches(group: schema.FlatpakSource, ref: FlatpakRef) bool {
    const pin = flatpakPin(group, ref.id);
    return matchesOptional(pin.arch, ref.arch) and matchesOptional(pin.branch, ref.branch);
}

fn flatpakIgnored(config: schema.Flatpak, target: []const u8, ref: FlatpakRef) bool {
    for (config.ignores) |entry| {
        if (eql(entry.users[0], target) and eql(entry.id, ref.id) and matchesOptional(entry.remote, ref.remote) and matchesOptional(entry.arch, ref.arch) and matchesOptional(entry.branch, ref.branch)) return true;
    }
    return false;
}

fn flatpakDeclared(config: schema.Flatpak, target: []const u8, ref: FlatpakRef) bool {
    for (config.sources) |group| {
        if (eql(group.users[0], target) and eql(group.remote, ref.remote) and contains(group.packages, ref.id) and flatpakPinMatches(group, ref)) return true;
    }
    return false;
}

fn appimageDeclared(config: schema.AppImage, target: []const u8, name: []const u8) bool {
    // Includes ignored declarations: their receipts are protected from pruning.
    for (config.packages) |package| if (eql(package.users[0], target) and eql(package.name, name)) return true;
    return false;
}

const FlatpakUpdate = struct { target: []const u8, ref: FlatpakRef };
const ImageUpdate = struct { package: schema.AppImagePackage, update: pm.appimage.AppImageUpdate };

fn repoPin(packages: []const schema.Package, name: []const u8) ?[]const u8 {
    for (packages) |package| if (eql(package.name, name)) return package.from;
    return null;
}

fn collectRepoPins(context: *runtime.RuntimeContext, packages: []const schema.Package, targets: *std.ArrayList([]const u8), rows: *std.ArrayList(UpdateRow)) !usize {
    var has_pins = false;
    for (packages) |package| if (package.from != null) {
        has_pins = true;
        break;
    };
    if (!has_pins) return 0;
    const a = context.allocator;
    const database_path = try xdg.previewDatabase(context);
    defer a.free(database_path);
    const manager = try pm.Manager.init(a, context.environ, .{
        .config_path = context.config_path,
        .use_root = false,
        .temp_root_path = database_path,
    });
    defer manager.deinit();
    const available = try manager.get_available_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(a, available);
    var count: usize = 0;
    for (packages) |package| {
        const origin = package.from orelse continue;
        const name = try a.dupeSentinel(u8, package.name, 0);
        defer a.free(name);
        var installed = (try manager.get_single_installed_package(name)) orelse continue;
        defer installed.deinit(a);
        const candidate = for (available) |item| {
            if (eql(item.name_value, package.name) and eql(item.repository_value orelse "", origin)) break item;
        } else {
            try context.stderr.print("Declared repository {s} does not provide {s}.\n", .{ origin, package.name });
            return error.PackageNotFound;
        };
        try targets.append(a, try schema.repoTarget(a, package));
        if (eql(installed.version_value, candidate.version_value) and eql(installed.installed_from_value orelse installed.repository_value orelse "", origin)) continue;
        count += 1;
        try rows.append(a, .{
            .backend = .repo,
            .name = package.name,
            .current_version = try a.dupe(u8, installed.version_value),
            .new_version = try a.dupe(u8, candidate.version_value),
            .remote = origin,
        });
    }
    return count;
}

// Resolve every forced name before planning or applying any mutation.
fn validateForceRequests(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, manifest: schema.Manifest, requests: []const force.Request) !void {
    const a = context.allocator;
    for (requests) |request| {
        var backend: ?Backend = null;
        var ignored_match = false;
        if (manifest.alpm) |alpm| {
            if (alpm.pkgbuild) |source| if (contains(source.packages, request.name)) {
                backend = .pkgbuild;
            };
            if (alpm.repo) |source| for (source.packages) |package| if (eql(package.name, request.name)) {
                backend = .repo;
                break;
            };
            if (alpm.aur) |source| for (source.packages) |package| if (eql(package.name, request.name)) {
                backend = .aur;
                break;
            };
            if (anyAlpm(invocation) and contains(alpm.ignore, request.name)) ignored_match = true;
        }
        if (manifest.flatpak) |config| {
            for (config.sources) |group| if (contains(group.packages, request.name)) {
                if (backend != null and backend.? != .flatpak) return force.reject(context, request, "ambiguous backend");
                backend = .flatpak;
            };
            for (config.ignores) |entry| if (selected(invocation, "flatpak") and eql(entry.id, request.name)) {
                ignored_match = true;
            };
        }
        if (manifest.appimage) |config| for (config.packages) |package| if (eql(package.name, request.name)) {
            if (package.ignore) {
                if (selected(invocation, "appimage")) ignored_match = true;
                continue;
            }
            if (backend != null and backend.? != .appimage) return force.reject(context, request, "ambiguous backend");
            backend = .appimage;
        };
        const target = backend orelse return force.reject(context, request, if (ignored_match) "protected by manifest ignore" else "package is not declared");
        if (!selected(invocation, @tagName(target))) return force.reject(context, request, "backend is not selected");
        switch (target) {
            .repo, .flatpak => if (request.kind != .reinstall) return force.reject(context, request, "use --reinstall for this backend"),
            .aur, .pkgbuild => if (request.kind == .reinstall) return force.reject(context, request, "use --rebuild for buildable packages"),
            .appimage => if (request.kind != .reinstall and request.kind != .redownload) return force.reject(context, request, "use --reinstall or --redownload for AppImage"),
            .alpm => unreachable,
        }
        if (target == .repo or target == .aur or target == .pkgbuild) {
            const manager = try pm.Manager.init(a, context.environ, .{ .config_path = context.config_path, .use_root = false });
            defer manager.deinit();
            var held = try manager.get_held_packages();
            defer held.deinit(a);
            var ignored = try manager.get_ignored_packages();
            defer ignored.deinit(a);
            for (held.items) |name| if (eql(name, request.name)) return force.reject(context, request, "held package");
            for (ignored.items) |name| if (eql(name, request.name)) return force.reject(context, request, "ignored package");
            var installed = (try manager.get_single_installed_package(try a.dupeSentinel(u8, request.name, 0))) orelse return force.reject(context, request, "not installed; use dec rebuild");
            defer installed.deinit(a);
            const foreign = try manager.get_foreign_packages();
            defer pm.Manager.OwnedPackage.deinitSlice(a, foreign);
            if ((target != .repo) != isForeign(foreign, request.name)) return force.reject(context, request, "installed package does not match declared native backend");
        }
    }
}

fn executeUpdates(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, manifest: schema.Manifest, local_index: *const local_pkgbuild.Index, run: bool) !u8 {
    const a = context.allocator;
    const check = list_updates.CheckOptions{
        .no_devel = enabled(invocation, "--no-devel"),
        .aur_url = if (manifest.alpm != null and anyAlpm(invocation)) try effectiveAurUrls(context, invocation, manifest.alpm) else null,
    };
    const rebuild_untracked = enabled(invocation, "--rebuild-untracked");
    const requests = try force.requests(a, invocation);
    try validateForceRequests(context, invocation, manifest, requests);
    var rows: std.ArrayList(UpdateRow) = .empty;
    var native: ?list_updates.Result = null;
    defer if (native) |*result| result.deinit(a);
    var local_rows: []const local_pkgbuild.UpdateRow = &.{};
    var aur_targets: std.ArrayList(AurGroup) = .empty;
    var forced_aur: std.ArrayList(schema.Package) = .empty;
    const ForcedFlatpak = struct { target: []const u8, ref: FlatpakRef };
    var forced_flatpak: std.ArrayList(ForcedFlatpak) = .empty;
    var forced_images: std.ArrayList(schema.AppImagePackage) = .empty;
    var repo_pins: std.ArrayList([]const u8) = .empty;
    var flatpak_targets: std.ArrayList(FlatpakUpdate) = .empty;
    var image_targets: std.ArrayList(ImageUpdate) = .empty;
    defer {
        for (image_targets.items) |item| item.update.deinit(a);
        image_targets.deinit(a);
    }
    var repo_updates: usize = 0;

    if (anyAlpm(invocation)) if (manifest.alpm) |alpm| {
        const declared_local = if (alpm.pkgbuild) |source| source.packages else &.{};
        if (selected(invocation, "pkgbuild")) {
            const mutable = try a.dupe(local_pkgbuild.UpdateRow, try local_pkgbuild.collectUpdates(context, local_index, declared_local, check.no_devel));
            try local_pkgbuild.forceRows(context, mutable, requests, false);
            local_rows = mutable;
        }
        for (local_rows) |row| try rows.append(a, .{
            .backend = .pkgbuild,
            .name = row.name,
            .state = @tagName(row.state),
            .recipe = row.path,
            .detail = row.detail,
        });
        // ALPM requires a full synchronized system upgrade. Include all
        // repository updates, even implicit dependencies or undeclared
        // installed repository packages; never do a partial upgrade.
        if (selected(invocation, "repo")) {
            native = try list_updates.collectUpdates(context, .standard, check);
            repo_updates = native.?.standard.items.len;
            const declared_repo = if (alpm.repo) |source| source.packages else &.{};
            for (native.?.standard.items) |update| {
                if (repoPin(declared_repo, update.name) != null or repoPin(declared_repo, update.old_name) != null) {
                    repo_updates -= 1;
                    continue;
                }
                try rows.append(a, .{
                    .backend = .repo,
                    .name = update.name,
                    .current_version = update.current_version,
                    .new_version = update.new_version,
                    .remote = update.repository,
                });
            }
            repo_updates += try collectRepoPins(context, declared_repo, &repo_pins, &rows);
            for (declared_repo) |package| {
                if (!force.matches(requests, package.name, .reinstall)) continue;
                const target = try schema.repoTarget(a, package);
                if (!contains(repo_pins.items, target)) try repo_pins.append(a, target);
                repo_updates += 1;
                try rows.append(a, .{ .backend = .repo, .name = package.name, .state = "forced_reinstall" });
            }
        }
        const declared_aur = if (alpm.aur) |source| source.packages else &.{};
        if (selected(invocation, "aur") and declared_aur.len != 0) {
            var groups: std.ArrayList(AurGroup) = .empty;
            for (declared_aur) |package| {
                if (force.builds(requests, package.name)) {
                    try forced_aur.append(a, package);
                    try rows.append(a, .{ .backend = .aur, .name = package.name, .state = "forced_rebuild", .detail = if (force.matches(requests, package.name, .redownload)) "Fresh sources" else if (force.matches(requests, package.name, .clean_build)) "Fresh work directory" else "Explicit rebuild" });
                } else try addAurGroup(a, &groups, package.from orelse check.aur_url.?, package.from != null, package.name);
            }
            for (groups.items) |group| {
                var scoped = check;
                scoped.aur_url = group.remote;
                scoped.aur_targets = group.names.items;
                scoped.require_aur_publication = group.pinned;
                var result = try list_updates.collectUpdates(context, .aur, scoped);
                defer result.deinit(a);
                for (result.aur.items) |update| {
                    const name = try a.dupe(u8, update.name);
                    try addAurGroup(a, &aur_targets, group.remote, group.pinned, name);
                    try rows.append(a, .{ .backend = .aur, .name = name, .current_version = try a.dupe(u8, update.version), .new_version = try a.dupe(u8, update.new_version), .remote = try a.dupe(u8, update.aur_base) });
                }
            }
        }
    };

    if (selected(invocation, "flatpak")) if (manifest.flatpak) |config| {
        for (config.sources) |group| {
            const target = try Target.resolve(context, group.users[0]);
            defer target.deinit(a);
            const installed = try flatpakRefs(context, target);
            for (group.packages) |name| {
                if (!force.matches(requests, name, .reinstall)) continue;
                var match: ?FlatpakRef = null;
                for (installed) |item| {
                    if (!eql(item.id, name)) continue;
                    if (match != null or !eql(item.remote, group.remote) or !flatpakPinMatches(group, item)) return error.AmbiguousFlatpakUpdate;
                    match = item;
                }
                const ref = match orelse return force.reject(context, .{ .kind = .reinstall, .name = name }, "Flatpak not installed in declared target");
                try forced_flatpak.append(a, .{ .target = target.name, .ref = ref });
                try rows.append(a, .{ .backend = .flatpak, .name = name, .scope = target.name, .remote = group.remote, .state = "forced_reinstall" });
            }
            const remote = try parseFlatpakRefs(a, try target.flatpak(context, &.{ "remote-ls", "--app", "--all", "--arch=*", "--updates", flatpak_remote_columns, group.remote }), .remote);
            for (remote) |candidate| {
                var ref = candidate;
                if (!eql(ref.remote, group.remote) or !flatpakDeclared(config, target.name, ref) or force.matches(requests, ref.id, .reinstall)) continue;
                var matches: usize = 0;
                var exact = false;
                for (installed) |item| {
                    if (!eql(item.id, ref.id)) continue;
                    matches += 1;
                    if (eql(item.remote, ref.remote) and eql(item.arch, ref.arch) and eql(item.branch, ref.branch)) exact = true;
                }
                if (!exact) continue;
                if (matches != 1) return error.AmbiguousFlatpakUpdate;
                ref.commit = try resolveFlatpakCommit(context, target, ref);
                try flatpak_targets.append(a, .{ .target = target.name, .ref = ref });
                try rows.append(a, .{ .backend = .flatpak, .name = ref.id, .scope = target.name, .remote = ref.remote, .new_version = ref.commit });
            }
        }
    };

    if (selected(invocation, "appimage")) if (manifest.appimage) |config| {
        for (config.packages) |package| {
            if (package.ignore) continue;
            const target = try Target.resolve(context, package.users[0]);
            defer target.deinit(a);
            const forced = force.matches(requests, package.name, .reinstall) or force.matches(requests, package.name, .redownload);
            const record = (try images.receipt(context, target, package.name)) orelse {
                if (forced) return error.AppImageNotInstalled;
                continue;
            };
            if (!try target.exists(context, record.path)) {
                if (forced) return error.AppImageNotInstalled;
                continue;
            }
            try images.verifyReceipt(context, target, record);
            if (forced) {
                if (package.source != null and force.matches(requests, package.name, .redownload)) return error.LocalAppImageCannotBeDownloaded;
                try forced_images.append(a, package);
                try rows.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .current_version = record.version, .state = "forced_reinstall" });
                continue;
            }
            if (!eql(record.declaration, try images.signature(context, package))) {
                try rows.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .state = "manifest_changed_run_rebuild" });
                continue;
            }
            if (package.sha256 != null or package.source != null) {
                try rows.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .state = "pinned_or_local_source", .current_version = record.version });
                continue;
            }
            const candidate = (try images.available(context, package, record.version)) orelse {
                try rows.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .state = "unknown", .current_version = record.version });
                continue;
            };
            if (!candidate.is_update_available or candidate.version.len == 0) {
                candidate.deinit(a);
                continue;
            }
            if (!std.mem.startsWith(u8, candidate.download_url, "https://")) {
                candidate.deinit(a);
                return error.InvalidAppImageUrl;
            }
            try image_targets.append(a, .{ .package = package, .update = candidate });
            try rows.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .current_version = record.version, .new_version = candidate.version });
        }
    };

    const local_updates = local_pkgbuild.hasUpdates(local_rows, rebuild_untracked);
    const has_updates = repo_updates != 0 or aur_targets.items.len != 0 or forced_aur.items.len != 0 or local_updates or flatpak_targets.items.len != 0 or forced_flatpak.items.len != 0 or image_targets.items.len != 0 or forced_images.items.len != 0;
    var untracked_count: usize = 0;
    if (rebuild_untracked) for (local_rows) |row| {
        if (row.state == .untracked) untracked_count += 1;
    };
    try structured.write(context, .{
        .updates = try groupReport(a, rows.items),
        .summary = .{
            .full_alpm_upgrade = native != null,
            .has_updates = has_updates,
            .rebuild_untracked = untracked_count,
        },
    }, invocation.globals.json);
    if (!invocation.globals.json) {
        if (native != null) try context.stdout.writeAll("ALPM repository updates are a full system upgrade (no partial upgrades).\n");
        if (untracked_count != 0) try context.stdout.print("Rebuild {d} untracked local package(s) to establish their baseline.\n", .{untracked_count});
        if (!has_updates) try context.stdout.writeAll("No selected updates to apply.\n");
    }
    const previous_output = context.stdout;
    defer context.stdout = previous_output;
    if (invocation.globals.json) context.stdout = context.stderr;
    if (!run or !has_updates) return 0;
    if (!invocation.globals.no_confirm and !try confirm(context, "Apply these updates?")) return 0;

    // Upgrade the native system before compiling local/AUR packages.
    if (native != null and (repo_updates != 0 or local_updates or aur_targets.items.len != 0 or forced_aur.items.len != 0)) {
        if (repo_pins.items.len == 0) {
            try invoke(context, &.{ "upgrade", "standard", "--no-confirm" });
        } else {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(a, &.{ "install", "standard", "--upgrade", "--no-confirm" });
            try args.appendSlice(a, repo_pins.items);
            try invoke(context, args.items);
        }
    }
    try local_pkgbuild.applyUpdates(context, local_rows, rebuild_untracked, invocation.globals.no_confirm, enabled(invocation, "--no-check"), enabled(invocation, "--reviewed"), check.aur_url, try local_pkgbuild.localBuildOverrides(context, invocation));
    for (aur_targets.items) |group| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "update", "aur" });
        if (invocation.globals.no_confirm) try args.append(a, "--no-confirm");
        if (enabled(invocation, "--no-check")) try args.append(a, "--no-check");
        try args.appendSlice(a, try local_pkgbuild.buildOverrides(context, invocation));
        try args.appendSlice(a, &.{ "--aur-url", group.remote });
        try args.appendSlice(a, group.names.items);
        try invoke(context, args.items);
    }
    for (forced_aur.items) |package| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "install", "aur", "--aur-url", package.from orelse check.aur_url.? });
        if (invocation.globals.no_confirm) try args.append(a, "--no-confirm");
        if (enabled(invocation, "--no-check")) try args.append(a, "--no-check");
        try args.appendSlice(a, try force.builderFlags(a, try local_pkgbuild.buildOverrides(context, invocation), requests, package.name));
        try args.append(a, package.name);
        try invoke(context, args.items);
    }
    for (forced_flatpak.items) |item| {
        const target = try Target.resolve(context, item.target);
        defer target.deinit(a);
        // Bind to the exact installed origin, architecture and branch.
        var matches: usize = 0;
        var exact = false;
        for (try flatpakRefs(context, target)) |ref| {
            if (!eql(ref.id, item.ref.id)) continue;
            matches += 1;
            if (eql(ref.remote, item.ref.remote) and eql(ref.arch, item.ref.arch) and eql(ref.branch, item.ref.branch)) exact = true;
        }
        if (matches != 1 or !exact) return error.FlatpakUpdateTargetChanged;
        _ = try target.flatpak(context, &.{ "install", "--noninteractive", "--assumeyes", "--reinstall", item.ref.remote, try fullRef(a, item.ref) });
    }
    for (forced_images.items) |package| {
        const target = try Target.resolve(context, package.users[0]);
        defer target.deinit(a);
        try images.install(context, target, package, null);
    }
    for (flatpak_targets.items) |item| {
        const target = try Target.resolve(context, item.target);
        defer target.deinit(a);
        const installed = try flatpakRefs(context, target);
        var matches: usize = 0;
        var exact = false;
        for (installed) |ref| {
            if (!eql(ref.id, item.ref.id)) continue;
            matches += 1;
            if (eql(ref.remote, item.ref.remote) and eql(ref.arch, item.ref.arch) and eql(ref.branch, item.ref.branch)) exact = true;
        }
        if (matches != 1 or !exact) return error.FlatpakUpdateTargetChanged;
        _ = try target.flatpak(context, &.{ "update", "--noninteractive", "--assumeyes", try std.fmt.allocPrint(a, "--commit={s}", .{item.ref.commit}), try fullRef(a, item.ref) });
    }
    for (image_targets.items) |item| {
        const target = try Target.resolve(context, item.package.users[0]);
        defer target.deinit(a);
        try images.install(context, target, item.package, item.update);
    }
    return 0;
}

fn makePlan(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, manifest: schema.Manifest, local_index: *const local_pkgbuild.Index) !Plan {
    var plan: Plan = .{};
    const prune = !enabled(invocation, "--no-prune");
    if (anyAlpm(invocation)) if (manifest.alpm) |alpm| try planAlpm(context, invocation, alpm, prune, &plan, local_index);
    if (selected(invocation, "flatpak")) if (manifest.flatpak) |flatpak| try planFlatpak(context, flatpak, prune, &plan);
    if (selected(invocation, "appimage")) if (manifest.appimage) |appimage| try planAppImage(context, appimage, prune, &plan);
    return plan;
}

fn planAlpm(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, alpm: schema.Alpm, prune: bool, plan: *Plan, local_index: *const local_pkgbuild.Index) !void {
    const allocator = context.allocator;
    var state = try list.runReal(context, .standard, .{ .required_by = true, .optional_for = true, .show_hidden = true });
    defer state.deinit(allocator);
    const installed = state.standard.items;
    const manager = try pm.Manager.init(allocator, context.environ, .{ .config_path = context.config_path, .use_root = false });
    defer manager.deinit();
    const foreign = try manager.get_foreign_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(allocator, foreign);

    const repo = if (alpm.repo) |source| source.packages else &.{};
    const aur = if (alpm.aur) |source| source.packages else &.{};
    const local = if (alpm.pkgbuild) |source| source.packages else &.{};
    for (if (selected(invocation, "repo")) repo else &.{}) |target| {
        var found = false;
        for (installed) |item| {
            if (!eql(item.name, target.name) or isForeign(foreign, item.name)) continue;
            if (target.from) |origin| {
                if (!eql(item.installed_from orelse item.repository, origin)) continue;
            }
            found = true;
        }
        if (!found) try plan.install.append(allocator, .{ .backend = .repo, .name = try schema.repoTarget(allocator, target) });
    }
    const aur_urls = if (selected(invocation, "aur") and aur.len != 0 or alpm.prune.keep_unknown_foreign_packages) try effectiveAurUrls(context, invocation, alpm) else "";
    for (if (selected(invocation, "aur")) aur else &.{}) |target| {
        var found = false;
        for (installed) |item| if (eql(item.name, target.name)) {
            if (!isForeign(foreign, item.name)) return error.AurSourceConflict;
            found = true;
            break;
        };
        if (!found) try plan.install.append(allocator, .{ .backend = .aur, .name = target.name, .remote = target.from orelse aur_urls });
    }
    for (if (selected(invocation, "pkgbuild")) local else &.{}) |target| {
        const recipe = local_index.get(target) orelse {
            try context.stderr.print("No local PKGBUILD provides {s}.\n", .{target});
            return error.UnknownLocalPackage;
        };
        var found = false;
        for (installed) |item| if (eql(item.name, target)) {
            if (!isForeign(foreign, item.name)) return error.LocalPkgbuildSourceConflict;
            found = true;
            break;
        };
        if (!found) try plan.install.append(allocator, .{ .backend = .pkgbuild, .name = target, .recipe = recipe.path });
    }
    if (!prune or !alpm.prune.enabled) return;
    if (plan.install.items.len != 0) {
        plan.alpm_prune_deferred = true;
        return;
    }
    var held = try manager.get_held_packages();
    defer held.deinit(allocator);
    var ignored = try manager.get_ignored_packages();
    defer ignored.deinit(allocator);
    // Unknown foreign packages are only protected when explicitly requested.
    var aur_state: ?list.Result = if (alpm.prune.keep_unknown_foreign_packages) try list.runReal(context, .aur, .{ .show_hidden = true, .aur_url = aur_urls }) else null;
    defer if (aur_state) |*value| value.deinit(allocator);
    var keep: std.StringHashMap(void) = .init(allocator);
    defer keep.deinit();
    for (installed) |item| {
        var is_foreign = false;
        for (foreign) |pkg| if (eql(pkg.name() orelse "", item.name)) {
            is_foreign = true;
            break;
        };
        var known_aur = false;
        if (aur_state) |value| for (value.aur.items) |pkg| {
            if (eql(pkg.name, item.name)) {
                known_aur = true;
                break;
            }
        };
        var preserve = is_foreign and alpm.prune.keep_unknown_foreign_packages and !known_aur and !local_index.contains(item.name);
        if (contains(alpm.ignore, item.name) or schema.containsPackage(aur, item.name) or contains(local, item.name)) preserve = true;
        for (repo) |target| if (eql(target.name, item.name)) {
            preserve = true;
            break;
        };
        for (held.items) |name| if (eql(name, item.name)) {
            preserve = true;
            break;
        };
        for (ignored.items) |name| if (eql(name, item.name)) {
            preserve = true;
            break;
        };
        if (eql(item.name, "shelly") or std.mem.startsWith(u8, item.name, "shelly-")) preserve = true;
        if (!allAlpm(invocation) and !preserve) {
            if (!is_foreign) {
                preserve = !selected(invocation, "repo");
            } else if (try local_pkgbuild.hasVerifiedReceipt(context, item.name)) {
                preserve = !selected(invocation, "pkgbuild");
            } else {
                // RPC publication does not prove how an installed foreign
                // package was acquired. Preserve ambiguous packages in a
                // partial reconciliation and protect their dependencies.
                preserve = true;
                plan.ambiguous_foreign_retained += 1;
            }
        }
        if (preserve) try keep.put(item.name, {});
    }
    try protectDependencies(&keep, installed, alpm.prune.keep_optional_dependencies);
    for (installed) |item| if (!keep.contains(item.name)) {
        try plan.remove.append(allocator, .{ .backend = .alpm, .name = try allocator.dupe(u8, item.name) });
    };
}

fn isForeign(foreign: []const pm.Manager.OwnedPackage, name: []const u8) bool {
    for (foreign) |pkg| if (eql(pkg.name() orelse "", name)) return true;
    return false;
}

fn protectDependencies(keep: *std.StringHashMap(void), installed: []const list.StandardItem, keep_optional: bool) !void {
    var changed = true;
    while (changed) {
        changed = false;
        for (installed) |item| {
            if (keep.contains(item.name)) continue;
            var needed = false;
            for (item.required_by) |dependent| if (keep.contains(dependent)) {
                needed = true;
                break;
            };
            if (keep_optional) for (item.optional_for) |dependent| if (keep.contains(dependent)) {
                needed = true;
                break;
            };
            if (needed) {
                try keep.put(item.name, {});
                changed = true;
            }
        }
    }
}

// The system installation is always a prune target. Named users only enter
// the reconciliation set through non-ignored declarations, never via NSS
// enumeration or an ignore alone.
fn flatpakTargets(a: std.mem.Allocator, config: schema.Flatpak, prune: bool) ![]const []const u8 {
    var targets: std.ArrayList([]const u8) = .empty;
    if (prune and config.prune) try targets.append(a, "system");
    for (config.sources) |group| {
        if (!contains(targets.items, group.users[0])) try targets.append(a, group.users[0]);
    }
    return targets.toOwnedSlice(a);
}

fn appimagePruneTargets(a: std.mem.Allocator, config: schema.AppImage, prune: bool) ![]const []const u8 {
    if (!prune or !config.prune) return &.{};
    var targets: std.ArrayList([]const u8) = .empty;
    try targets.append(a, "system");
    for (config.packages) |package| {
        if (!package.ignore and !contains(targets.items, package.users[0])) try targets.append(a, package.users[0]);
    }
    return targets.toOwnedSlice(a);
}

fn flatpakAvailable(context: *runtime.RuntimeContext) !bool {
    std.Io.Dir.cwd().access(context.io, "/usr/bin/flatpak", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn planFlatpak(context: *runtime.RuntimeContext, flatpak: schema.Flatpak, prune: bool, plan: *Plan) !void {
    const a = context.allocator;
    const targets = try flatpakTargets(a, flatpak, prune);
    defer a.free(targets);
    if (targets.len == 0) return;
    // Flatpak is optional on native-only systems. A requested installation
    // must still fail loudly if the utility is unavailable.
    if (!try flatpakAvailable(context)) {
        if (flatpak.sources.len != 0) return error.FlatpakUnavailable;
        return;
    }
    for (targets) |name| {
        const target = try Target.resolve(context, name);
        defer target.deinit(a);
        const state = try flatpakRefs(context, target);
        try planFlatpakState(a, flatpak, target.name, state, prune, plan);
    }
}

fn planFlatpakState(a: std.mem.Allocator, flatpak: schema.Flatpak, target: []const u8, state: []const FlatpakRef, prune: bool, plan: *Plan) !void {
    for (flatpak.sources) |group| {
        if (!eql(group.users[0], target)) continue;
        for (group.packages) |id| {
            var found = false;
            for (state) |item| {
                if (!eql(item.id, id)) continue;
                if (!eql(item.remote, group.remote)) return error.FlatpakOriginConflict;
                if (!flatpakPinMatches(group, item)) return error.FlatpakRefConflict;
                if (found) return error.AmbiguousFlatpakRef;
                found = true;
            }
            if (!found) {
                const pin = flatpakPin(group, id);
                const ref = if (pin.branch) |branch| try std.fmt.allocPrint(a, "{s}//{s}", .{ id, branch }) else id;
                try plan.install.append(a, .{ .backend = .flatpak, .name = id, .scope = target, .remote = group.remote, .ref = ref, .arch = pin.arch orelse "" });
            }
        }
    }
    if (!prune or !flatpak.prune) return;
    for (state) |item| {
        if (flatpakIgnored(flatpak, target, item) or flatpakDeclared(flatpak, target, item)) continue;
        try plan.remove.append(a, .{ .backend = .flatpak, .name = item.id, .scope = target, .remote = item.remote, .ref = try fullRef(a, item) });
    }
}

fn planAppImage(context: *runtime.RuntimeContext, appimage: schema.AppImage, prune: bool, plan: *Plan) !void {
    const a = context.allocator;
    for (appimage.packages) |package| {
        if (package.ignore) continue;
        const target = try Target.resolve(context, package.users[0]);
        defer target.deinit(a);
        const wanted = try images.path(context, target, package.name);
        const record = try images.receipt(context, target, package.name);
        const exists = try target.exists(context, wanted);
        if (record == null and (exists or try target.exists(context, try images.desktopPath(context, target, package.name)))) return error.UnmanagedAppImageFile;
        if (record) |value| try images.verifyReceipt(context, target, value);
        if (!exists or record == null or !eql(record.?.declaration, try images.signature(context, package))) {
            try plan.install.append(a, .{ .backend = .appimage, .name = package.name, .scope = target.name, .directory = try target.directory(a) });
        }
    }
    const targets = try appimagePruneTargets(a, appimage, prune);
    defer if (targets.len != 0) a.free(targets);
    for (targets) |name| {
        const target = try Target.resolve(context, name);
        defer target.deinit(a);
        var dir = std.Io.Dir.cwd().openDir(context.io, try images.receiptDirectory(context, target), .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(context.io);
        var entries = dir.iterate();
        while (try entries.next(context.io)) |entry| {
            if (entry.kind != .file or !schema.token(entry.name)) continue;
            if (!appimageDeclared(appimage, target.name, entry.name)) {
                if (try images.receipt(context, target, entry.name)) |record| {
                    try images.verifyReceipt(context, target, record);
                    try plan.remove.append(a, .{ .backend = .appimage, .name = try a.dupe(u8, entry.name), .scope = target.name, .directory = try target.directory(a) });
                }
            }
        }
    }
}

/// Keep backend order deterministic. A column is present when at least one
/// row has a value; the renderer treats absent fields as null.
fn groupReport(a: std.mem.Allocator, rows: anytype) !structured.Value {
    var groups: std.json.ObjectMap = .empty;
    for ([_]Backend{ .repo, .aur, .pkgbuild, .alpm, .flatpak, .appimage }) |backend| {
        var items = std.json.Array.init(a);
        const Row = @TypeOf(rows[0]);
        const names = @typeInfo(Row).@"struct".field_names;
        var present: [names.len]bool = undefined;
        @memset(&present, false);
        for (rows) |row| {
            if (row.backend != backend) continue;
            inline for (names, 0..) |name, i| {
                if (comptime !std.mem.eql(u8, name, "backend")) {
                    if (@field(row, name).len != 0) present[i] = true;
                }
            }
        }
        for (rows) |row| {
            if (row.backend != backend) continue;
            var fields: std.json.ObjectMap = .empty;
            inline for (names, 0..) |name, i| {
                if (comptime !std.mem.eql(u8, name, "backend")) {
                    const item = @field(row, name);
                    if (present[i]) try fields.put(a, name, if (item.len == 0) .null else .{ .string = item });
                }
            }
            try items.append(.{ .object = fields });
        }
        if (items.items.len != 0) try groups.put(a, @tagName(backend), .{ .array = items });
    }
    return .{ .object = groups };
}

fn showPlan(context: *runtime.RuntimeContext, plan: Plan, json: bool) !void {
    const a = context.allocator;
    try structured.write(context, .{
        .install = try groupReport(a, plan.install.items),
        .remove = try groupReport(a, plan.remove.items),
        .summary = .{
            .install = plan.install.items.len,
            .remove = plan.remove.items.len,
            .alpm_prune_deferred = plan.alpm_prune_deferred,
            .ambiguous_foreign_retained = plan.ambiguous_foreign_retained,
        },
    }, json);
    if (json) return;
    if (plan.alpm_prune_deferred) try context.stdout.writeAll("ALPM removals deferred until installed dependencies are known.\n");
    if (plan.ambiguous_foreign_retained != 0) try context.stdout.print("Retained {d} foreign packages with ambiguous source; select all ALPM sources to reconcile them.\n", .{plan.ambiguous_foreign_retained});
}

/// Use the same native CLI transactions as interactive commands. The
/// internal action/type operation IDs are stable for GUI/elevation clients.
fn invoke(context: *runtime.RuntimeContext, arguments: []const []const u8) !void {
    const legacy = try spec.Manifest.load(context.allocator);
    const parsed = try parser.parse(context.allocator, &legacy, arguments);
    if (parsed != .dispatch) return error.InvalidInternalOperation;
    if (try context.dispatch(&parsed.dispatch) != 0) return error.BackendOperationFailed;
}
fn installAll(context: *runtime.RuntimeContext, manifest: schema.Manifest, actions: []const Action, no_confirm: bool, no_check: bool, reviewed: bool, aur_url: ?[]const u8, overrides: []const []const u8, local_overrides: []const []const u8) !void {
    var repo: std.ArrayList([]const u8) = .empty;
    const a = context.allocator;
    var groups: std.ArrayList(AurGroup) = .empty;
    try repo.appendSlice(a, &.{ "install", "standard", "--upgrade", "--no-confirm" });
    for (actions) |action| switch (action.backend) {
        .repo => try repo.append(a, action.name),
        .aur => try addAurGroup(a, &groups, action.remote, false, action.name),
        else => {},
    };
    if (repo.items.len > 4) {
        // Preserve other declared pins in this same full native upgrade.
        if (manifest.alpm) |alpm| if (alpm.repo) |source| {
            for (source.packages) |package| {
                if (package.from == null) continue;
                const target = try schema.repoTarget(a, package);
                if (!contains(repo.items[4..], target)) try repo.append(a, target);
            }
        };
        try invoke(context, repo.items);
    }
    var local: std.ArrayList(local_pkgbuild.Recipe) = .empty;
    for (actions) |action| if (action.backend == .pkgbuild)
        try local.append(context.allocator, .{ .name = action.name, .path = action.recipe });
    try local_pkgbuild.installSelected(context, local.items, no_confirm, no_check, reviewed, aur_url, local_overrides);
    for (groups.items) |group| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "install", "aur", "--needed", "--no-confirm", "--aur-url", group.remote });
        if (no_check) try args.append(a, "--no-check");
        try args.appendSlice(a, overrides);
        try args.appendSlice(a, group.names.items);
        try invoke(context, args.items);
    }
    for (actions) |action| switch (action.backend) {
        .flatpak => {
            const target = try Target.resolve(context, action.scope);
            defer target.deinit(context.allocator);
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(a, &.{ "install", "--app", "--noninteractive", "--assumeyes" });
            if (action.arch.len != 0) try args.append(a, try std.fmt.allocPrint(a, "--arch={s}", .{action.arch}));
            try args.appendSlice(a, &.{ action.remote, if (action.ref.len != 0) action.ref else action.name });
            _ = try target.flatpak(context, args.items);
        },
        .appimage => {
            const target = try Target.resolve(context, action.scope);
            defer target.deinit(context.allocator);
            for (manifest.appimage.?.packages) |package| {
                if (package.ignore or !eql(package.name, action.name) or !eql(package.users[0], action.scope)) continue;
                try images.install(context, target, package, null);
                break;
            } else return error.MissingAppImageDeclaration;
        },
        else => {},
    };
}

fn removeAll(context: *runtime.RuntimeContext, actions: []const Action) !void {
    var alpm: std.ArrayList([]const u8) = .empty;
    try alpm.appendSlice(context.allocator, &.{ "remove", "standard", "--no-cascade", "--no-confirm" });
    for (actions) |action| if (action.backend == .alpm) try alpm.append(context.allocator, action.name);
    if (alpm.items.len > 4) {
        var local = pm.LocalManager.init(context.allocator, context.io, .{});
        defer local.deinit();
        const binaries = try local.getInstalledBinaryPackages();
        defer pm.local.Package.deinitSlice(context.allocator, binaries);
        for (binaries) |binary| {
            if (contains(alpm.items[4..], binary.name)) return error.LocalBinaryNameConflict;
        }
    }
    // Flatpak may itself be an undeclared ALPM package. Remove its applications
    // before native pruning can remove the utility needed for this operation.
    for (actions) |action| switch (action.backend) {
        .flatpak => {
            const target = try Target.resolve(context, action.scope);
            defer target.deinit(context.allocator);
            const state = try flatpakRefs(context, target);
            for (state) |item| {
                if (eql(item.remote, action.remote) and eql(try fullRef(context.allocator, item), action.ref)) break;
            } else return error.FlatpakRemovalTargetChanged;
            _ = try target.flatpak(context, &.{ "uninstall", "--noninteractive", "--assumeyes", action.ref });
        },
        .appimage => {
            const target = try Target.resolve(context, action.scope);
            defer target.deinit(context.allocator);
            try images.remove(context, target, action.name);
        },
        else => {},
    };
    if (alpm.items.len > 4) try invoke(context, alpm.items);
}

fn writeString(writer: *std.Io.Writer, value: []const u8) !void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.write(value);
}
fn writeNativeEntry(writer: *std.Io.Writer, source: []const u8, name: []const u8, ignore: bool) !void {
    try writer.writeAll("   { from = ");
    try writeString(writer, source);
    try writer.writeAll(", name = ");
    try writeString(writer, name);
    if (ignore) try writer.writeAll(", ignore = true");
    try writer.writeAll(" },\n");
}

fn writeFlatpakEntry(writer: *std.Io.Writer, user: []const u8, ref: FlatpakRef) !void {
    try writer.writeAll("   { from = \"flatpak\", id = ");
    try writeString(writer, ref.id);
    try writer.writeAll(", remote = ");
    try writeString(writer, ref.remote);
    try writer.writeAll(", arch = ");
    try writeString(writer, ref.arch);
    try writer.writeAll(", branch = ");
    try writeString(writer, ref.branch);
    try writer.writeAll(", users = [");
    try writeString(writer, user);
    try writer.writeAll("] },\n");
}

fn writeExportSettings(writer: *std.Io.Writer) !void {
    // An observed inventory is not yet a complete declaration of intent.
    try writer.writeAll("[alpm.prune]\nenabled = false\n");
    try writer.writeAll("\n[flatpak]\nprune = false\n\n[appimage]\nprune = false\n");
    try writer.writeAll("\n[pkgs]\nlist = [\n");
}

fn exportState(context: *runtime.RuntimeContext, writer: *std.Io.Writer) !void {
    const allocator = context.allocator;
    var native = try list.runReal(context, .standard, .{ .show_hidden = true });
    defer native.deinit(allocator);
    const manager = try pm.Manager.init(allocator, context.environ, .{ .config_path = context.config_path, .use_root = false });
    defer manager.deinit();
    const foreign = try manager.get_foreign_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(allocator, foreign);
    var aur = try list.runReal(context, .aur, .{ .show_hidden = true });
    defer aur.deinit(allocator);
    const flatpak_available = try flatpakAvailable(context);
    try writeExportSettings(writer);
    for (foreign) |item| {
        const name = item.name() orelse continue;
        var known = false;
        for (aur.aur.items) |pkg| if (eql(pkg.name, name)) {
            known = true;
            break;
        };
        if (!known and item.install_reason() == .Explicit) {
            try writeNativeEntry(writer, "alpm", name, true);
        }
    }
    for (native.standard.items) |item| {
        if (!eql(item.install_reason, "Explicit") or isForeign(foreign, item.name)) continue;
        try writeNativeEntry(writer, "repo", item.name, false);
    }
    for (aur.aur.items) |item| if (item.explicit) {
        try writeNativeEntry(writer, "aur", item.name, false);
    };
    // Export only the system installation and the explicitly identifiable
    // calling account. Never interpret root's home as a user installation.
    if (flatpak_available) {
        const account = try pm.user_account.caller(allocator, context.environ);
        defer account.deinit(allocator);
        const targets: []const []const u8 = if (account.uid == 0) &.{"system"} else &.{ "system", account.username };
        for (targets) |name| {
            const target = try Target.resolve(context, name);
            defer target.deinit(allocator);
            const state = try flatpakRefs(context, target);
            for (state, 0..) |item, index| {
                // One application ID per target is the current reconciliation
                // boundary. Do not silently drop alternate installed refs.
                for (state[0..index]) |previous| if (eql(previous.id, item.id)) return error.AmbiguousFlatpakRef;
                try writeFlatpakEntry(writer, name, item);
            }
        }
    }
    try writer.writeAll("]\n");
    // Existing unmanaged AppImages are not exported as declarative sources:
    // their installed binary is not a reproducible release source.
}

test "dependency protection follows transitive and optional reverse links" {
    var keep = std.StringHashMap(void).init(std.testing.allocator);
    defer keep.deinit();
    try keep.put("desktop", {});
    const installed = [_]list.StandardItem{
        .{ .name = "desktop" },
        .{ .name = "library", .required_by = &.{"desktop"} },
        .{ .name = "helper", .optional_for = &.{"library"} },
        .{ .name = "orphan" },
    };
    try protectDependencies(&keep, &installed, false);
    try std.testing.expect(keep.contains("library") and !keep.contains("helper") and !keep.contains("orphan"));
    try protectDependencies(&keep, &installed, true);
    try std.testing.expect(keep.contains("library") and keep.contains("helper") and !keep.contains("orphan"));
}

test "declarative report groups share a schema without irrelevant columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = [_]UpdateRow{
        .{ .backend = .aur, .name = "one", .new_version = "2" },
        .{ .backend = .repo, .name = "two", .new_version = "3" },
        .{ .backend = .aur, .name = "three" },
    };
    const result = try groupReport(arena.allocator(), rows[0..]);
    try std.testing.expectEqualStrings("repo", result.object.keys()[0]);
    const aur = result.object.get("aur").?.array.items;
    try std.testing.expectEqualStrings("2", aur[0].object.get("new_version").?.string);
    try std.testing.expect(aur[1].object.get("new_version").? == .null);
    try std.testing.expect(aur[0].object.get("recipe") == null);
}

test "declarative plans group actions and preserve typed summaries" {
    var tc: @import("test_support.zig").TestContext = .{};
    tc.init();
    defer tc.deinit();
    const a = tc.arena.allocator();
    var plan: Plan = .{};
    try plan.install.append(a, .{ .backend = .repo, .name = "demo" });
    try plan.remove.append(a, .{ .backend = .aur, .name = "obsolete" });
    try showPlan(&tc.context, plan, false);
    const rendered = tc.stdout.writer.buffered();
    for ([_][]const u8{ "name", "scope", "repo", "aur", "install", "remove", "summary", "alpm_prune_deferred" }) |value| {
        try std.testing.expect(std.mem.indexOf(u8, rendered, value) != null);
    }
    tc.stdout.clearRetainingCapacity();
    try showPlan(&tc.context, plan, true);
    const parsed = try std.json.parseFromSlice(structured.Value, a, tc.stdout.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("demo", parsed.value.object.get("install").?.object.get("repo").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("summary").?.object.get("remove").?.integer);
    try std.testing.expect(!parsed.value.object.get("summary").?.object.get("alpm_prune_deferred").?.bool);
}

test "declarative Flatpak updates require the declared scope, origin and ref pins" {
    const config: schema.Flatpak = .{ .sources = &.{
        .{ .users = &.{"bluewy"}, .remote = "flathub", .packages = &.{"org.example.App"}, .pins = &.{.{ .id = "org.example.App", .arch = "x86_64", .branch = "stable" }} },
    } };
    var ref: FlatpakRef = .{ .id = "org.example.App", .remote = "flathub", .arch = "x86_64", .branch = "stable", .commit = "" };
    try std.testing.expect(flatpakDeclared(config, "bluewy", ref));
    try std.testing.expect(!flatpakDeclared(config, "system", ref));
    ref.remote = "other";
    try std.testing.expect(!flatpakDeclared(config, "bluewy", ref));
    ref.remote = "flathub";
    ref.branch = "beta";
    try std.testing.expect(!flatpakDeclared(config, "bluewy", ref));
    ref.branch = "stable";
    ref.arch = "aarch64";
    try std.testing.expect(!flatpakDeclared(config, "bluewy", ref));
}

test "ignored application identities protect only their declared targets" {
    const config: schema.Flatpak = .{ .ignores = &.{
        .{ .id = "org.example.App", .users = &.{"bluewy"} },
        .{ .id = "org.example.Other", .users = &.{"system"}, .remote = "flathub", .branch = "stable" },
    } };
    var ref: FlatpakRef = .{ .id = "org.example.App", .remote = "flathub", .arch = "x86_64", .branch = "stable", .commit = "" };
    try std.testing.expect(flatpakIgnored(config, "bluewy", ref));
    try std.testing.expect(!flatpakIgnored(config, "system", ref));
    try std.testing.expect(!flatpakDeclared(config, "bluewy", ref));
    ref.id = "org.example.Other";
    try std.testing.expect(flatpakIgnored(config, "system", ref));
    ref.branch = "beta";
    try std.testing.expect(!flatpakIgnored(config, "system", ref));
    const appimage: schema.AppImage = .{ .packages = &.{.{ .name = "manual", .users = &.{"bluewy"}, .ignore = true }} };
    try std.testing.expect(appimageDeclared(appimage, "bluewy", "manual"));
    try std.testing.expect(!appimageDeclared(appimage, "system", "manual"));
}

test "application pruning always includes system but not undeclared or ignore-only users" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try schema.parse(a,
        \\[pkgs]
        \\list=[
        \\  {from="flatpak",id="org.example.App",users=["bluewy"],ignore=true},
        \\  {from="flatpak",id="org.example.Managed",users=["jason"]},
        \\  {from="flatpak",id="org.example.Other",users=["jason"],remote="other"},
        \\  {from="appimage",name="demo",users=["bluewy"],ignore=true},
        \\  {from="appimage",name="managed",users=["jason"],url="https://example.org/demo"},
        \\]
    );
    defer parsed.deinit();
    const flatpak = parsed.value.flatpak.?;
    const appimage = parsed.value.appimage.?;
    const flatpak_targets = try flatpakTargets(a, flatpak, true);
    const image_targets = try appimagePruneTargets(a, appimage, true);
    for ([_][]const []const u8{ flatpak_targets, image_targets }) |targets| {
        try std.testing.expectEqual(@as(usize, 2), targets.len);
        try std.testing.expect(contains(targets, "system"));
        try std.testing.expect(contains(targets, "jason"));
        try std.testing.expect(!contains(targets, "bluewy"));
    }
    const without_prune = try flatpakTargets(a, flatpak, false);
    try std.testing.expectEqual(@as(usize, 1), without_prune.len);
    try std.testing.expectEqualStrings("jason", without_prune[0]);
    try std.testing.expectEqual(@as(usize, 0), (try appimagePruneTargets(a, appimage, false)).len);
    const empty_flatpak = try flatpakTargets(a, .{}, true);
    const empty_appimage = try appimagePruneTargets(a, .{}, true);
    try std.testing.expectEqualStrings("system", empty_flatpak[0]);
    try std.testing.expectEqualStrings("system", empty_appimage[0]);
    try std.testing.expectEqual(@as(usize, 1), empty_flatpak.len);
    try std.testing.expectEqual(@as(usize, 1), empty_appimage.len);
    try std.testing.expectEqual(@as(usize, 0), (try flatpakTargets(a, .{ .prune = false }, true)).len);
    try std.testing.expectEqual(@as(usize, 0), (try appimagePruneTargets(a, .{ .prune = false }, true)).len);
}

test "empty Flatpak state plans removals across remotes without touching ignores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = [_]FlatpakRef{
        .{ .id = "org.example.App", .remote = "flathub", .arch = "x86_64", .branch = "stable", .commit = "" },
        .{ .id = "org.example.Other", .remote = "other", .arch = "x86_64", .branch = "beta", .commit = "" },
    };
    var plan: Plan = .{};
    try planFlatpakState(a, .{}, "system", &state, true, &plan);
    try std.testing.expectEqual(@as(usize, 0), plan.install.items.len);
    try std.testing.expectEqual(@as(usize, 2), plan.remove.items.len);
    try std.testing.expectEqualStrings("other", plan.remove.items[1].remote);
    try std.testing.expectEqualStrings("app/org.example.Other/x86_64/beta", plan.remove.items[1].ref);
    try std.testing.expectEqualStrings("system", plan.remove.items[1].scope);

    const ignored: schema.Flatpak = .{ .ignores = &.{.{ .id = "org.example.App" }} };
    plan = .{};
    try planFlatpakState(a, ignored, "system", &state, true, &plan);
    try std.testing.expectEqual(@as(usize, 1), plan.remove.items.len);
    try std.testing.expectEqualStrings("org.example.Other", plan.remove.items[0].name);

    plan = .{};
    try planFlatpakState(a, .{ .prune = false }, "system", &state, true, &plan);
    try planFlatpakState(a, .{}, "system", &state, false, &plan);
    try std.testing.expectEqual(@as(usize, 0), plan.remove.items.len);
}

test "Flatpak reconciliation keeps declarations across all remotes in a scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: schema.Flatpak = .{ .sources = &.{
        .{ .remote = "flathub", .packages = &.{"org.example.App"} },
        .{ .remote = "other", .packages = &.{"org.example.Other"} },
    } };
    const state = [_]FlatpakRef{
        .{ .id = "org.example.App", .remote = "flathub", .arch = "x86_64", .branch = "stable", .commit = "" },
        .{ .id = "org.example.Other", .remote = "other", .arch = "x86_64", .branch = "stable", .commit = "" },
        .{ .id = "org.example.Obsolete", .remote = "third", .arch = "x86_64", .branch = "stable", .commit = "" },
    };
    var plan: Plan = .{};
    try planFlatpakState(a, config, "system", &state, true, &plan);
    try std.testing.expectEqual(@as(usize, 0), plan.install.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.remove.items.len);
    try std.testing.expectEqualStrings("org.example.Obsolete", plan.remove.items[0].name);
}

test "scoped flatpak ref rows retain full origin and exact branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const refs = try parseFlatpakRefs(a, "org.example.App\tflathub\tx86_64\tstable\n", .installed);
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqualStrings("app/org.example.App/x86_64/stable", try fullRef(a, refs[0]));
    try std.testing.expectEqualStrings("flathub", refs[0].remote);
    try std.testing.expectEqualStrings("", refs[0].commit);

    const commit = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const remote = try parseFlatpakRefs(a, "org.example.App\tflathub\tx86_64\tstable\t" ++ commit ++ "\n", .remote);
    try std.testing.expectEqualStrings(commit, remote[0].commit);
    try std.testing.expectEqualStrings(commit, try checkedFlatpakCommit(commit[0..12], commit ++ "\n"));
    try std.testing.expectError(error.InvalidFlatpakCommit, checkedFlatpakCommit("aaaaaaaaaaaa", commit));
    try std.testing.expectError(error.InvalidFlatpakCommit, checkedFlatpakCommit(commit[0..12], "0123456789ab"));
    try std.testing.expectError(error.InvalidFlatpakOutput, parseFlatpakRefs(a, "org.example.App\tflathub\tx86_64\tstable\n", .remote));
    try std.testing.expectError(error.InvalidFlatpakOutput, parseFlatpakRefs(a, "org.example.App\tflathub\tx86_64\tstable\t" ++ commit ++ "\n", .installed));
    try std.testing.expectEqual(@as(usize, 0), (try parseFlatpakRefs(a, "", .installed)).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseFlatpakRefs(a, "", .remote)).len);
}

test "canonical manifest export entries round trip through validation" {
    const a = std.testing.allocator;
    var buffer = std.Io.Writer.Allocating.init(a);
    defer buffer.deinit();
    try writeExportSettings(&buffer.writer);
    try writeNativeEntry(&buffer.writer, "repo", "linux", false);
    try writeNativeEntry(&buffer.writer, "aur", "demo-git", false);
    try writeNativeEntry(&buffer.writer, "alpm", "manual", true);
    try writeFlatpakEntry(&buffer.writer, "bluewy", .{ .id = "org.example.App", .remote = "flathub", .arch = "x86_64", .branch = "stable", .commit = "" });
    try buffer.writer.writeAll("]\n");
    const parsed = try schema.parse(a, buffer.writer.buffered());
    defer parsed.deinit();
    try std.testing.expect(contains(parsed.value.alpm.?.ignore, "manual"));
    try std.testing.expectEqualStrings("linux", parsed.value.alpm.?.repo.?.packages[0].name);
    try std.testing.expectEqualStrings("bluewy", parsed.value.flatpak.?.sources[0].users[0]);
    try std.testing.expectEqualStrings("stable", parsed.value.flatpak.?.sources[0].pins[0].branch.?);
    try std.testing.expect(!parsed.value.alpm.?.prune.enabled);
    try std.testing.expect(!parsed.value.flatpak.?.prune);
    try std.testing.expect(!parsed.value.appimage.?.prune);
}

test "ignored packages reject explicit declarative force requests before backend access" {
    var tc: @import("test_support.zig").TestContext = .{};
    tc.init();
    defer tc.deinit();
    const a = tc.arena.allocator();
    const manifest = try schema.parse(a, "[pkgs]\nlist=[{from='alpm',name='manual',ignore=true},{from='flatpak',id='org.example.App',ignore=true},{from='appimage',name='image',ignore=true}]");
    defer manifest.deinit();
    const legacy = try spec.Manifest.load(a);
    const public = try @import("../cli/source_first.zig").load(a, &legacy);
    const parsed = try parser.parse(a, &public, &.{ "dec", "update", "run" });
    try std.testing.expect(parsed == .dispatch);
    for ([_]force.Request{
        .{ .kind = .rebuild, .name = "manual" },
        .{ .kind = .reinstall, .name = "org.example.App" },
        .{ .kind = .reinstall, .name = "image" },
    }) |request| {
        try std.testing.expectError(error.InvalidForceTarget, validateForceRequests(&tc.context, &parsed.dispatch, manifest.value, &.{request}));
    }
    try std.testing.expect(std.mem.indexOf(u8, tc.stderr.written(), "protected by manifest ignore") != null);
}

test "AppImage declaration signature remains compatible with existing receipts" {
    var tc: @import("test_support.zig").TestContext = .{};
    tc.init();
    defer tc.deinit();
    const package: schema.AppImagePackage = .{ .name = "demo", .url = "https://example.org/demo" };
    const old = "{\"name\":\"demo\",\"users\":[\"system\"],\"source\":null,\"url\":\"https://example.org/demo\",\"github\":null,\"asset\":null,\"sha256\":null}";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(old, &digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), try images.signature(&tc.context, package));
    var ignored = package;
    ignored.ignore = true;
    try std.testing.expectEqualStrings(try images.signature(&tc.context, package), try images.signature(&tc.context, ignored));
}
