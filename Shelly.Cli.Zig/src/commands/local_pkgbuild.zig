const force = @import("force_options.zig");
const std = @import("std");
const pm = @import("PackageManager");
const parser = @import("../cli/parser.zig");
const spec = @import("../cli/spec.zig");
const runtime = @import("../runtime/context.zig");
const xdg = @import("../runtime/xdg.zig");
const elevation = @import("../runtime/elevation.zig");
const managed = pm.user_account.managed_build;

const eql = @import("system_manifest.zig").eql;
const Revision = struct { url: []const u8, branch: []const u8, commit: []const u8 };
const Receipt = struct {
    recipe: []const u8,
    fingerprint: []const u8,
    version: []const u8,
    build_date: i64,
    install_date: ?i64,
    revisions: []const Revision,
};
pub const Recipe = struct { name: []const u8, path: []const u8, force_clean: bool = false, force_download: bool = false };
pub const Index = std.StringHashMap(Recipe);
const cwd = std.Io.Dir.cwd;

pub fn resolvePath(context: *runtime.RuntimeContext, path: []const u8, base: []const u8) ![]const u8 {
    if (path.len == 0) return error.EmptyRecipePath;
    const a = context.allocator;
    const expanded = if (std.mem.startsWith(u8, path, "~/"))
        try std.fs.path.join(a, &.{ try pm.user_account.callerHome(a, context.environ), path[2..] })
    else
        path;
    return std.fs.path.resolveAlloc(a, &.{ base, expanded });
}

fn registryPath(context: *runtime.RuntimeContext) ![]const u8 {
    if (!@import("builtin").is_test) return context.allocator.dupe(u8, managed.config ++ "/pkgbuild-paths.toml");
    return std.fs.path.join(context.allocator, &.{ try xdg.configHome(context), "shelly", "pkgbuild-paths.toml" });
}

const Registry = struct { paths: []const []const u8 = &.{} };

fn parsePaths(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var reader = @import("toml").Parser(Registry).init(a);
    defer reader.deinit();
    reader.options.disallow_unknown_fields = true;
    const parsed = try reader.parseString(bytes);
    defer parsed.deinit();
    const paths = try a.alloc([]const u8, parsed.value.paths.len);
    for (parsed.value.paths, paths) |path, *copy| copy.* = try a.dupe(u8, path);
    return paths;
}

pub fn readPaths(context: *runtime.RuntimeContext) ![]const []const u8 {
    const a = context.allocator;
    const path = try registryPath(context);
    const bytes = cwd().readFileAlloc(context.io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            const legacy = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "pkgbuild-paths.json" });
            const old = cwd().readFileAlloc(context.io, legacy, a, .limited(1024 * 1024)) catch |failure| switch (failure) {
                error.FileNotFound => return &.{},
                else => return failure,
            };
            return (try std.json.parseFromSlice([]const []const u8, a, old, .{ .allocate = .alloc_always })).value;
        },
        else => return err,
    };
    return parsePaths(a, bytes);
}

fn writePaths(context: *runtime.RuntimeContext, paths: []const []const u8) !void {
    const a = context.allocator;
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try output.writer.writeAll("paths = ");
    try std.json.Stringify.value(paths, .{}, &output.writer);
    try output.writer.writeByte('\n');
    try atomicWrite(context, try registryPath(context), output.writer.buffered());
}

fn atomicWrite(context: *runtime.RuntimeContext, path: []const u8, data: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return error.InvalidStatePath;
    if (@import("builtin").is_test) {
        try cwd().createDirPath(context.io, parent);
    } else if (eql(parent, managed.config)) {
        try managed.ensureConfigDirectory(context.allocator, context.io);
    } else if (eql(parent, managed.state ++ "/pkgbuild")) {
        try managed.ensureLocalReceiptDirectory(context.allocator, context.io);
    } else return error.InvalidStatePath;
    var random: [16]u8 = undefined;
    context.io.random(&random);
    const temporary = try std.fmt.allocPrint(context.allocator, "{s}.{s}.tmp", .{ path, std.fmt.bytesToHex(random, .lower) });
    var file = try cwd().createFile(context.io, temporary, .{ .exclusive = true, .permissions = .fromMode(if (@import("builtin").is_test) 0o600 else 0o644) });
    defer cwd().deleteFile(context.io, temporary) catch {};
    {
        defer file.close(context.io);
        if (!@import("builtin").is_test) try file.setPermissions(context.io, .fromMode(0o644));
        try file.writeStreamingAll(context.io, data);
    }
    try std.Io.Dir.rename(.cwd(), temporary, .cwd(), path, context.io);
}

pub fn discover(context: *runtime.RuntimeContext, paths: []const []const u8, base: []const u8) !Index {
    const a = context.allocator;
    var index = Index.init(a);
    errdefer index.deinit();
    for (paths) |raw| {
        const path = try resolvePath(context, raw, base);
        // Detect ambiguity inside a collection even when a higher-priority
        // collection already provides the same name.
        var collection = Index.init(a);
        defer collection.deinit();
        var root = try cwd().openDir(context.io, path, .{ .iterate = true });
        defer root.close(context.io);
        var iter = root.iterate();
        while (try iter.next(context.io)) |entry| {
            if (entry.kind != .directory or std.mem.startsWith(u8, entry.name, ".")) continue;
            const candidate = try std.fs.path.join(a, &.{ path, entry.name, "PKGBUILD" });
            const stat = cwd().statFile(context.io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.kind != .file) return error.InvalidLocalRecipe;
            const recipe = try cwd().realPathFileAlloc(context.io, candidate, a);
            const reader = pm.pkgbuild.Parser{ .allocator = a, .io = context.io };
            var names = try reader.package_names(recipe);
            defer names.deinit(a);
            for (names.items) |name| {
                if (!@import("system_manifest.zig").token(name)) return error.InvalidPackageName;
                if (collection.get(name)) |previous| {
                    if (eql(previous.path, recipe)) continue;
                    try context.stderr.print("Duplicate local package {s}: {s} and {s}\n", .{ name, previous.path, recipe });
                    return error.DuplicateLocalPackage;
                }
                const owned = try a.dupe(u8, name);
                try collection.put(owned, .{ .name = owned, .path = recipe });
                if (!index.contains(owned)) try index.put(owned, .{ .name = owned, .path = recipe });
            }
        }
    }
    return index;
}

