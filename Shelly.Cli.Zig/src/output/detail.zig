const std = @import("std");

const format = @import("format.zig");
const structured = @import("structured.zig");
const relationship = @import("relationship.zig");
const runtime = @import("../runtime/context.zig");

const StandardPackage = @import("../commands/search.zig").StandardPackage;
const AurPackage = @import("../commands/search.zig").AurPackage;
const Value = structured.Value;

fn relations(a: std.mem.Allocator, values: []const []const u8, optional: bool, installed: []const bool) !Value {
    var rows = std.json.Array.init(a);
    for (values, 0..) |raw, i| {
        const item = relationship.parse(raw, optional);
        if (optional) {
            try rows.append(try structured.value(a, .{
                .name = item.name,
                .operator = item.operator,
                .version = item.version,
                .description = item.description,
                .installed = if (i < installed.len) @as(?bool, installed[i]) else null,
            }));
        } else {
            try rows.append(try structured.value(a, .{ .name = item.name, .operator = item.operator, .version = item.version }));
        }
    }
    return .{ .array = rows };
}

fn installReason(raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "Explicit")) return "explicit";
    if (std.ascii.eqlIgnoreCase(raw, "Dependency")) return "dependency";
    if (std.ascii.eqlIgnoreCase(raw, "Unknown")) return "unknown";
    if (std.ascii.eqlIgnoreCase(raw, "Not Installed")) return "not_installed";
    return raw;
}

// Public package metadata and terminal details share these typed records;
// legacy/UI protocol writers remain separate and retain their original fields.
fn isoDate(a: std.mem.Allocator, seconds: i64) ![]const u8 {
    var buffer: [32]u8 = undefined;
    return a.dupe(u8, try format.formatIsoDateTime(&buffer, seconds));
}

pub fn standardValue(a: std.mem.Allocator, package: StandardPackage) !Value {
    return structured.value(a, .{
        .name = package.name,
        .package_base = package.package_base,
        .version = package.version,
        .size = package.size,
        .description = package.description,
        .url = package.url,
        .repository = package.repository,
        .replaces = try relations(a, package.replaces, false, &.{}),
        .licenses = package.licenses,
        .groups = package.groups,
        .provides = try relations(a, package.provides, false, &.{}),
        .depends = try relations(a, package.depends, false, &.{}),
        .optional_depends = try relations(a, package.optional_depends, true, package.optional_depends_installed),
        .conflicts = try relations(a, package.conflicts, false, &.{}),
        .package_file = null,
        .install_reason = installReason(package.install_reason),
        .installed = package.installed,
        .installed_from = package.installed_from,
        .installed_from_inferred = package.installed_from_inferred,
        .available_from = package.available_from,
        .install_date = if (package.install_date) |ts| try isoDate(a, ts) else null,
        .build_date = try isoDate(a, package.build_date),
        .download_size = package.download_size,
        .installed_size = package.installed_size,
        .required_by = package.required_by,
        .optional_for = package.optional_for,
    });
}

pub fn aurValue(a: std.mem.Allocator, package: AurPackage) !Value {
    return structured.value(a, .{
        .id = package.id,
        .name = package.name,
        .package_base_id = package.package_base_id,
        .package_base = package.package_base,
        .aur_base = package.aur_base,
        .version = package.version,
        .description = package.description,
        .url = package.url,
        .num_votes = package.num_votes,
        .popularity = package.popularity,
        .out_of_date = package.out_of_date,
        .maintainer = package.maintainer,
        .first_submitted = package.first_submitted,
        .last_modified = package.last_modified,
        .url_path = package.url_path,
        .depends = try relations(a, package.depends orelse &.{}, false, &.{}),
        .make_depends = try relations(a, package.make_depends orelse &.{}, false, &.{}),
        .optional_depends = try relations(a, package.optional_depends orelse &.{}, true, &.{}),
        .check_depends = try relations(a, package.check_depends orelse &.{}, false, &.{}),
        .conflicts = try relations(a, package.conflicts orelse &.{}, false, &.{}),
        .provides = try relations(a, package.provides orelse &.{}, false, &.{}),
        .replaces = try relations(a, package.replaces orelse &.{}, false, &.{}),
        .groups = package.groups orelse &.{},
        .licenses = package.licenses orelse &.{},
        .keywords = package.keywords orelse &.{},
        .required_by = package.required_by orelse &.{},
        .optional_for = package.optional_for orelse &.{},
        .explicit = package.explicit,
    });
}

fn omitEmptySections(document: *Value) void {
    var i: usize = 0;
    while (i < document.object.count()) {
        const item = document.object.values()[i];
        if (item == .array and item.array.items.len == 0) {
            _ = document.object.orderedRemove(document.object.keys()[i]);
        } else i += 1;
    }
}

