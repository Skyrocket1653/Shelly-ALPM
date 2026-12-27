//! Shared native package-manager locations and the unprivileged build identity.
//! The parent directories are administrative state, never owned by the builder.
const std = @import("std");
const accounts = @import("user_account.zig");

pub const config = "/etc/shelly";
pub const state = "/var/lib/shelly";
pub const cache = "/var/cache/shelly";
pub const aur_cache = cache ++ "/aur";
pub const home = cache ++ "/build-home";
pub const local_cache = cache ++ "/pkgbuild";
pub const runtime_cache = cache ++ "/runtime";
pub const vcs_store = state ++ "/vcs.json";

fn createDirectory(a: std.mem.Allocator, io: std.Io, path: []const u8, owner: ?accounts.Account) !void {
    const cwd = std.Io.Dir.cwd();
    const created = blk: {
        cwd.createDir(io, path, .fromMode(0o755)) catch |err| switch (err) {
            error.PathAlreadyExists => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    var dir = try cwd.openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    // Never recursively chown an existing, possibly builder-controlled tree.
    if (created) {
        try dir.setPermissions(io, .fromMode(0o755));
        if (owner) |user| try dir.setOwner(io, user.uid, user.gid);
    }
    const result = try std.process.run(a, io, .{ .argv = &.{ "/usr/bin/stat", "-c", "%u %a", "--", path } });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.InvalidManagedDirectory;
    var fields = std.mem.tokenizeAny(u8, result.stdout, " \t\n");
    const uid = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidManagedDirectory, 10);
    const mode = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidManagedDirectory, 8);
    if (uid != (if (owner) |user| user.uid else 0) or (mode & 0o022) != 0) return error.InvalidManagedDirectory;
    // Repair only missing access bits on these known, correctly owned
    // top-level Shelly directories; never follow links or chown old trees.
    const required: u32 = if (owner != null) 0o700 else 0o755;
    if ((mode & required) != required) try dir.setPermissions(io, .fromMode(@intCast((mode & 0o777) | required)));
}

/// Open a regular file beneath an already opened directory without following
/// any path component. Pin the inode with O_PATH before opening it for reading:
/// a hostile writer cannot replace it with a symlink, FIFO or device between
/// the type check and the read. This function is Linux-specific like setpriv.
pub fn readRegular(a: std.mem.Allocator, io: std.Io, directory: std.Io.Dir, relative: []const u8, limit: std.Io.Limit) !struct { bytes: []u8, stat: std.Io.File.Stat } {
    if (std.fs.path.isAbsolute(relative)) return error.InvalidManagedPath;
    var parts = std.mem.splitScalar(u8, relative, '/');
    var current = directory;
    var owned = false;
    defer if (owned) current.close(io);
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidManagedPath;
        if (parts.peek() != null) {
            const next = try current.openDir(io, part, .{ .follow_symlinks = false });
            if (owned) current.close(io);
            current = next;
            owned = true;
            continue;
        }
        const pinned = try current.openFile(io, part, .{ .path_only = true, .follow_symlinks = false });
        defer pinned.close(io);
        const info = try pinned.stat(io);
        if (info.kind != .file) return error.InvalidManagedFileType;
        const fd_path = try std.fmt.allocPrint(a, "/proc/self/fd/{d}", .{pinned.handle});
        defer a.free(fd_path);
        const file = try std.Io.Dir.cwd().openFile(io, fd_path, .{});
        defer file.close(io);
        var buffer: [8192]u8 = undefined;
        var reader = file.reader(io, &buffer);
        return .{ .bytes = try reader.interface.allocRemaining(a, limit), .stat = info };
    }
    return error.InvalidManagedPath;
}

pub fn ensureConfigDirectory(a: std.mem.Allocator, io: std.Io) !void {
    if (std.c.geteuid() != 0) return error.ElevationRequired;
    try createDirectory(a, io, config, null);
}

pub fn ensureLocalReceiptDirectory(a: std.mem.Allocator, io: std.Io) !void {
    if (std.c.geteuid() != 0) return error.ElevationRequired;
    try createDirectory(a, io, state, null);
    try createDirectory(a, io, state ++ "/pkgbuild", null);
}

pub fn ensureApplicationReceiptDirectory(a: std.mem.Allocator, io: std.Io, directory: []const u8) !void {
    if (std.c.geteuid() != 0) return error.ElevationRequired;
    const parent = state ++ "/appimages";
    if (!std.mem.eql(u8, std.fs.path.dirname(directory) orelse "", parent)) return error.InvalidManagedDirectory;
    const name = std.fs.path.basename(directory);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidManagedDirectory;
    try createDirectory(a, io, state, null);
    try createDirectory(a, io, parent, null);
    try createDirectory(a, io, directory, null);
}

pub fn ensureSystemAppImageDirectory(a: std.mem.Allocator, io: std.Io) !void {
    if (std.c.geteuid() != 0) return error.ElevationRequired;
    try createDirectory(a, io, "/opt/shelly", null);
    try createDirectory(a, io, "/opt/shelly/appimages", null);
}

