const std = @import("std");
const pm = @import("PackageManager");
const schema = @import("system_manifest.zig");
const parser = @import("../cli/parser.zig");
const spec = @import("../cli/spec.zig");
const runtime = @import("../runtime/context.zig");
const list = @import("list.zig");
const list_updates = @import("list_updates.zig");
const xdg = @import("../runtime/xdg.zig");
const local_pkgbuild = @import("local_pkgbuild.zig");
const elevation = @import("../runtime/elevation.zig");

const eql = schema.eql;
const contains = schema.contains;
const Backend = enum { repo, aur, pkgbuild, alpm, flatpak, appimage };
const Action = struct {
    backend: Backend,
    name: []const u8,
    scope: []const u8 = "",
    remote: []const u8 = "",
    directory: []const u8 = "",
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

fn execute(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !u8 {
    const command = invocation.command.path["shelly dec ".len..];
    if (eql(command, "rebuild") or eql(command, "update run")) _ = try local_pkgbuild.localBuildOverrides(context, invocation);
    const path = option(invocation, "--manifest") orelse schema.default_path;
    if (eql(command, "config path")) {
        try context.stdout.print("{s}\n", .{path});
        return 0;
    }
    if (eql(command, "export") or eql(command, "config init")) {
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
            if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(context.io, parent);
            var file = try std.Io.Dir.cwd().createFile(context.io, path, .{ .exclusive = true });
            defer file.close(context.io);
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
        try context.stdout.print("Valid manifest: {s}\n", .{path});
        return 0;
    }
    // Never implicitly manage root's home, even when invoked through sudo.
    // Individual native ALPM operations elevate only when needed.
    if (elevation.isRoot() and ((parsed.value.flatpak != null and selected(invocation, "flatpak")) or (parsed.value.appimage != null and selected(invocation, "appimage")))) return error.RunSystemManagementAsRegularUser;
    try @import("../config/native_backend.zig").apply(context);
    if (option(invocation, "--backends") != null) {
        if ((anyAlpm(invocation) and parsed.value.alpm == null) or
            (selected(invocation, "flatpak") and parsed.value.flatpak == null) or
            (selected(invocation, "appimage") and parsed.value.appimage == null)) return error.UnmanagedBackend;
    }
    var local_index = local_pkgbuild.Index.init(context.allocator);
    defer local_index.deinit();
    if (selected(invocation, "pkgbuild") and parsed.value.alpm != null and parsed.value.pkgbuild.paths.len != 0) {
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(context.io, path, context.allocator);
        local_index = try local_pkgbuild.discover(context, parsed.value.pkgbuild.paths, std.fs.path.dirname(absolute).?);
    }
    if (eql(command, "update list") or eql(command, "update run")) {
        return executeUpdates(context, invocation, parsed.value, &local_index, eql(command, "update run"));
    }
    const plan = try makePlan(context, invocation, parsed.value, &local_index);
    try showPlan(context, plan, invocation.globals.json);
    if (!eql(command, "rebuild") or enabled(invocation, "--dry-run")) return 0;
    if (plan.install.items.len + plan.remove.items.len == 0) return 0;
    if (!invocation.globals.no_confirm and !try confirm(context, "Apply installations and recheck pruning?")) return 0;
    // Install repository targets together with a full supported system upgrade,
    // before AUR builds, not a partial upgrade.
    try installAll(context, parsed.value, plan.install.items, invocation.globals.no_confirm, enabled(invocation, "--no-check"), enabled(invocation, "--reviewed"), @import("../config/aur_url.zig").overrideValue(invocation), try local_pkgbuild.buildOverrides(context, invocation), try local_pkgbuild.localBuildOverrides(context, invocation));
    const fresh = try makePlan(context, invocation, parsed.value, &local_index);
    if (fresh.install.items.len != 0) return error.InstallationIncomplete;
    if (fresh.remove.items.len == 0) return 0;
    try showPlan(context, fresh, invocation.globals.json);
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
    scope: []const u8 = "",
    remote: []const u8 = "",
    recipe: []const u8 = "",
};

fn flatpakDeclared(config: schema.Flatpak, id: []const u8, install_level: i32, remote: []const u8) bool {
    for (config.sources) |group| {
        if ((if (eql(group.scope, "system")) @as(i32, 0) else @as(i32, 1)) == install_level and
            eql(group.remote, remote) and contains(group.packages, id)) return true;
    }
    return false;
}

fn executeUpdates(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, manifest: schema.Manifest, local_index: *const local_pkgbuild.Index, run: bool) !u8 {
    // All previews run in the user's process, and the individual native
    // transactions obtain privileges as needed. Never load a root home.
    if (elevation.isRoot()) return error.RunSystemManagementAsRegularUser;
    const a = context.allocator;
    const check = list_updates.CheckOptions{
        .no_devel = enabled(invocation, "--no-devel"),
        .aur_url = @import("../config/aur_url.zig").overrideValue(invocation),
    };
    const rebuild_untracked = enabled(invocation, "--rebuild-untracked");
    var rows: std.ArrayList(UpdateRow) = .empty;
    var native: ?list_updates.Result = null;
    defer if (native) |*result| result.deinit(a);
    var aur: ?list_updates.Result = null;
    defer if (aur) |*result| result.deinit(a);
    var flatpak: ?list_updates.Result = null;
    defer if (flatpak) |*result| result.deinit(a);
    var installed_flatpak: ?list.Result = null;
    defer if (installed_flatpak) |*result| result.deinit(a);
    var installed_images: ?list.Result = null;
    defer if (installed_images) |*result| result.deinit(a);
    var local_rows: []const local_pkgbuild.UpdateRow = &.{};
    var aur_targets: std.ArrayList([]const u8) = .empty;
    var flatpak_targets: std.ArrayList(list_updates.FlatpakUpdate) = .empty;
    var image_targets: std.ArrayList(pm.appimage.AppImageUpdate) = .empty;
    defer {
        for (image_targets.items) |update| update.deinit(a);
        image_targets.deinit(a);
    }
    var image_directory: []const u8 = "";
    var image_db: []const u8 = "";
    var repo_updates: usize = 0;

    if (anyAlpm(invocation)) if (manifest.alpm) |alpm| {
        const declared_local = if (alpm.pkgbuild) |source| source.packages else &.{};
        if (selected(invocation, "pkgbuild")) local_rows = try local_pkgbuild.collectUpdates(context, local_index, declared_local, check.no_devel);
        for (local_rows) |row| try rows.append(a, .{
            .backend = .pkgbuild,
            .name = row.name,
            .state = @tagName(row.state),
            .recipe = row.path,
        });
        // ALPM requires a full synchronized system upgrade. Include all
        // repository updates, even implicit dependencies or undeclared
        // installed repository packages; never do a partial upgrade.
        if (selected(invocation, "repo")) {
            native = try list_updates.collectUpdates(context, .standard, check);
            repo_updates = native.?.standard.items.len;
            for (native.?.standard.items) |update| try rows.append(a, .{
                .backend = .repo,
                .name = update.name,
                .current_version = update.current_version,
                .new_version = update.new_version,
            });
        }
        const declared_aur = if (alpm.aur) |source| source.packages else &.{};
        if (selected(invocation, "aur") and declared_aur.len != 0) {
            aur = try list_updates.collectUpdates(context, .aur, check);
            for (aur.?.aur.items) |update| {
                if (!contains(declared_aur, update.name)) continue;
                try aur_targets.append(a, update.name);
                try rows.append(a, .{ .backend = .aur, .name = update.name, .current_version = update.version, .new_version = update.new_version, .remote = update.aur_base });
            }
        }
    };

    if (selected(invocation, "flatpak")) if (manifest.flatpak) |config| {
        if (config.sources.len != 0) {
            installed_flatpak = try list.runReal(context, .flatpak, .{});
            flatpak = try list_updates.collectUpdates(context, .flatpak, check);
            for (flatpak.?.flatpak.items) |update| {
                if (update.kind != 0 or !flatpakDeclared(config, update.id, update.install_level, update.remote)) continue;
                // The scoped native update operation resolves by ID.
                // Refuse ambiguous branches instead of updating the wrong ref.
                var matches: usize = 0;
                for (installed_flatpak.?.flatpak.items) |item| {
                    if (item.install_level == update.install_level and eql(item.id, update.id)) matches += 1;
                }
                if (matches != 1) return error.AmbiguousFlatpakUpdate;
                if (update.eol_rebase.len != 0) {
                    // A rebase changes the declared ID. Require an explicit
                    // manifest change rather than silently changing identity.
                    try rows.append(a, .{ .backend = .flatpak, .name = update.id, .scope = if (update.install_level == 0) "system" else "user", .remote = update.remote, .state = "rebase_requires_manifest_change" });
                    continue;
                }
                try flatpak_targets.append(a, update);
                try rows.append(a, .{ .backend = .flatpak, .name = update.id, .scope = if (update.install_level == 0) "system" else "user", .remote = update.remote, .current_version = update.version, .new_version = update.new_version });
            }
        }
    };

    if (selected(invocation, "appimage")) if (manifest.appimage) |config| {
        if (config.packages.len != 0) {
            image_directory = try expandPath(context, config.directory);
            image_db = try std.fs.path.join(a, &.{ try xdg.configHome(context), "shelly", "appimage-metadata-v2.db" });
            installed_images = try list.runReal(context, .appimage, .{});
            var updater = pm.appimage.UpdateManager{ .allocator = a, .io = context.io, .environ = context.environ, .install_directory = image_directory, .local_db_path = image_db };
            defer updater.deinit();
            for (config.packages) |package| {
                const expected = try appPath(context, image_directory, package.name);
                var installed: ?list.AppImageItem = null;
                for (installed_images.?.appimage.items) |item| {
                    if (!std.ascii.eqlIgnoreCase(item.name, package.name)) continue;
                    if (installed != null or !eql(item.name, package.name) or !eql(item.path orelse "", expected)) return error.AppImagePathConflict;
                    installed = item;
                }
                const item = installed orelse continue;
                // A fixed hash is an explicit content pin. Local source files
                // have no release protocol; keep both under manifest control.
                if (package.sha256 != null or package.source != null) {
                    try rows.append(a, .{ .backend = .appimage, .name = package.name, .state = "pinned_or_local_source", .current_version = item.version });
                    continue;
                }
                const candidate = if (package.github) |github| blk: {
                    const slash = std.mem.indexOfScalar(u8, github, '/').?;
                    break :blk try updater.check_github_update_pattern(github[0..slash], github[slash + 1 ..], package.name, item.version, false, package.asset);
                } else if (package.url) |url|
                    try updater.check_static_url_update(url, package.name, item.version)
                else
                    null;
                const update = candidate orelse {
                    try rows.append(a, .{ .backend = .appimage, .name = package.name, .state = "unknown", .current_version = item.version });
                    continue;
                };
                if (update.version.len == 0) {
                    update.deinit(a);
                    try rows.append(a, .{ .backend = .appimage, .name = package.name, .state = "unknown", .current_version = item.version });
                    continue;
                }
                if (!update.is_update_available) {
                    update.deinit(a);
                    continue;
                }
                if (!std.mem.startsWith(u8, update.download_url, "https://")) {
                    update.deinit(a);
                    return error.InvalidAppImageUrl;
                }
                image_targets.append(a, update) catch |err| {
                    update.deinit(a);
                    return err;
                };
                try rows.append(a, .{ .backend = .appimage, .name = package.name, .current_version = item.version, .new_version = update.version });
            }
        }
    };

    const local_updates = local_pkgbuild.hasUpdates(local_rows, rebuild_untracked);
    const has_updates = repo_updates != 0 or aur_targets.items.len != 0 or local_updates or flatpak_targets.items.len != 0 or image_targets.items.len != 0;
    if (invocation.globals.json) {
        try context.stdout.print("{s}\n", .{try std.json.Stringify.valueAlloc(a, .{ .updates = rows.items, .full_alpm_upgrade = native != null, .has_updates = has_updates }, .{})});
    } else {
        if (native != null) try context.stdout.writeAll("ALPM repository updates are a full system upgrade (no partial upgrades).\n");
        for (rows.items) |row| {
            try context.stdout.print("{s}: {s}  {s}", .{ @tagName(row.backend), row.name, row.state });
            if (row.current_version.len != 0 or row.new_version.len != 0) try context.stdout.print("  {s} -> {s}", .{ row.current_version, row.new_version });
            if (row.scope.len != 0) try context.stdout.print("  {s}/{s}", .{ row.scope, row.remote }) else if (row.remote.len != 0) try context.stdout.print("  ({s})", .{row.remote});
            if (row.recipe.len != 0) try context.stdout.print("  ({s})", .{row.recipe});
            try context.stdout.writeByte('\n');
        }
        if (rebuild_untracked) try context.stdout.writeAll("Untracked local recipes will be rebuilt to establish their baseline.\n");
        if (!has_updates) try context.stdout.writeAll("No selected updates to apply.\n");
    }
    if (!run or !has_updates) return 0;
    if (!invocation.globals.no_confirm and !try confirm(context, "Apply these updates?")) return 0;

    // Upgrade the native system before compiling local/AUR packages.
    if (native != null and (repo_updates != 0 or local_updates or aur_targets.items.len != 0))
        try invoke(context, &.{ "upgrade", "standard", "--no-confirm" });
    try local_pkgbuild.applyUpdates(context, local_rows, rebuild_untracked, invocation.globals.no_confirm, enabled(invocation, "--no-check"), enabled(invocation, "--reviewed"), check.aur_url, try local_pkgbuild.localBuildOverrides(context, invocation));
    if (aur_targets.items.len != 0) {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "update", "aur" });
        if (invocation.globals.no_confirm) try args.append(a, "--no-confirm");
        if (enabled(invocation, "--no-check")) try args.append(a, "--no-check");
        try args.appendSlice(a, try local_pkgbuild.buildOverrides(context, invocation));
        if (check.aur_url) |url| try args.appendSlice(a, &.{ "--aur-url", url });
        try args.appendSlice(a, aur_targets.items);
        try invoke(context, args.items);
    }
    if (flatpak_targets.items.len != 0) {
        var manager = pm.FlatpakManager{ .allocator = a, .io = context.io };
        defer manager.deinit();
        // Confirm the current installed ref still matches the planned
        // origin/scope after the other package transactions.
        var installed_now = try list.runReal(context, .flatpak, .{});
        defer installed_now.deinit(a);
        for (flatpak_targets.items) |target| {
            var matches: usize = 0;
            var exact = false;
            for (installed_now.flatpak.items) |item| {
                if (item.install_level != target.install_level or !eql(item.id, target.id)) continue;
                matches += 1;
                if (item.kind == 0 and eql(item.remote, target.remote) and eql(item.arch, target.arch) and eql(item.branch, target.branch)) exact = true;
            }
            if (matches != 1 or !exact) return error.FlatpakUpdateTargetChanged;
            const scope: pm.flatpak.Scope = if (target.install_level == 0) .system else .user;
            if (!try manager.update_flatpak(target.id, scope, if (target.latest_commit.len != 0) target.latest_commit else null))
                return error.FlatpakUpdateFailed;
        }
    }
    if (image_targets.items.len != 0) {
        var updater = pm.appimage.UpdateManager{ .allocator = a, .io = context.io, .environ = context.environ, .install_directory = image_directory, .local_db_path = image_db };
        defer updater.deinit();
        for (image_targets.items) |*target| {
            updater.expected_install_path = try appPath(context, image_directory, target.name);
            if (!try updater.update(target)) return error.AppImageUpdateFailed;
        }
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
            if (!eql(item.name, schema.packageName(target)) or isForeign(foreign, item.name)) continue;
            if (std.mem.indexOfScalar(u8, target, '/')) |slash| {
                if (!eql(item.installed_from orelse item.repository, target[0..slash])) continue;
            }
            found = true;
        }
        if (!found) try plan.install.append(allocator, .{ .backend = .repo, .name = target });
    }
    for (if (selected(invocation, "aur")) aur else &.{}) |target| {
        var found = false;
        for (installed) |item| if (eql(item.name, target)) {
            if (!isForeign(foreign, item.name)) return error.AurSourceConflict;
            found = true;
            break;
        };
        if (!found) try plan.install.append(allocator, .{ .backend = .aur, .name = target });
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
    var aur_state: ?list.Result = if (alpm.prune.keep_unknown_foreign_packages) try list.runReal(context, .aur, .{ .show_hidden = true, .aur_url = @import("../config/aur_url.zig").overrideValue(invocation) }) else null;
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
        if (contains(alpm.ignore, item.name) or contains(aur, item.name) or contains(local, item.name)) preserve = true;
        for (repo) |target| if (eql(schema.packageName(target), item.name)) {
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

fn planFlatpak(context: *runtime.RuntimeContext, flatpak: schema.Flatpak, prune: bool, plan: *Plan) !void {
    const allocator = context.allocator;
    var state = try list.runReal(context, .flatpak, .{});
    defer state.deinit(allocator);
    for (flatpak.sources) |group| {
        const scope: i32 = if (eql(group.scope, "system")) 0 else 1;
        for (group.packages) |id| {
            var found = false;
            for (state.flatpak.items) |item| {
                if (item.kind != 0 or item.install_level != scope or !eql(item.id, id)) continue;
                if (!eql(item.remote, group.remote)) return error.FlatpakOriginConflict;
                found = true;
            }
            if (!found) try plan.install.append(allocator, .{ .backend = .flatpak, .name = id, .scope = group.scope, .remote = group.remote });
        }
        if (prune and flatpak.prune.enabled and (group.prune orelse true)) {
            for (state.flatpak.items) |item| {
                if (item.kind != 0 or item.install_level != scope or !eql(item.remote, group.remote) or contains(group.packages, item.id)) continue;
                // Ref IDs include arch and branch. Refuse ambiguous removal
                // through a backend that resolves targets by application ID.
                var matches: usize = 0;
                for (state.flatpak.items) |other| if (other.install_level == scope and eql(other.id, item.id)) {
                    matches += 1;
                };
                if (matches != 1) return error.AmbiguousFlatpakRef;
                try plan.remove.append(allocator, .{ .backend = .flatpak, .name = try allocator.dupe(u8, item.id), .scope = group.scope, .remote = group.remote });
            }
        }
    }
}

fn expandPath(context: *runtime.RuntimeContext, path: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, path, "~/")) return path;
    const env = context.environment orelse return error.HomeNotConfigured;
    const home = env.get("HOME") orelse return error.HomeNotConfigured;
    return std.fs.path.join(context.allocator, &.{ home, path[2..] });
}