pub fn writePackageDetail(context: *runtime.RuntimeContext, package: StandardPackage) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var document = try standardValue(a, package);
    omitEmptySections(&document);
    // Keep configured size presentation and human dates. Public JSON keeps the
    // raw numeric sizes, without losing the underlying field structure.
    const size_display = try format.loadSizeDisplay(context);
    try document.object.put(a, "size", .{ .string = try format.formatSize(a, size_display, format.nonNegative(package.size)) });
    try document.object.put(a, "download_size", .{ .string = try format.formatSize(a, size_display, format.nonNegative(package.download_size)) });
    try document.object.put(a, "installed_size", .{ .string = try format.formatSize(a, size_display, format.nonNegative(package.installed_size)) });
    try document.object.put(a, "build_date", .{ .string = try format.formatLongDate(a, package.build_date) });
    if (package.install_date) |ts| try document.object.put(a, "install_date", .{ .string = try format.formatLongDate(a, ts) });
    try structured.writeValue(context, document, false);
}

pub fn writeAurPackageDetail(context: *runtime.RuntimeContext, package: AurPackage) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var document = try aurValue(a, package);
    omitEmptySections(&document);
    try document.object.put(a, "first_submitted", .{ .string = try format.formatLongDate(a, package.first_submitted) });
    try document.object.put(a, "last_modified", .{ .string = try format.formatLongDate(a, package.last_modified) });
    if (package.out_of_date) |ts| try document.object.put(a, "out_of_date", .{ .string = try format.formatLongDate(a, ts) });
    try structured.writeValue(context, document, false);
}

fn expectText(rendered: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, rendered, needle) != null);
}

test "typed package detail preserves JSON field types and exact constraints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo = try standardValue(a, .{
        .name = "demo",
        .version = "1.0",
        .depends = &.{"foo>=2:1.0"},
        .optional_depends = &.{"bar: extra"},
        .optional_depends_installed = &.{true},
    });
    try std.testing.expect(repo.object.get("install_date").? == .null);
    try std.testing.expectEqualStrings("2:1.0", repo.object.get("depends").?.array.items[0].object.get("version").?.string);
    try std.testing.expect(repo.object.get("optional_depends").?.array.items[0].object.get("installed").?.bool);
    var aur = try aurValue(a, .{ .name = "demo-git", .version = "r1", .optional_depends = &.{"foo"} });
    try std.testing.expect(aur.object.get("optional_depends").?.array.items[0].object.get("installed").? == .null);
    try std.testing.expectEqual(@as(usize, 0), aur.object.get("make_depends").?.array.items.len);
    omitEmptySections(&aur);
    try std.testing.expect(aur.object.get("make_depends") == null);
}

test "repository details render typed nested relationship records" {
    var tc: @import("../commands/test_support.zig").TestContext = .{};
    tc.init();
    defer tc.deinit();
    const package: StandardPackage = .{
        .name = "demo",
        .version = "1.0",
        .installed = true,
        .installed_from = "extra",
        .installed_from_inferred = true,
        .available_from = &.{.{ .repository = "core", .version = "1.0" }},
        .depends = &.{ "glibc", "libfoo>=2:1.0" },
        .optional_depends = &.{"helper: GPU support"},
        .optional_depends_installed = &.{true},
        .provides = &.{"demo=1.0"},
    };
    try writePackageDetail(&tc.context, package);
    const output = tc.stdout.written();
    for ([_][]const u8{ "installed_from", "extra", "available_from", "core", "depends", "operator", "libfoo", "2:1.0", "optional_depends", "GPU support", "true", "provides" }) |needle| try expectText(output, needle);
    try std.testing.expect(std.mem.indexOf(u8, output, "conflicts") == null);
    try std.testing.expect(std.mem.count(u8, output, "┌") >= 2);
    const document = try standardValue(tc.arena.allocator(), package);
    try std.testing.expect(document.object.get("optional_depends").?.array.items[0].object.get("installed").?.bool);
    try std.testing.expectEqualStrings("2:1.0", document.object.get("depends").?.array.items[1].object.get("version").?.string);
    try std.testing.expect(document.object.get("download_size").? == .integer);
}

test "AUR detail nests dependency categories and omits empty terminal sections" {
    var tc: @import("../commands/test_support.zig").TestContext = .{};
    tc.init();
    defer tc.deinit();
    try writeAurPackageDetail(&tc.context, .{
        .name = "demo-git",
        .version = "r1",
        .make_depends = &.{"meson"},
        .check_depends = &.{"tester>=1"},
    });
    const output = tc.stdout.written();
    for ([_][]const u8{ "demo-git", "maintainer", "null", "make_depends", "meson", "check_depends", "tester", "operator" }) |needle| try expectText(output, needle);
    try std.testing.expect(std.mem.indexOf(u8, output, "optional_depends") == null);
}