fn isLess(_: void, a: Recipe, b: Recipe) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}
fn sorted(context: *runtime.RuntimeContext, index: *const Index) ![]Recipe {
    const items = try context.allocator.alloc(Recipe, index.count());
    var iterator = index.valueIterator();
    var i: usize = 0;
    while (iterator.next()) |item| : (i += 1) items[i] = item.*;
    std.mem.sort(Recipe, items, {}, isLess);
    return items;
}

fn receiptPath(context: *runtime.RuntimeContext, name: []const u8) ![]const u8 {
    if (!@import("builtin").is_test) return std.fs.path.join(context.allocator, &.{ managed.state, "pkgbuild", name });
    return std.fs.path.join(context.allocator, &.{ try xdg.stateHome(context), "shelly", "pkgbuild", name });
}

fn readReceipt(context: *runtime.RuntimeContext, name: []const u8) !?Receipt {
    const bytes = cwd().readFileAlloc(context.io, try receiptPath(context, name), context.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return (try std.json.parseFromSlice(Receipt, context.allocator, bytes, .{ .allocate = .alloc_always })).value;
}

fn pathLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// Exclude only recognizable build outputs; arbitrary archives can be inputs.
fn generatedRootEntry(name: []const u8) bool {
    if (eql(name, "src") or eql(name, "pkg") or eql(name, ".sources.shelly-staging") or eql(name, ".src.shelly-staging")) return true;
    if (std.mem.startsWith(u8, name, ".shelly-step-") and std.mem.endsWith(u8, name, ".bash")) return true;
    const archive = if (std.mem.endsWith(u8, name, ".sig")) name[0 .. name.len - 4] else name;
    for ([_][]const u8{ ".pkg.tar", ".pkg.tar.gz", ".pkg.tar.bz2", ".pkg.tar.xz", ".pkg.tar.zst", ".pkg.tar.lz4", ".pkg.tar.lrz", ".pkg.tar.lzo", ".pkg.tar.Z" }) |suffix|
        if (std.mem.endsWith(u8, archive, suffix)) return true;
    return false;
}

fn excludedPath(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    if (parts.next()) |first| {
        if (generatedRootEntry(first) or eql(first, ".git")) return true;
    }
    while (parts.next()) |part| if (eql(part, ".git")) return true;
    return false;
}

// Snapshot recipe inputs. Safe relative links to regular in-tree files are
// materialized as regular files, because the native review requires those.
// Directory links, dangling links and links to excluded/outside paths fail.

fn snapshot(context: *runtime.RuntimeContext, source: []const u8, destination: ?[]const u8) ![]const u8 {
    const a = context.allocator;
    var dir = try cwd().openDir(context.io, source, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(context.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    while (try walker.next(context.io)) |entry| {
        // makepkg and Shelly create these directories in the recipe root.
        // A previous manual build must not become an input to this build.
        if (excludedPath(entry.path)) {
            if (entry.kind == .directory) walker.leave(context.io);
            continue;
        }
        switch (entry.kind) {
            .directory => if (destination) |dest| {
                const target_dir = try std.fs.path.join(a, &.{ dest, entry.path });
                try cwd().createDirPath(context.io, target_dir);
                try cwd().setFilePermissions(context.io, target_dir, .fromMode(0o700), .{});
            },
            .file, .sym_link => {
                if (eql(entry.path, ".shelly-vcs.json")) return error.ReservedRecipeFile;
                try files.append(a, try a.dupe(u8, entry.path));
            },
            else => {
                try context.stderr.print("Unsupported local recipe entry: {s}/{s} (only regular files and directories are supported).\n", .{ source, entry.path });
                return error.UnsupportedRecipeFileType;
            },
        }
    }
    std.mem.sort([]const u8, files.items, {}, pathLess);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (files.items) |path| {
        var stat = try dir.statFile(context.io, path, .{ .follow_symlinks = false });
        var input = path;
        if (stat.kind == .sym_link) {
            var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const size = try dir.readLink(context.io, path, &target_buffer);
            const target = target_buffer[0..size];
            const full = try std.fs.path.join(a, &.{ source, path });
            const canonical = cwd().realPathFileAlloc(context.io, full, a) catch {
                try context.stderr.print("Dangling or unresolvable recipe link: {s}\n", .{full});
                return error.UnsupportedRecipeFileType;
            };
            if (std.fs.path.isAbsolute(target) or !std.mem.startsWith(u8, canonical, source) or
                canonical.len <= source.len or canonical[source.len] != '/' or
                excludedPath(canonical[source.len + 1 ..]))
            {
                try context.stderr.print("Recipe link points outside retained inputs: {s}\n", .{full});
                return error.UnsupportedRecipeFileType;
            }
            input = canonical[source.len + 1 ..];
            stat = try dir.statFile(context.io, input, .{ .follow_symlinks = false });
        }
        if (stat.kind != .file) {
            try context.stderr.print("Local recipe entry is not a regular file: {s}/{s}\n", .{ source, path });
            return error.UnsupportedRecipeFileType;
        }
        const opened = try managed.readRegular(a, context.io, dir, input, .limited(128 * 1024 * 1024));
        const bytes = opened.bytes;
        stat = opened.stat;
        defer a.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        hash.update(path);
        hash.update(&.{0});
        hash.update(&digest);
        const mode = stat.permissions.toMode();
        hash.update(std.mem.asBytes(&mode));
        if (destination) |dest| {
            const target = try std.fs.path.join(a, &.{ dest, path });
            const permissions: std.Io.File.Permissions = .fromMode((mode & 0o777) | 0o600);
            var file = try cwd().createFile(context.io, target, .{ .exclusive = true, .permissions = permissions });
            defer file.close(context.io);
            try file.writeStreamingAll(context.io, bytes);
            try file.setPermissions(context.io, permissions);
        }
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

const Installed = struct {
    version: []const u8,
    build_date: i64,
    install_date: ?i64,
    fn same(a: Installed, b: Installed) bool {
        return eql(a.version, b.version) and a.build_date == b.build_date and a.install_date == b.install_date;
    }
};
fn installedInfo(context: *runtime.RuntimeContext, name: []const u8) !?Installed {
    const a = context.allocator;
    const manager = try pm.Manager.init(a, context.environ, .{ .config_path = context.config_path, .use_root = false });
    defer manager.deinit();
    const installed = try manager.get_installed_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(a, installed);
    for (installed) |item| if (eql(item.name() orelse "", name)) {
        return .{
            .version = try a.dupe(u8, item.version() orelse return error.MissingInstalledVersion),
            .build_date = item.build_date(),
            .install_date = item.install_date(),
        };
    };
    return null;
}

/// Verify that the currently installed package matches a local build receipt.
pub fn hasVerifiedReceipt(context: *runtime.RuntimeContext, name: []const u8) !bool {
    const receipt = (try readReceipt(context, name)) orelse return false;
    const installed = (try installedInfo(context, name)) orelse return false;
    return eql(receipt.version, installed.version) and receipt.build_date == installed.build_date and receipt.install_date == installed.install_date;
}

/// Build overrides shared by local, declarative, and aggregate operations.
pub fn buildOverrides(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) ![]const []const u8 {
    if (has(invocation, "--check") and has(invocation, "--no-check")) return error.ConflictingCheckOptions;
    if (has(invocation, "--sign") and has(invocation, "--nosign")) return error.ConflictingSigningOptions;
    var flags: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "--check", "--sign", "--nosign" }) |name| {
        if (has(invocation, name)) try flags.append(context.allocator, name);
    }
    return flags.toOwnedSlice(context.allocator);
}

/// Native builder-only overrides, in addition to the shared AUR options.
pub fn localBuildOverrides(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) ![]const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    try flags.appendSlice(context.allocator, try buildOverrides(context, invocation));
    for (invocation.options) |option| {
        if ((eql(option.name, "--clean-build") or eql(option.name, "--redownload")) and eql(option.value orelse "true", "true"))
            try flags.append(context.allocator, option.name);
    }
    if (has(invocation, "--prefer-repo-deps")) try flags.append(context.allocator, "--prefer-repo-deps");
    for (invocation.options) |option| if (eql(option.name, "--compression-level")) {
        const level = option.value orelse return error.InvalidCompressionLevel;
        if (level.len != 1 or level[0] < '1' or level[0] > '5') return error.InvalidCompressionLevel;
        try flags.appendSlice(context.allocator, &.{ "--compression-level", level });
    };
    return flags.toOwnedSlice(context.allocator);
}

pub const StagedRecipe = struct { directory: []const u8, path: []const u8, fingerprint: []const u8 };

pub fn stageRecipe(context: *runtime.RuntimeContext, source: []const u8, environ: std.process.Environ) !StagedRecipe {
    const a = context.allocator;
    var random: [16]u8 = undefined;
    context.io.random(&random);
    const stage = try std.fs.path.join(a, &.{ managed.local_cache, &std.fmt.bytesToHex(random, .lower) });
    try cwd().createDir(context.io, stage, .fromMode(0o700));
    errdefer cwd().deleteTree(context.io, stage) catch {};
    try cwd().setFilePermissions(context.io, stage, .fromMode(0o700), .{});
    const fingerprint = try snapshot(context, source, stage);
    // Transfer only a new private snapshot, never the original recipe tree.
    const owner = (try pm.user_account.byName(a, "nobody")) orelse return error.BuildUserUnavailable;
    defer owner.deinit(a);
    const identity = try std.fmt.allocPrint(a, "{d}:{d}", .{ owner.uid, owner.gid });
    if (owner.uid == 0 or owner.gid == 0) return error.BuildUserUnavailable;
    // Keep the root of the snapshot inaccessible until every descendant is
    // transferred. Nobody cannot replace entries during the privileged walk.
    const ownership = try std.process.run(a, context.io, .{ .argv = &.{ "/usr/bin/find", stage, "-depth", "-mindepth", "1", "-exec", "/usr/bin/chown", "--no-dereference", "--", identity, "{}", "+" } });
    defer a.free(ownership.stdout);
    defer a.free(ownership.stderr);
    if (ownership.term != .exited or ownership.term.exited != 0) return error.BuildOwnershipFailed;
    var stage_dir = try cwd().openDir(context.io, stage, .{ .iterate = true, .follow_symlinks = false });
    defer stage_dir.close(context.io);
    try stage_dir.setOwner(context.io, owner.uid, owner.gid);
    try managed.verifyWritableDirectory(a, context.io, environ, stage);
    return .{ .directory = stage, .path = try std.fs.path.join(a, &.{ stage, "PKGBUILD" }), .fingerprint = fingerprint };
}

pub fn install(context: *runtime.RuntimeContext, recipe: Recipe, no_confirm: bool, no_check: bool, reviewed: bool, aur_url: ?[]const u8, overrides: []const []const u8) !void {
    return installGroup(context, &.{recipe}, no_confirm, no_check, reviewed, aur_url, overrides);
}

fn installGroup(context: *runtime.RuntimeContext, recipes: []const Recipe, no_confirm: bool, no_check: bool, reviewed: bool, aur_url: ?[]const u8, overrides: []const []const u8) !void {
    const a = context.allocator;
    const recipe = recipes[0];
    if (!elevation.isRoot()) return error.ElevationRequired;
    var environment = try managed.Environment.init(a, context.io, context.environ);
    defer environment.deinit(a);
    const configured_root = managed.local_cache;
    try cwd().createDirPath(context.io, configured_root);
    const root = try cwd().realPathFileAlloc(context.io, configured_root, a);
    const source = std.fs.path.dirname(recipe.path).?;
    if (eql(root, source) or (std.mem.startsWith(u8, root, source) and root[source.len] == '/')) return error.CacheInsideRecipe;
    const previous = try a.alloc(?Installed, recipes.len);
    for (recipes, previous) |member, *old| old.* = try installedInfo(context, member.name);
    var recipe_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(recipe.path, &recipe_hash, .{});
    const source_cache = try std.fs.path.join(a, &.{ managed.home, "sources", &std.fmt.bytesToHex(recipe_hash, .lower) });
    // Create these as the build account with explicit modes even under a
    // restrictive inherited umask. Do not repair arbitrary existing trees.
    for ([_][]const u8{ managed.home ++ "/sources", source_cache }) |directory| {
        try pm.user_account.caller_io.run(a, context.io, environment.environ, &.{ "/usr/bin/mkdir", "-p", "-m", "700", "--", directory }, null, managed.home);
        try managed.verifyWritableDirectory(a, context.io, environment.environ, directory);
    }
    const staged_recipe = try stageRecipe(context, source, environment.environ);
    const stage = staged_recipe.directory;
    const fingerprint = staged_recipe.fingerprint;
    var completed = false;
    defer if (completed) {
        cwd().deleteTree(context.io, stage) catch {};
    } else {
        context.stderr.print("Build snapshot retained: {s}\n", .{stage}) catch {};
    };
    const staged = try std.fs.path.join(a, &.{ stage, "PKGBUILD" });
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "build", "--install", "--sync-deps", "--record-vcs", "--local-source-cache", source_cache });
    for (recipes) |member| try args.appendSlice(a, &.{ "--package", member.name });
    if (no_confirm) try args.append(a, "--no-confirm");
    if (no_check) try args.append(a, "--no-check");
    if (reviewed) try args.append(a, "--reviewed");
    try args.appendSlice(a, overrides);
    if (aur_url) |url| try args.appendSlice(a, &.{ "--aur-url", url });
    if (context.config_path) |path| try args.appendSlice(a, &.{ "--config", path });
    try args.append(a, staged);
    const legacy = try spec.Manifest.load(a);
    const invocation = try parser.parse(a, &legacy, args.items);
    if (invocation != .dispatch) return error.InvalidInternalOperation;
    {
        const original_environment = context.environment;
        const original_environ = context.environ;
        const was_managed = context.managed_build_active;
        context.managed_build_active = true;
        context.environment = &environment.map;
        context.environ = environment.environ;
        defer {
            context.environment = original_environment;
            context.environ = original_environ;
            context.managed_build_active = was_managed;
        }
        if (try context.dispatch(&invocation.dispatch) != 0) return error.LocalBuildFailed;
    }
    var revision_dir = try cwd().openDir(context.io, stage, .{ .follow_symlinks = false });
    defer revision_dir.close(context.io);
    const data = (try managed.readRegular(a, context.io, revision_dir, ".shelly-vcs.json", .limited(1024 * 1024))).bytes;
    const revisions = try std.json.parseFromSlice([]const Revision, a, data, .{ .allocate = .alloc_always });
    const records = try a.alloc(Receipt, recipes.len);
    for (recipes, previous, records) |member, prior, *record| {
        const installed = (try installedInfo(context, member.name)) orelse return error.LocalInstallationIncomplete;
        // An interactive native installer can return zero after cancellation.
        if (prior) |old| if (old.same(installed)) return error.LocalInstallationNotConfirmed;
        record.* = .{ .recipe = member.path, .fingerprint = fingerprint, .version = installed.version, .build_date = installed.build_date, .install_date = installed.install_date, .revisions = revisions.value };
    }
    for (recipes, records) |member, record|
        try atomicWrite(context, try receiptPath(context, member.name), try std.json.Stringify.valueAlloc(a, record, .{}));
    completed = true;
}