/// This directory contains executable snapshots, not builder-owned recipes.
pub fn ensureRuntimeDirectory(a: std.mem.Allocator, io: std.Io) !void {
    if (std.c.geteuid() != 0) return error.ElevationRequired;
    try createDirectory(a, io, cache, null);
    try createDirectory(a, io, runtime_cache, null);
}

/// Check actual access after dropping credentials (including ACLs and
/// ancestor traversal), rather than guessing from the final inode's mode.
pub fn verifyWritableDirectory(a: std.mem.Allocator, io: std.Io, environ: std.process.Environ, path: []const u8) !void {
    accounts.caller_io.run(a, io, environ, &.{ "/usr/bin/test", "-d", path, "-a", "-r", path, "-a", "-w", path, "-a", "-x", path }, null, home) catch |err| {
        std.log.err("Managed build account cannot read, write and traverse {s}: {s}", .{ path, @errorName(err) });
        return error.ManagedBuildDirectoryNotWritable;
    };
}

pub fn verifyExecutable(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const user = (try accounts.byName(a, "nobody")) orelse return error.BuildUserUnavailable;
    defer user.deinit(a);
    if (user.uid == 0 or user.gid == 0) return error.BuildUserUnavailable;
    const uid = try std.fmt.allocPrint(a, "--reuid={d}", .{user.uid});
    defer a.free(uid);
    const gid = try std.fmt.allocPrint(a, "--regid={d}", .{user.gid});
    defer a.free(gid);
    const result = try std.process.run(a, io, .{
        .argv = &.{ "/usr/bin/setpriv", uid, gid, "--clear-groups", "--no-new-privs", "--", "/usr/bin/test", "-r", path, "-a", "-x", path, "-a", "!", "-w", path },
        .cwd = .{ .path = cache },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.log.err("Managed build account cannot safely execute protected snapshot {s}", .{path});
        return error.ManagedExecutableAccessFailed;
    }
}

pub const Environment = struct {
    map: std.process.Environ.Map,
    environ: std.process.Environ,

    pub fn init(a: std.mem.Allocator, io: std.Io, original: std.process.Environ) !Environment {
        if (std.c.geteuid() != 0) return error.ElevationRequired;
        const user = (try accounts.byName(a, "nobody")) orelse return error.BuildUserUnavailable;
        defer user.deinit(a);
        if (user.uid == 0 or user.gid == 0) return error.BuildUserUnavailable;
        try createDirectory(a, io, cache, null);
        try createDirectory(a, io, state, null);
        try createDirectory(a, io, home, user);
        try createDirectory(a, io, aur_cache, user);
        try createDirectory(a, io, local_cache, null);
        var map = std.process.Environ.Map.init(a);
        errdefer map.deinit();
        // Keep only network/locale settings, not the root user's shell, Git,
        // GPG, compiler or XDG configuration.
        for ([_][]const u8{ "LANG", "LC_ALL", "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY" }) |key| {
            if (original.getPosix(key)) |value| try map.put(key, value);
        }
        try map.put("PATH", "/usr/bin:/bin");
        try map.put("HOME", home);
        try map.put("SUDO_USER", user.username);
        try map.put("XDG_CONFIG_HOME", home ++ "/.config");
        try map.put("XDG_DATA_HOME", home ++ "/.local/share");
        try map.put("XDG_CACHE_HOME", home ++ "/.cache");
        try map.put("XDG_STATE_HOME", home ++ "/.local/state");
        try map.put("XDG_BIN_HOME", home ++ "/.local/bin");
        const environ: std.process.Environ = .{ .block = try map.createPosixBlock(a, .{}) };
        errdefer environ.block.deinit(a);
        try verifyWritableDirectory(a, io, environ, home);
        try verifyWritableDirectory(a, io, environ, aur_cache);
        return .{ .map = map, .environ = environ };
    }

    pub fn deinit(self: *Environment, a: std.mem.Allocator) void {
        self.environ.block.deinit(a);
        self.map.deinit();
    }
};

pub fn managedHome(environ: std.process.Environ, user: accounts.Account) ?[]const u8 {
    if (std.mem.eql(u8, user.username, "nobody") and
        std.mem.eql(u8, environ.getPosix("HOME") orelse "", home)) return home;
    return null;
}

test "managed reads refuse symlinks and path traversal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, "inputs");
    try temporary.dir.writeFile(io, .{ .sub_path = "inputs/recipe", .data = "recipe" });
    try temporary.dir.symLink(io, "inputs", "alias", .{ .is_directory = true });
    try temporary.dir.symLink(io, "recipe", "inputs/link", .{});
    const result = try readRegular(a, io, temporary.dir, "inputs/recipe", .limited(1024));
    defer a.free(result.bytes);
    try std.testing.expectEqualStrings("recipe", result.bytes);
    try std.testing.expectError(error.InvalidManagedFileType, readRegular(a, io, temporary.dir, "inputs/link", .limited(1024)));
    try std.testing.expectError(error.InvalidManagedPath, readRegular(a, io, temporary.dir, "../recipe", .limited(1024)));
    if (readRegular(a, io, temporary.dir, "alias/recipe", .limited(1024))) |bad| {
        a.free(bad.bytes);
        return error.TestUnexpectedResult;
    } else |_| {}
}
