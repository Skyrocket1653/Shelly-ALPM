const std = @import("std");
const pm = @import("PackageManager");
const runtime = @import("../runtime/context.zig");
const schema = @import("system_manifest.zig");

pub const Target = struct {
    name: []const u8,
    account: ?pm.user_account.Account,

    pub fn resolve(context: *runtime.RuntimeContext, name: []const u8) !Target {
        if (schema.eql(schema.canonicalUser(name), "system")) return .{ .name = "system", .account = null };
        const account = (try pm.user_account.byName(context.allocator, name)) orelse {
            try context.stderr.print("No local account named {s}.\n", .{name});
            return error.UnknownApplicationUser;
        };
        if (account.uid == 0 or account.gid == 0 or !std.fs.path.isAbsolute(account.home) or schema.eql(account.home, "/")) {
            account.deinit(context.allocator);
            return error.InvalidApplicationUser;
        }
        return .{ .name = name, .account = account };
    }

    pub fn deinit(self: Target, a: std.mem.Allocator) void {
        if (self.account) |account| account.deinit(a);
    }

    pub fn system(self: Target) bool {
        return self.account == null;
    }

    pub fn directory(self: Target, a: std.mem.Allocator) ![]const u8 {
        if (self.account) |account| return std.fs.path.join(a, &.{ account.home, ".local/share/shelly/appimages" });
        return "/opt/shelly/appimages";
    }

    pub fn desktopDirectory(self: Target, a: std.mem.Allocator) ![]const u8 {
        if (self.account) |account| return std.fs.path.join(a, &.{ account.home, ".local/share/applications" });
        return "/usr/share/applications";
    }

    fn arguments(self: Target, a: std.mem.Allocator, command: []const []const u8) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        if (self.account) |account| {
            if (std.c.geteuid() == 0) {
                try args.appendSlice(a, &.{
                    "/usr/bin/setpriv",
                    try std.fmt.allocPrint(a, "--reuid={d}", .{account.uid}),
                    try std.fmt.allocPrint(a, "--regid={d}", .{account.gid}),
                    "--init-groups",
                    "--",
                });
            } else if (std.c.geteuid() != account.uid) return error.ElevationRequired;
            try args.appendSlice(a, &.{
                "/usr/bin/env",                                                            "-i",                                                                    "PATH=/usr/bin:/bin",                                                       "LC_ALL=C",
                try std.fmt.allocPrint(a, "HOME={s}", .{account.home}),                    try std.fmt.allocPrint(a, "USER={s}", .{account.username}),              try std.fmt.allocPrint(a, "LOGNAME={s}", .{account.username}),              try std.fmt.allocPrint(a, "XDG_DATA_HOME={s}/.local/share", .{account.home}),
                try std.fmt.allocPrint(a, "XDG_CONFIG_HOME={s}/.config", .{account.home}), try std.fmt.allocPrint(a, "XDG_CACHE_HOME={s}/.cache", .{account.home}), try std.fmt.allocPrint(a, "XDG_RUNTIME_DIR=/run/user/{d}", .{account.uid}),
            });
        } else {
            const account = (try pm.user_account.byUid(a, std.c.geteuid())) orelse return error.UnknownApplicationUser;
            defer account.deinit(a);
            try args.appendSlice(a, &.{ "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "LC_ALL=C", try std.fmt.allocPrint(a, "HOME={s}", .{account.home}) });
        }
        try args.appendSlice(a, command);
        return args.toOwnedSlice(a);
    }

    pub fn run(self: Target, context: *runtime.RuntimeContext, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(context.allocator, context.io, .{
            .argv = try self.arguments(context.allocator, argv),
            .cwd = .{ .path = "/" },
            .stdout_limit = .limited(32 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
    }

    pub fn checked(self: Target, context: *runtime.RuntimeContext, argv: []const []const u8) ![]const u8 {
        const result = try self.run(context, argv);
        defer context.allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            defer context.allocator.free(result.stdout);
            try context.stderr.print("Application operation for {s} failed: {s}\n", .{ self.name, result.stderr });
            return error.ApplicationOperationFailed;
        }
        return result.stdout;
    }

    pub fn flatpak(self: Target, context: *runtime.RuntimeContext, argv: []const []const u8) ![]const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(context.allocator, &.{ "/usr/bin/flatpak", if (self.system()) "--system" else "--user" });
        try args.appendSlice(context.allocator, argv);
        return self.checked(context, args.items);
    }

    pub fn exists(self: Target, context: *runtime.RuntimeContext, path: []const u8) !bool {
        const result = try self.run(context, &.{ "/usr/bin/test", "-e", path });
        defer context.allocator.free(result.stdout);
        defer context.allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited > 1) return error.ApplicationPathCheckFailed;
        if (result.term.exited == 0) return true;
        const link = try self.run(context, &.{ "/usr/bin/test", "-L", path });
        defer context.allocator.free(link.stdout);
        defer context.allocator.free(link.stderr);
        if (link.term != .exited or link.term.exited > 1) return error.ApplicationPathCheckFailed;
        return link.term.exited == 0;
    }
};