// Order the explicitly selected recipes by exact local dependency names.
// The existing builder resolves all remaining requirements through ALPM/AUR.
pub fn installSelected(context: *runtime.RuntimeContext, recipes: []const Recipe, no_confirm: bool, no_check: bool, reviewed: bool, aur_url: ?[]const u8, overrides: []const []const u8) !void {
    const a = context.allocator;
    var pending: std.ArrayList(Recipe) = .empty;
    for (recipes) |recipe| {
        for (pending.items) |existing| {
            if (eql(existing.name, recipe.name)) break;
        } else try pending.append(a, recipe);
    }
    var order: std.ArrayList([]const Recipe) = .empty;
    while (pending.items.len != 0) {
        var ready: ?[]const u8 = null;
        for (pending.items) |recipe| {
            var blocked = false;
            for (pending.items) |member| {
                if (!eql(member.path, recipe.path)) continue;
                const reader = pm.pkgbuild.Parser{ .allocator = a, .io = context.io, .selected_package_name = member.name };
                var metadata = try reader.parser(member.path);
                defer metadata.deinit(a);
                const sets = [_]?[]const pm.pkgbuild.parser.parsed_dep{
                    metadata.parsed_depends, metadata.parsed_global_depends,
                    metadata.parsed_make_depends, if (no_check) null else metadata.parsed_check_depends,
                };
                for (sets) |set| for (set orelse &.{}) |dependency| {
                    for (pending.items) |other| {
                        if (!eql(other.path, recipe.path) and eql(other.name, dependency.name)) {
                            blocked = true;
                            break;
                        }
                    }
                };
                if (blocked) break;
            }
            if (!blocked) {
                ready = recipe.path;
                break;
            }
        }
        const path = ready orelse return error.LocalDependencyCycle;
        var group: std.ArrayList(Recipe) = .empty;
        var index: usize = 0;
        while (index < pending.items.len) {
            if (eql(pending.items[index].path, path))
                try group.append(a, pending.orderedRemove(index))
            else
                index += 1;
        }
        try order.append(a, try group.toOwnedSlice(a));
    }
    for (order.items) |group| {
        var flags: std.ArrayList([]const u8) = .empty;
        try flags.appendSlice(a, overrides);
        for (group) |member| if (member.force_clean) {
            try flags.append(a, "--clean-build");
            break;
        };
        for (group) |member| if (member.force_download) {
            try flags.append(a, "--redownload");
            break;
        };
        try installGroup(context, group, no_confirm, no_check, reviewed, aur_url, flags.items);
    }
}

