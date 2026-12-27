//! Explicit, package-scoped requests. Never interpret a missing value as "all".
const std = @import("std");
const parser = @import("../cli/parser.zig");
const runtime = @import("../runtime/context.zig");

pub const Kind = enum {
    rebuild, clean_build, redownload, reinstall,

    pub fn option(self: Kind) []const u8 {
        return switch (self) {
            .rebuild => "--rebuild",
            .clean_build => "--clean-build",
            .redownload => "--redownload",
            .reinstall => "--reinstall",
        };
    }
};

pub const Request = struct { kind: Kind, name: []const u8 };

pub fn requests(a: std.mem.Allocator, invocation: *const parser.Invocation) ![]const Request {
    var result: std.ArrayList(Request) = .empty;
    for ([_]Kind{ .rebuild, .clean_build, .redownload, .reinstall }) |kind| {
        for (invocation.options) |option| {
            if (!std.mem.eql(u8, option.name, kind.option())) continue;
            var parts = std.mem.splitScalar(u8, option.value orelse return error.MissingForceTarget, '|');
            while (parts.next()) |part| {
                const name = std.mem.trim(u8, part, " \t\r\n");
                if (name.len == 0) return error.MissingForceTarget;
                for (result.items) |existing| {
                    if (existing.kind == kind and std.mem.eql(u8, existing.name, name)) break;
                } else try result.append(a, .{ .kind = kind, .name = name });
            }
        }
    }
    return result.toOwnedSlice(a);
}

pub fn matches(items: []const Request, name: []const u8, kind: Kind) bool {
    for (items) |item| if (item.kind == kind and std.mem.eql(u8, item.name, name)) return true;
    return false;
}

pub fn builds(items: []const Request, name: []const u8) bool {
    return matches(items, name, .rebuild) or matches(items, name, .clean_build) or matches(items, name, .redownload);
}

pub fn reject(context: *runtime.RuntimeContext, item: Request, reason: []const u8) anyerror {
    context.stderr.print("{s}: {s}: {s}\n", .{ item.kind.option(), item.name, reason }) catch {};
    return error.InvalidForceTarget;
}

pub fn builderFlags(a: std.mem.Allocator, base: []const []const u8, items: []const Request, name: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    try result.appendSlice(a, base);
    if (matches(items, name, .clean_build)) try result.append(a, "--clean-build");
    if (matches(items, name, .redownload)) try result.append(a, "--redownload");
    return result.toOwnedSlice(a);
}

test "force actions are explicit and independent" {
    const items = [_]Request{ .{ .kind = .redownload, .name = "demo" }, .{ .kind = .reinstall, .name = "other" } };
    try std.testing.expect(builds(&items, "demo"));
    try std.testing.expect(!matches(&items, "demo", .clean_build));
    try std.testing.expect(!builds(&items, "other"));
}

/// Resolve a native explicit force target against the installed package DB.
pub fn nativeVersion(context: *runtime.RuntimeContext, item: Request, foreign_required: bool) ![]const u8 {
    const pm = @import("PackageManager");
    const a = context.allocator;
    const manager = try pm.Manager.init(a, context.environ, .{ .config_path = context.config_path, .use_root = false });
    defer manager.deinit();
    var held = try manager.get_held_packages();
    defer held.deinit(a);
    var ignored = try manager.get_ignored_packages();
    defer ignored.deinit(a);
    for (held.items) |name| if (std.mem.eql(u8, name, item.name)) return reject(context, item, "held package");
    for (ignored.items) |name| if (std.mem.eql(u8, name, item.name)) return reject(context, item, "ignored package");
    const name = try a.dupeSentinel(u8, item.name, 0);
    defer a.free(name);
    var installed = (try manager.get_single_installed_package(name)) orelse {
        return reject(context, item, "package is not installed");
    };
    defer installed.deinit(a);
    const foreign = try manager.get_foreign_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(a, foreign);
    const is_foreign = for (foreign) |pkg| {
        if (std.mem.eql(u8, pkg.name() orelse "", item.name)) break true;
    } else false;
    if (is_foreign != foreign_required) {
        return reject(context, item, "package is not installed from the requested backend");
    }
    return a.dupe(u8, installed.version_value);
}
