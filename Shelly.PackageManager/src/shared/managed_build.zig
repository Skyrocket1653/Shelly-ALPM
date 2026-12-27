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
        return .{ .map = map, .environ = .{ .block = try map.createPosixBlock(a, .{}) } };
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