pub const UpdateState = enum { not_installed, current, update_available, unknown, untracked, held_or_ignored, repository_package, devel_skipped };
fn updateState(context: *runtime.RuntimeContext, recipe: Recipe, no_devel: bool, detail: *[]const u8) !UpdateState {
    const a = context.allocator;
    const installed = (try installedInfo(context, recipe.name)) orelse return .not_installed;
    const current = installed.version;
    const manager = try pm.Manager.init(a, context.environ, .{ .config_path = context.config_path, .use_root = false });
    defer manager.deinit();
    var held = try manager.get_held_packages();
    defer held.deinit(a);
    var ignored = try manager.get_ignored_packages();
    defer ignored.deinit(a);
    for (held.items) |name| if (eql(name, recipe.name)) return .held_or_ignored;
    for (ignored.items) |name| if (eql(name, recipe.name)) return .held_or_ignored;
    const foreign = try manager.get_foreign_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(a, foreign);
    for (foreign) |item| {
        if (eql(item.name() orelse "", recipe.name)) break;
    } else return .repository_package;
    const reader = pm.pkgbuild.Parser{ .allocator = a, .io = context.io, .selected_package_name = recipe.name };
    var metadata = try reader.parser(recipe.path);
    defer metadata.deinit(a);
    const moving = hasMovingGit(metadata, recipe.name);
    const record = try readReceipt(context, recipe.name);
    if (record) |saved| {
        if (!eql(saved.version, current) or saved.build_date != installed.build_date or saved.install_date != installed.install_date) {
            if (moving) return if (no_devel) .devel_skipped else .untracked;
            const comparison = (try compareRecipeVersion(a, metadata, current)) orelse {
                detail.* = "Recipe version cannot be determined";
                return .unknown;
            };
            if (comparison < 0) detail.* = "Recipe version is older than installed version";
            return if (comparison > 0) .update_available else if (comparison == 0) .untracked else .unknown;
        }
        const fingerprint = try snapshot(context, std.fs.path.dirname(recipe.path).?, null);
        if (!eql(saved.recipe, recipe.path) or !eql(fingerprint, saved.fingerprint)) {
            if (!moving) {
                if (try compareRecipeVersion(a, metadata, current)) |comparison| {
                    if (comparison < 0) {
                        detail.* = "Recipe version is older than installed version";
                        return .unknown;
                    }
                }
            }
            return .update_available;
        }
        if (no_devel and (moving or saved.revisions.len != 0)) return .devel_skipped;
        if (moving and saved.revisions.len == 0) {
            detail.* = "Missing Git revision baseline";
            return .untracked;
        }
        var unknown = false;
        for (saved.revisions) |revision| {
            const ref = if (revision.branch.len == 0) "HEAD" else try std.fmt.allocPrint(a, "refs/heads/{s}", .{revision.branch});
            var env: ?managed.Environment = if (elevation.isRoot()) try managed.Environment.init(a, context.io, context.environ) else null;
            defer if (env) |*value| value.deinit(a);
            const effective = if (env) |value| value.environ else context.environ;
            var git = try pm.user_account.caller_io.command(a, effective, &.{ "/usr/bin/git", "ls-remote", "--exit-code", "--", revision.url, ref });
            defer git.deinit(a);
            const result = pm.process_runner.runWithEnvironment(a, context.io, effective, git.asConst(), if (env != null) managed.home else "/", 15) catch |err| {
                detail.* = try std.fmt.allocPrint(a, "Git check failed: {s} ({s})", .{ ref, @errorName(err) });
                unknown = true;
                continue;
            };
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            if (result.exit_code != 0) {
                detail.* = try std.fmt.allocPrint(a, "Git check failed: {s} (exit {d})", .{ ref, result.exit_code });
                unknown = true;
                continue;
            }
            const tab = std.mem.indexOfScalar(u8, result.stdout, '\t') orelse {
                detail.* = "Invalid Git remote response";
                unknown = true;
                continue;
            };
            if (!eql(result.stdout[0..tab], revision.commit)) {
                detail.* = "Upstream Git revision changed";
                return .update_available;
            }
        }
        return if (unknown) .unknown else .current;
    }
    // A package installed outside this tool has no verified source baseline.
    // Moving sources cannot be compared against a static pkgver alone.
    if (moving) return if (no_devel) .devel_skipped else .untracked;
    if (metadata.dynamic_assignments.len != 0 or metadata.dynamic_source_assignments.len != 0) {
        detail.* = "Dynamic recipe without verified version baseline";
        return .unknown;
    }
    const comparison = (try compareRecipeVersion(a, metadata, current)) orelse {
        detail.* = "Recipe version cannot be determined";
        return .unknown;
    };
    if (comparison < 0) detail.* = "Recipe version is older than installed version";
    return if (comparison > 0) .update_available else if (comparison == 0) .untracked else .unknown;
}

