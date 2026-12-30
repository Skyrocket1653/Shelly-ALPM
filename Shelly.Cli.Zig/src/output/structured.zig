//! Shared value-oriented output for CLI reports. Convert typed Zig data directly
//! to the standard JSON value tree; rendering does not serialize and reparse it.
const std = @import("std");
const table = @import("table.zig");
const layout = @import("layout.zig");
const runtime = @import("../runtime/context.zig");

pub const Value = std.json.Value;

/// The arena owns the containers and generated scalar text. Borrowed strings
/// must remain valid until the report has been written.
pub fn value(a: std.mem.Allocator, data: anytype) anyerror!Value {
    const T = @TypeOf(data);
    if (T == Value) return data;
    return switch (@typeInfo(T)) {
        .null => .null,
        .bool => .{ .bool = data },
        .int, .comptime_int => if (std.math.cast(i64, data)) |n|
            .{ .integer = n }
        else
            .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{data}) },
        .float, .comptime_float => .{ .float = @floatCast(data) },
        .@"enum", .enum_literal => .{ .string = @tagName(data) },
        .optional => if (data) |item| try value(a, item) else .null,
        .pointer => |ptr| switch (ptr.size) {
            .one => try value(a, data.*),
            .slice => if (ptr.child == u8) .{ .string = data } else try list(a, data),
            else => @compileError("structured output requires sized pointers"),
        },
        .array => |arr| if (arr.child == u8)
            .{ .string = try a.dupe(u8, &data) }
        else
            try list(a, &data),
        .@"struct" => |info| blk: {
            if (info.is_tuple) {
                var items = std.json.Array.init(a);
                inline for (info.field_names) |name| try items.append(try value(a, @field(data, name)));
                break :blk .{ .array = items };
            }
            var object: std.json.ObjectMap = .empty;
            inline for (info.field_names) |name| try object.put(a, name, try value(a, @field(data, name)));
            break :blk .{ .object = object };
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) @compileError("structured output requires tagged unions");
            var object: std.json.ObjectMap = .empty;
            switch (data) {
                inline else => |item, tag| try object.put(a, @tagName(tag), try value(a, item)),
            }
            break :blk .{ .object = object };
        },
        .void => .null,
        else => @compileError("unsupported structured output type: " ++ @typeName(T)),
    };
}

fn list(a: std.mem.Allocator, values: anytype) anyerror!Value {
    var items = std.json.Array.init(a);
    for (values) |item| try items.append(try value(a, item));
    return .{ .array = items };
}

pub fn write(context: *runtime.RuntimeContext, data: anytype, json: bool) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const document = try value(arena.allocator(), data);
    try writeValue(context, document, json);
}

pub fn writeValue(context: *runtime.RuntimeContext, document: Value, json: bool) !void {
    if (json) {
        var writer: std.json.Stringify = .{ .writer = context.stdout };
        try writer.write(document);
        try context.stdout.writeByte('\n');
    } else {
        try layout.write(context.allocator, context.stdout, document, table.configuredOptions(context));
    }
}

test "typed report retains native types including null and nested lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const records = [_]struct { name: []const u8, installed: bool }{.{ .name = "demo", .installed = true }};
    const document = try value(a, .{
        .count = @as(usize, 1),
        .missing = @as(?u8, null),
        .large = std.math.maxInt(u64),
        .items = &records,
    });
    try std.testing.expectEqual(@as(i64, 1), document.object.get("count").?.integer);
    try std.testing.expect(document.object.get("missing").? == .null);
    try std.testing.expect(document.object.get("items").?.array.items[0].object.get("installed").?.bool);
    try std.testing.expectEqualStrings("18446744073709551615", document.object.get("large").?.number_string);
    const encoded = try std.json.Stringify.valueAlloc(a, document, .{});
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"installed\":true") != null);
}

test "typed report supports enums tuples and tagged unions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const State = enum { current, missing };
    const Variant = union(enum) { number: u16, text: []const u8 };
    const data = try value(a, .{
        .state = State.current,
        .tuple = .{ @as(u8, 7), true },
        .variant = Variant{ .number = 123 },
        .child = Value{ .bool = false },
    });
    try std.testing.expectEqualStrings("current", data.object.get("state").?.string);
    try std.testing.expect(data.object.get("tuple").?.array.items[1].bool);
    try std.testing.expectEqual(@as(i64, 123), data.object.get("variant").?.object.get("number").?.integer);
    try std.testing.expect(!data.object.get("child").?.bool);
}