fn markerPath(context: *runtime.RuntimeContext, name: []const u8) ![]const u8 {
    const root = try xdg.stateHome(context);
    return std.fs.path.join(context.allocator, &.{ root, "shelly", "manifest-appimages", name });
}
fn appPath(context: *runtime.RuntimeContext, directory: []const u8, name: []const u8) ![]const u8 {
    const filename = try std.fmt.allocPrint(context.allocator, "{s}.AppImage", .{name});
    return std.fs.path.join(context.allocator, &.{ directory, filename });
}
fn planAppImage(context: *runtime.RuntimeContext, appimage: schema.AppImage, prune: bool, plan: *Plan) !void {
    const allocator = context.allocator;
    const directory = try expandPath(context, appimage.directory);
    var state = try list.runReal(context, .appimage, .{});
    defer state.deinit(allocator);
    for (appimage.packages) |package| {
        const wanted_path = try appPath(context, directory, package.name);
        var found = false;
        for (state.appimage.items) |item| {
            if (!eql(item.name, package.name)) continue;
            if (!eql(item.path orelse "", wanted_path)) return error.AppImagePathConflict;
            found = true;
        }
        if (found) {
            try std.Io.Dir.cwd().access(context.io, wanted_path, .{});
        } else {
            if (std.Io.Dir.cwd().access(context.io, wanted_path, .{})) |_| return error.UnmanagedAppImageFile else |err| if (err != error.FileNotFound) return err;
            try plan.install.append(allocator, .{ .backend = .appimage, .name = package.name, .directory = directory });
        }
    }
    if (!prune or !appimage.prune.enabled) return;
    for (state.appimage.items) |item| {
        var desired = false;
        for (appimage.packages) |package| if (eql(package.name, item.name)) {
            desired = true;
            break;
        };
        if (desired or std.mem.indexOfAny(u8, item.name, "/\\") != null or eql(item.name, ".") or eql(item.name, "..")) continue;
        const expected = try appPath(context, directory, item.name);
        if (!eql(item.path orelse "", expected)) continue;
        const marker = try markerPath(context, item.name);
        const marked = std.Io.Dir.cwd().readFileAlloc(context.io, marker, allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(marked);
        if (!eql(marked, expected)) continue;
        try plan.remove.append(allocator, .{ .backend = .appimage, .name = try allocator.dupe(u8, item.name), .directory = directory });
    }
}

fn showPlan(context: *runtime.RuntimeContext, plan: Plan, json: bool) !void {
    if (json) {
        var writer: std.json.Stringify = .{ .writer = context.stdout };
        try writer.write(.{ .install = plan.install.items, .remove = plan.remove.items, .alpm_prune_deferred = plan.alpm_prune_deferred, .ambiguous_foreign_retained = plan.ambiguous_foreign_retained });
        try context.stdout.writeByte('\n');
        return;
    }
    for (plan.install.items) |action|
        if (action.backend == .pkgbuild) {
            try context.stdout.print("Install  pkgbuild: {s} ({s})\n", .{ action.name, action.recipe });
        } else try context.stdout.print("Install  {s}: {s} {s} {s}\n", .{ @tagName(action.backend), action.name, action.scope, action.remote });
    for (plan.remove.items) |action| try context.stdout.print("Remove   {s}: {s} {s} {s}\n", .{ @tagName(action.backend), action.name, action.scope, action.remote });
    if (plan.alpm_prune_deferred) try context.stdout.writeAll("ALPM removals deferred until installed dependencies are known.\n");
    if (plan.ambiguous_foreign_retained != 0) try context.stdout.print("Retained {d} foreign packages with ambiguous source; select all ALPM sources to reconcile them.\n", .{plan.ambiguous_foreign_retained});
    try context.stdout.print("Install: {d}  Remove: {d}\n", .{ plan.install.items.len, plan.remove.items.len });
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
    var aur: std.ArrayList([]const u8) = .empty;
    try repo.appendSlice(context.allocator, &.{ "install", "standard", "--upgrade", "--no-confirm" });
    try aur.appendSlice(context.allocator, &.{ "install", "aur", "--needed", "--no-confirm" });
    if (no_check) try aur.append(context.allocator, "--no-check");
    try aur.appendSlice(context.allocator, overrides);
    if (aur_url) |url| try aur.appendSlice(context.allocator, &.{ "--aur-url", url });
    var aur_count: usize = 0;
    for (actions) |action| switch (action.backend) {
        .repo => try repo.append(context.allocator, action.name),
        .aur => {
            try aur.append(context.allocator, action.name);
            aur_count += 1;
        },
        else => {},
    };
    if (repo.items.len > 4) try invoke(context, repo.items);
    var local: std.ArrayList(local_pkgbuild.Recipe) = .empty;
    for (actions) |action| if (action.backend == .pkgbuild)
        try local.append(context.allocator, .{ .name = action.name, .path = action.recipe });
    try local_pkgbuild.installSelected(context, local.items, no_confirm, no_check, reviewed, aur_url, local_overrides);
    if (aur_count != 0) try invoke(context, aur.items);
    for (actions) |action| switch (action.backend) {
        .flatpak => {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(context.allocator, &.{ "install", "flatpak", "--no-confirm", "--remote", action.remote });
            if (eql(action.scope, "user")) try args.append(context.allocator, "--user");
            try args.append(context.allocator, action.name);
            try invoke(context, args.items);
        },
        .appimage => {
            for (manifest.appimage.?.packages) |package| if (eql(package.name, action.name)) {
                try installAppImage(context, package, action.directory);
                break;
            };
        },
        else => {},
    };
}

fn installAppImage(context: *runtime.RuntimeContext, package: schema.AppImagePackage, directory: []const u8) !void {
    const allocator = context.allocator;
    var random: [16]u8 = undefined;
    context.io.random(&random);
    const temp = try std.fmt.allocPrint(allocator, "/tmp/shelly-manifest-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try std.Io.Dir.cwd().createDir(context.io, temp, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(context.io, temp) catch {};
    const staging = try appPath(context, temp, package.name);
    if (package.source) |source| {
        try std.Io.Dir.copyFile(.cwd(), try expandPath(context, source), .cwd(), staging, context.io, .{});
    } else {
        const url = package.url orelse blk: {
            const github = package.github.?;
            const slash = std.mem.indexOfScalar(u8, github, '/').?;
            var update = pm.appimage.UpdateManager{ .allocator = allocator, .io = context.io, .environ = context.environ, .install_directory = directory, .local_db_path = "" };
            defer update.deinit();
            const release = (try update.check_github_update_pattern(github[0..slash], github[slash + 1 ..], package.name, "0", false, package.asset)) orelse return error.NoAppImageRelease;
            break :blk release.download_url;
        };
        if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidAppImageUrl;
        var downloader = pm.shared.Downloader.init(allocator, context.io, pm.shared.downloader.DownloadConfiguration.default());
        defer downloader.deinit();
        if (downloader.downloadToFile(url, staging, true) == .failure) return error.DownloadFailed;
    }
    if (package.sha256) |digest| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(context.io, staging, allocator, .limited(1024 * 1024 * 1024));
        defer allocator.free(bytes);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        if (!std.ascii.eqlIgnoreCase(digest, &std.fmt.bytesToHex(hash, .lower))) return error.ChecksumMismatch;
    }
    try invoke(context, &.{ "install", "appimage", "--no-confirm", "--install-path", directory, staging });
    const marker = try markerPath(context, package.name);
    try std.Io.Dir.cwd().createDirPath(context.io, std.fs.path.dirname(marker).?);
    try std.Io.Dir.cwd().writeFile(context.io, .{ .sub_path = marker, .data = try appPath(context, directory, package.name) });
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
        try invoke(context, alpm.items);
    }
    for (actions) |action| switch (action.backend) {
        .flatpak => try invoke(context, &.{ "remove", "flatpak", "--no-confirm", if (eql(action.scope, "user")) "--user" else "--system", action.name }),
        .appimage => {
            try invoke(context, &.{ "remove", "appimage", "--no-confirm", action.name });
            const marker = try markerPath(context, action.name);
            try std.Io.Dir.cwd().deleteFile(context.io, marker);
        },
        else => {},
    };
}