fn hasMovingGit(metadata: pm.pkgbuild.parser.Pkgbuild, name: []const u8) bool {
    var has_git_source = false;
    if (metadata.source) |sources| for (sources) |source| {
        if (std.mem.indexOf(u8, source, "git+") == null) continue;
        has_git_source = true;
        if (std.mem.indexOf(u8, source, "#tag=") == null and std.mem.indexOf(u8, source, "#commit=") == null) return true;
    };
    return !has_git_source and std.mem.endsWith(u8, name, "-git");
}

fn compareRecipeVersion(a: std.mem.Allocator, metadata: pm.pkgbuild.parser.Pkgbuild, current: []const u8) !?c_int {
    const version = metadata.pkg_version orelse return null;
    const release = metadata.pkg_rel orelse return null;
    const full = try std.fmt.allocPrint(a, "{s}{s}{s}-{s}", .{ metadata.epoch orelse "", if (metadata.epoch != null) ":" else "", version, release });
    return pm.Manager.version_compare(try a.dupeSentinel(u8, full, 0), try a.dupeSentinel(u8, current, 0));
}

pub const UpdateRow = struct {
    name: []const u8,
    path: []const u8,
    state: UpdateState,
    detail: []const u8 = "",
    force_clean: bool = false,
    force_download: bool = false,
};

/// An omitted selection checks every registered recipe; an explicit selection
/// checks only the manifest's local package names (including missing ones).
pub fn collectUpdates(context: *runtime.RuntimeContext, index: *const Index, selection: ?[]const []const u8, no_devel: bool) ![]const UpdateRow {
    const recipes = try sorted(context, index);
    if (selection) |names| for (names) |name| {
        if (!index.contains(name)) {
            try context.stderr.print("No local PKGBUILD provides {s}.\n", .{name});
            return error.UnknownLocalPackage;
        }
    };
    var rows: std.ArrayList(UpdateRow) = .empty;
    for (recipes) |recipe| {
        if (selection) |names| if (!@import("system_manifest.zig").contains(names, recipe.name)) continue;
        var detail: []const u8 = "";
        const state = try updateState(context, recipe, no_devel, &detail);
        if (state == .not_installed and selection == null) continue;
        try rows.append(context.allocator, .{ .name = recipe.name, .path = recipe.path, .state = state, .detail = detail });
    }
    return rows.toOwnedSlice(context.allocator);
}

pub fn registeredIndex(context: *runtime.RuntimeContext) !Index {
    const paths = try readPaths(context);
    if (paths.len == 0) return Index.init(context.allocator);
    return discover(context, paths, try std.process.currentPathAlloc(context.io, context.allocator));
}

/// Mark only installed, eligible local packages. Never override holds or
/// turn a missing manifest declaration into an installation during update.
pub fn forceRows(context: *runtime.RuntimeContext, rows: []UpdateRow, requests: []const force.Request, strict: bool) !void {
    for (requests) |request| {
        const row = for (rows) |*candidate| {
            if (eql(candidate.name, request.name)) break candidate;
        } else {
            if (strict) return force.reject(context, request, "not an installed local package in the selection");
            continue;
        };
        if (request.kind == .reinstall) return force.reject(context, request, "local recipes require --rebuild");
        switch (row.state) {
            .not_installed, .held_or_ignored, .repository_package => return force.reject(context, request, "package is missing, protected, or provided by a repository"),
            else => {},
        }
        row.state = .update_available;
        row.detail = "Explicit rebuild";
        if (request.kind == .clean_build) row.force_clean = true;
        if (request.kind == .redownload) row.force_download = true;
        if (row.force_download and row.force_clean) row.detail = "Fresh build and fresh sources"
        else if (row.force_download) row.detail = "Rebuild with fresh sources"
        else if (row.force_clean) row.detail = "Fresh build directory";
    }
}

pub fn shouldUpdate(row: UpdateRow, rebuild_untracked: bool) bool {
    return row.state == .update_available or (rebuild_untracked and row.state == .untracked);
}