fn writeString(writer: *std.Io.Writer, value: []const u8) !void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.write(value);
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
    try writer.writeAll("[alpm]\nignore = [\n");
    for (foreign) |item| {
        const name = item.name() orelse continue;
        var known = false;
        for (aur.aur.items) |pkg| if (eql(pkg.name, name)) {
            known = true;
            break;
        };
        if (!known and item.install_reason() == .Explicit) {
            try writer.writeAll("   ");
            try writeString(writer, name);
            try writer.writeAll(",\n");
        }
    }
    try writer.writeAll("]\n\n[alpm.prune]\nenabled = false\n\n[[pkgs.installed]]\nrepo = [\n");
    for (native.standard.items) |item| {
        if (!eql(item.install_reason, "Explicit")) continue;
        var is_foreign = false;
        for (foreign) |pkg| if (eql(pkg.name() orelse "", item.name)) {
            is_foreign = true;
            break;
        };
        if (!is_foreign) {
            try writer.writeAll("   ");
            try writeString(writer, item.name);
            try writer.writeAll(",\n");
        }
    }
    try writer.writeAll("]\naur = [\n");
    for (aur.aur.items) |item| if (item.explicit) {
        try writer.writeAll("   ");
        try writeString(writer, item.name);
        try writer.writeAll(",\n");
    };
    try writer.writeAll("]\n");
    // Root exports only the native system state, not root's home.
    if (elevation.isRoot()) return;
    var flatpak: ?list.Result = list.runReal(context, .flatpak, .{}) catch |err| blk: {
        if (pm.flatpak.errors.unavailableMessage(err) != null) break :blk null;
        return err;
    };
    defer if (flatpak) |*state| state.deinit(allocator);
    if (flatpak) |state| {
        try writer.writeAll("\n[flatpak.prune]\nenabled = false\n");
        var groups: std.StringHashMap(void) = .init(allocator);
        defer groups.deinit();
        for (state.flatpak.items) |item| {
            if (item.kind != 0 or item.install_level > 1 or item.remote.len == 0) continue;
            const key = try std.fmt.allocPrint(allocator, "{d}/{s}", .{ item.install_level, item.remote });
            if (groups.contains(key)) continue;
            try groups.put(key, {});
            try writer.writeAll("\n[[flatpak.sources]]\nscope = ");
            try writeString(writer, if (item.install_level == 0) "system" else "user");
            try writer.writeAll("\nremote = ");
            try writeString(writer, item.remote);
            try writer.writeAll("\npackages = [\n");
            var ids: std.StringHashMap(void) = .init(allocator);
            defer ids.deinit();
            for (state.flatpak.items) |other| {
                if (other.kind != 0 or other.install_level != item.install_level or !eql(other.remote, item.remote) or ids.contains(other.id)) continue;
                try ids.put(other.id, {});
                try writer.writeAll("   ");
                try writeString(writer, other.id);
                try writer.writeAll(",\n");
            }
            try writer.writeAll("]\n");
        }
    }
    var images = try list.runReal(context, .appimage, .{});
    defer images.deinit(allocator);
    const directory = try xdg.binHome(context);
    try writer.writeAll("\n[appimage]\ndirectory = ");
    try writeString(writer, directory);
    var any = false;
    for (images.appimage.items) |item| {
        const path = item.path orelse continue;
        if (!eql(std.fs.path.dirname(path) orelse "", directory)) continue;
        any = true;
        try writer.writeAll("\n\n[[appimage.packages]]\nname = ");
        try writeString(writer, item.name);
        try writer.writeAll("\nsource = ");
        try writeString(writer, path);
    }
    if (!any) try writer.writeAll("\npackages = []");
    try writer.writeByte('\n');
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

test "declarative Flatpak updates require the declared scope and origin" {
    const config: schema.Flatpak = .{ .sources = &.{
        .{ .scope = "user", .remote = "flathub", .packages = &.{"org.example.App"} },
    } };
    try std.testing.expect(flatpakDeclared(config, "org.example.App", 1, "flathub"));
    try std.testing.expect(!flatpakDeclared(config, "org.example.App", 0, "flathub"));
    try std.testing.expect(!flatpakDeclared(config, "org.example.App", 1, "other"));
    try std.testing.expect(!flatpakDeclared(config, "org.example.Other", 1, "flathub"));
}