pub fn hasUpdates(rows: []const UpdateRow, rebuild_untracked: bool) bool {
    for (rows) |row| if (shouldUpdate(row, rebuild_untracked)) return true;
    return false;
}

pub fn applyUpdates(context: *runtime.RuntimeContext, rows: []const UpdateRow, rebuild_untracked: bool, no_confirm: bool, no_check: bool, reviewed: bool, aur_url: ?[]const u8, overrides: []const []const u8) !void {
    var targets: std.ArrayList(Recipe) = .empty;
    for (rows) |row| if (shouldUpdate(row, rebuild_untracked))
        try targets.append(context.allocator, .{ .name = row.name, .path = row.path, .force_clean = row.force_clean, .force_download = row.force_download });
    try installSelected(context, targets.items, no_confirm, no_check, reviewed, aur_url, overrides);
}

pub fn writeUpdates(context: *runtime.RuntimeContext, rows: []const UpdateRow) !void {
    if (rows.len == 0) {
        try context.stdout.writeAll("No local packages to check.\n");
        return;
    }
    const a = context.allocator;
    const cells = try a.alloc([]const []const u8, rows.len);
    for (rows, cells) |row, *line| line.* = try a.dupe([]const u8, &.{ row.name, @tagName(row.state), row.detail, row.path });
    try @import("../output/table.zig").write(context, &.{ "Package", "Status", "Details", "PKGBUILD" }, cells);
}

pub fn isPublicAll(invocation: *const parser.Invocation, action: []const u8) bool {
    const args = invocation.arguments;
    return args.len >= 3 and eql(args[0], "all") and eql(args[1], "update") and eql(args[2], action) and !invocation.globals.ui_mode;
}

fn has(invocation: *const parser.Invocation, flag: []const u8) bool {
    for (invocation.options) |option| if (eql(option.name, flag)) return !eql(option.value orelse "true", "false");
    return false;
}

pub fn dispatch(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !?u8 {
    if (!std.mem.startsWith(u8, invocation.command.path, "shelly pkgbuild ")) return null;
    const operation = invocation.command.path["shelly pkgbuild ".len..];
    if (eql(operation, "install") or eql(operation, "update run") or eql(operation, "path add") or eql(operation, "path remove")) {
        if (try elevation.relaunchIfNeeded(context, invocation.arguments)) |code| return code;
    }
    execute(context, invocation) catch |err| {
        try context.stderr.print("Local PKGBUILD operation failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn execute(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !void {
    const a = context.allocator;
    const operation = invocation.command.path["shelly pkgbuild ".len..];
    if (eql(operation, "install") or eql(operation, "update run")) _ = try localBuildOverrides(context, invocation);
    const paths = try readPaths(context);
    const base = try std.process.currentPathAlloc(context.io, a);
    if (std.mem.startsWith(u8, operation, "path ")) {
        if (eql(operation, "path list")) {
            if (invocation.globals.json) {
                try context.stdout.print("{s}\n", .{try std.json.Stringify.valueAlloc(a, paths, .{})});
            } else for (paths) |path| try context.stdout.print("{s}\n", .{path});
            return;
        }
        const target = try resolvePath(context, invocation.positionals[0], base);
        const add = eql(operation, "path add");
        const canonical = if (add) try cwd().realPathFileAlloc(context.io, target, a) else cwd().realPathFileAlloc(context.io, target, a) catch target;
        if (add) {
            var dir = try cwd().openDir(context.io, canonical, .{});
            dir.close(context.io);
        }
        if (add) for (paths) |path| if (eql(path, canonical)) return;
        var updated: std.ArrayList([]const u8) = .empty;
        for (paths) |path| if (!eql(path, canonical)) try updated.append(a, path);
        if (add) try updated.append(a, canonical) else if (paths.len == updated.items.len) return error.PathNotRegistered;
        try writePaths(context, updated.items);
        return;
    }
    var index = try discover(context, paths, base);
    defer index.deinit();
    const recipes = try sorted(context, &index);
    if (eql(operation, "list") or eql(operation, "search")) {
        var matches: std.ArrayList(Recipe) = .empty;
        for (recipes) |recipe| {
            if (eql(operation, "search") and std.mem.indexOf(u8, recipe.name, invocation.positionals[0]) == null) continue;
            try matches.append(a, recipe);
        }
        if (invocation.globals.json) {
            try context.stdout.print("{s}\n", .{try std.json.Stringify.valueAlloc(a, matches.items, .{})});
        } else if (matches.items.len == 0) {
            try context.stdout.writeAll("No matching local packages.\n");
        } else {
            const cells = try a.alloc([]const []const u8, matches.items.len);
            for (matches.items, cells) |recipe, *line| line.* = try a.dupe([]const u8, &.{ recipe.name, recipe.path });
            try @import("../output/table.zig").write(context, &.{ "Package", "PKGBUILD" }, cells);
        }
        return;
    }
    try @import("../config/native_backend.zig").apply(context);
    const aur_url: ?[]const u8 = blk: {
        for (invocation.options) |option| if (eql(option.name, "--aur-url") or eql(option.name, "--aur-urls")) break :blk option.value;
        break :blk null;
    };
    if (eql(operation, "install")) {
        var targets: std.ArrayList(Recipe) = .empty;
        for (invocation.positionals) |name|
            try targets.append(a, index.get(name) orelse return error.UnknownLocalPackage);
        try installSelected(context, targets.items, invocation.globals.no_confirm, has(invocation, "--no-check"), has(invocation, "--reviewed"), aur_url, try localBuildOverrides(context, invocation));
        return;
    }
    const rows = try a.dupe(UpdateRow, try collectUpdates(context, &index, null, has(invocation, "--no-devel")));
    try forceRows(context, rows, try force.requests(a, invocation), true);
    if (invocation.globals.json) {
        try context.stdout.print("{s}\n", .{try std.json.Stringify.valueAlloc(a, rows, .{})});
    } else try writeUpdates(context, rows);
    if (eql(operation, "update run")) {
        try applyUpdates(context, rows, has(invocation, "--rebuild-untracked"), invocation.globals.no_confirm, has(invocation, "--no-check"), has(invocation, "--reviewed"), aur_url, try localBuildOverrides(context, invocation));
    }
}

test "only verified updates and explicitly selected untracked recipes are applied" {
    const row: UpdateRow = .{ .name = "demo", .path = "/tmp/PKGBUILD", .state = .untracked };
    try std.testing.expect(!shouldUpdate(row, false));
    try std.testing.expect(shouldUpdate(row, true));
    for ([_]UpdateState{ .not_installed, .current, .unknown, .held_or_ignored, .repository_package, .devel_skipped }) |state| {
        try std.testing.expect(!shouldUpdate(.{ .name = row.name, .path = row.path, .state = state }, true));
    }
}

test "local snapshots exclude known output but retain ordinary source archives" {
    try std.testing.expect(excludedPath("src/checkout/file"));
    try std.testing.expect(excludedPath("pkg/demo/usr/lib/file"));
    try std.testing.expect(excludedPath("demo-1-1-x86_64.pkg.tar.zst.sig"));
    try std.testing.expect(excludedPath(".sources.shelly-staging/git"));
    try std.testing.expect(excludedPath("nested/.git/config"));
    try std.testing.expect(!excludedPath("patches/fix.patch"));
    try std.testing.expect(!excludedPath("source.tar.gz"));
    try std.testing.expect(!excludedPath("assets/src/file"));
}

test "local snapshots ignore manual builds and materialize safe file links" {
    const t = std.testing;
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var output = std.Io.Writer.Allocating.init(a);
    var context: runtime.RuntimeContext = .{ .allocator = a, .io = t.io, .stdout = &output.writer, .stderr = &output.writer };
    try temporary.dir.createDirPath(t.io, "recipe/src/build");
    try temporary.dir.createDirPath(t.io, "recipe/pkg/demo");
    try temporary.dir.createDirPath(t.io, "recipe/assets");
    try temporary.dir.createDirPath(t.io, "snapshot");
    try temporary.dir.writeFile(t.io, .{ .sub_path = "recipe/assets/input", .data = "retained input" });
    try temporary.dir.setFilePermissions(t.io, "recipe/assets/input", .fromMode(0o400), .{});
    try temporary.dir.writeFile(t.io, .{ .sub_path = "recipe/PKGBUILD", .data = "pkgname=demo\n" });
    try temporary.dir.writeFile(t.io, .{ .sub_path = "recipe/fix.patch", .data = "recipe input" });
    try temporary.dir.symLink(t.io, "fix.patch", "recipe/alias.patch", .{});
    try temporary.dir.symLink(t.io, "missing", "recipe/src/build/generated.so", .{});
    try temporary.dir.symLink(t.io, "missing", "recipe/pkg/demo/generated.so", .{});
    try temporary.dir.writeFile(t.io, .{ .sub_path = "recipe/demo-1-1-x86_64.pkg.tar.zst", .data = "old build" });
    const source = try temporary.dir.realPathFileAlloc(t.io, "recipe", a);
    const dest = try temporary.dir.realPathFileAlloc(t.io, "snapshot", a);
    const first = try snapshot(&context, source, dest);
    const copied = try temporary.dir.readFileAlloc(t.io, "snapshot/alias.patch", a, .limited(1024));
    try t.expectEqualStrings("recipe input", copied);
    const stat = try temporary.dir.statFile(t.io, "snapshot/alias.patch", .{ .follow_symlinks = false });
    try t.expectEqual(.file, stat.kind);
    const input_mode = (try temporary.dir.statFile(t.io, "snapshot/assets/input", .{})).permissions.toMode();
    try t.expectEqual(@as(u32, 0o600), input_mode & 0o700);
    const directory_mode = (try temporary.dir.statFile(t.io, "snapshot/assets", .{})).permissions.toMode();
    try t.expectEqual(@as(u32, 0o700), directory_mode & 0o777);
    try t.expectError(error.FileNotFound, temporary.dir.statFile(t.io, "snapshot/src", .{}));
    try t.expectError(error.FileNotFound, temporary.dir.statFile(t.io, "snapshot/pkg", .{}));
    try t.expectError(error.FileNotFound, temporary.dir.statFile(t.io, "snapshot/demo-1-1-x86_64.pkg.tar.zst", .{}));
    try temporary.dir.writeFile(t.io, .{ .sub_path = "recipe/demo-1-1-x86_64.pkg.tar.zst", .data = "new build" });
    try t.expectEqualStrings(first, try snapshot(&context, source, null));
    try temporary.dir.writeFile(t.io, .{ .sub_path = "outside", .data = "not a recipe input" });
    try temporary.dir.symLink(t.io, "../outside", "recipe/escapes.patch", .{});
    try t.expectError(error.UnsupportedRecipeFileType, snapshot(&context, source, null));
}

test "TOML registry retains collection priority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paths = try parsePaths(arena.allocator(), "paths = [\"/first collection\", \"/second\"]");
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/first collection", paths[0]);
    try std.testing.expectEqualStrings("/second", paths[1]);
}
