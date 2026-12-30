//! Recursive layout of records and lists. Measure each node once, then allocate
//! the available width top-down before drawing children. A drawn child is a
//! block, never a string to be word-wrapped by its parent.
const std = @import("std");
const table = @import("table.zig");
const colors = @import("colors.zig");
const Value = std.json.Value;
const Fragment = table.Fragment;

const Node = struct {
    natural_width: usize,
    content: union(enum) { scalar: []const u8, grid: Grid },
};

const Grid = struct {
    widths: []const usize,
    rows: []const []const Node,
    has_header: bool,
};

pub fn write(a: std.mem.Allocator, writer: *std.Io.Writer, value: Value, options: table.Options) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const node = try build(scratch, value, 0);
    const width = @max(@as(usize, 1), options.max_width orelse node.natural_width);
    try draw(scratch, writer, node, width, options);
}

fn scalar(a: std.mem.Allocator, text: []const u8) !Node {
    // Metadata can contain terminal control codes; only our renderer emits ANSI.
    var clean: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) {
            try clean.appendSlice(a, "\\x");
            const hex = "0123456789abcdef";
            try clean.append(a, hex[c >> 4]);
            try clean.append(a, hex[c & 15]);
        } else try clean.append(a, c);
    }
    const value = try clean.toOwnedSlice(a);
    return .{ .natural_width = @max(@as(usize, 1), table.longestLineWidth(value)), .content = .{ .scalar = value } };
}

fn grid(a: std.mem.Allocator, rows: []const []const Node, has_header: bool) !Node {
    const widths = try a.alloc(usize, rows[0].len);
    @memset(widths, 1);
    for (rows) |row| for (row, widths) |cell, *width| {
        width.* = @max(width.*, cell.natural_width);
    };
    return .{
        .natural_width = table.boxedWidth(widths),
        .content = .{ .grid = .{ .widths = widths, .rows = rows, .has_header = has_header } },
    };
}

fn build(a: std.mem.Allocator, value: Value, depth: usize) anyerror!Node {
    // Preserve all data in a compact scalar at extreme depths. This bounds
    // layout recursion without silently omitting fields from a report.
    if (depth >= 32) return scalar(a, try std.json.Stringify.valueAlloc(a, value, .{}));
    switch (value) {
        .object => |object| {
            if (object.count() == 0) return scalar(a, "{}");
            const rows = try a.alloc([]const Node, object.count());
            for (object.keys(), object.values(), rows) |key, item, *row| {
                const cells = try a.alloc(Node, 2);
                cells[0] = try scalar(a, key);
                cells[1] = try build(a, item, depth + 1);
                row.* = cells;
            }
            return grid(a, rows, false);
        },
        .array => |array| {
            const items = array.items;
            if (items.len == 0) return scalar(a, "[]");
            var all_records = true;
            var keys: std.json.ObjectMap = .empty;
            for (items) |item| {
                if (item != .object or item.object.count() == 0) {
                    all_records = false;
                    break;
                }
                for (item.object.keys()) |key| if (!keys.contains(key)) {
                    try keys.put(a, key, .null);
                };
            }
            const rows = try a.alloc([]const Node, items.len + 1);
            if (all_records) {
                // Column order follows the first occurrence of each key. Missing
                // fields remain null; heterogeneous objects never lose a field.
                const header = try a.alloc(Node, keys.count());
                for (keys.keys(), header) |key, *cell| cell.* = try scalar(a, key);
                rows[0] = header;
                for (items, rows[1..]) |item, *row| {
                    const cells = try a.alloc(Node, keys.count());
                    for (keys.keys(), cells) |key, *cell|
                        cell.* = try build(a, item.object.get(key) orelse .null, depth + 1);
                    row.* = cells;
                }
            } else {
                rows[0] = try a.dupe(Node, &.{ try scalar(a, "#"), try scalar(a, "value") });
                for (items, rows[1..], 0..) |item, *row, index| {
                    row.* = try a.dupe(Node, &.{
                        try scalar(a, try std.fmt.allocPrint(a, "{d}", .{index})),
                        try build(a, item, depth + 1),
                    });
                }
            }
            return grid(a, rows, true);
        },
        .string, .number_string => |text| return scalar(a, text),
        else => return scalar(a, try std.json.Stringify.valueAlloc(a, value, .{})),
    }
}

fn draw(a: std.mem.Allocator, writer: *std.Io.Writer, node: Node, width: usize, options: table.Options) anyerror!void {
    switch (node.content) {
        .scalar => |text| {
            for (try scalarFragments(a, text, width)) |fragment| {
                try table.writeCellText(writer, fragment.text);
                try writer.writeByte('\n');
            }
        },
        .grid => |data| try drawGrid(a, writer, data, width, options),
    }
}

// If even a single wide glyph cannot fit, use its byte escapes instead
// of drawing outside the available terminal columns.
fn scalarFragments(a: std.mem.Allocator, text: []const u8, width: usize) ![]const Fragment {
    const lines = try table.wrapCell(a, text, width);
    if (width > 1) return lines;
    var result: std.ArrayList(Fragment) = .empty;
    for (lines) |line| {
        if (line.width <= width) {
            try result.append(a, line);
        } else {
            for (line.text) |byte| {
                const escaped = try std.fmt.allocPrint(a, "\\x{x:0>2}", .{byte});
                try result.appendSlice(a, try table.wrapCell(a, escaped, width));
            }
        }
    }
    return result.toOwnedSlice(a);
}

fn fragments(a: std.mem.Allocator, node: Node, width: usize, options: table.Options) anyerror![]const Fragment {
    switch (node.content) {
        .scalar => |text| return scalarFragments(a, text, width),
        .grid => {
            var buffer = std.Io.Writer.Allocating.init(a);
            try draw(a, &buffer.writer, node, width, options);
            const bytes = buffer.written();
            // The final newline terminates the block, not an extra cell row.
            const block = if (bytes.len != 0 and bytes[bytes.len - 1] == '\n') bytes[0 .. bytes.len - 1] else bytes;
            var parts = std.mem.splitScalar(u8, block, '\n');
            var result: std.ArrayList(Fragment) = .empty;
            while (parts.next()) |line|
                try result.append(a, .{ .text = line, .width = table.displayWidth(line) });
            return result.toOwnedSlice(a);
        },
    }
}

fn drawGrid(a: std.mem.Allocator, writer: *std.Io.Writer, data: Grid, width: usize, options: table.Options) anyerror!void {
    const style = options.style;
    if (table.boxedWidth(data.widths) > width and !table.canRenderBox(data.widths.len, width))
        return drawStacked(a, writer, data, width, options);
    const widths = try a.dupe(usize, data.widths);
    if (table.boxedWidth(widths) > width) try table.allocateWidths(a, widths, width);

    if (style != .plain)
        try table.border(writer, if (style == .rounded) "╭" else "┌", "┬", if (style == .rounded) "╮" else "┐", widths, style);
    for (data.rows, 0..) |row, i| {
        if (style != .plain and i != 0 and (style != .compact or (data.has_header and i == 1)))
            try table.border(writer, "├", "┼", "┤", widths, style);
        const cells = try a.alloc([]const Fragment, widths.len);
        var height: usize = 1;
        for (row, widths, cells) |cell, cell_width, *lines| {
            lines.* = try fragments(a, cell, cell_width, options);
            height = @max(height, lines.len);
        }
        // Render whole child blocks with top alignment; do not strip or wrap
        // their padding and box-drawing characters.
        for (0..height) |line_index| {
            if (style != .plain) try writer.writeAll(if (style == .ascii) "|" else "│");
            for (cells, widths, 0..) |lines, cell_width, index| {
                const line: Fragment = if (line_index < lines.len) lines[line_index] else .{ .text = "", .width = 0 };
                const highlight = options.color_headers and ((data.has_header and i == 0) or (!data.has_header and index == 0));
                try writer.writeByte(' ');
                if (highlight) try writer.writeAll(colors.colorCode(.warning));
                try table.writeCellText(writer, line.text);
                if (highlight) try writer.writeAll(colors.reset);
                try writer.splatByteAll(' ', (cell_width -| line.width) + 1);
                try writer.writeAll(if (style == .plain) " " else if (style == .ascii) "|" else "│");
            }
            try writer.writeByte('\n');
        }
    }
    if (style != .plain)
        try table.border(writer, if (style == .rounded) "╰" else "└", "┴", if (style == .rounded) "╯" else "┘", widths, style);
}

fn drawStacked(a: std.mem.Allocator, writer: *std.Io.Writer, data: Grid, width: usize, options: table.Options) anyerror!void {
    // A narrow parent may not have room for even a minimal child box.
    // Reflow it into labelled fields instead of clipping the nested borders.
    const indent: usize = if (width >= 4) 2 else 0;
    const start: usize = if (data.has_header) 1 else 0;
    for (data.rows[start..], 0..) |row, index| {
        if (index != 0) try writer.writeByte('\n');
        if (data.has_header) {
            for (data.rows[0], row) |label, cell|
                try drawField(a, writer, label, cell, width, indent, options);
        } else {
            try drawField(a, writer, row[0], row[1], width, indent, options);
        }
    }
}

fn drawField(a: std.mem.Allocator, writer: *std.Io.Writer, label: Node, cell: Node, width: usize, indent: usize, options: table.Options) anyerror!void {
    try draw(a, writer, label, width, options);
    for (try fragments(a, cell, width - indent, options)) |line| {
        try writer.splatByteAll(' ', indent);
        try table.writeCellText(writer, line.text);
        try writer.writeByte('\n');
    }
}

test "expanded records retain nested tables and primitive types" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, a,
        \\{"name":"demo","depends":[{"name":"lib","operator":">=","version":"2:1.0"},{"name":"helper","installed":true}],"empty":[]}
    , .{});
    defer parsed.deinit();
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    try write(a, &output.writer, parsed.value, .{});
    for ([_][]const u8{ "depends", "operator", "2:1.0", "installed", "true", "null", "[]" }) |text|
        try std.testing.expect(std.mem.indexOf(u8, output.written(), text) != null);
    try std.testing.expect(std.mem.count(u8, output.written(), "┌") >= 2);
}

test "nested layout respects shrinking width and preserves child alignment" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, a,
        \\{"outer":{"rows":[{"name":"软件","description":"very long description","permissions":["network","ipc"]}]}}
    , .{});
    defer parsed.deinit();
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    for ([_]usize{ 1, 2, 8, 20, 40, 80 }) |width| {
        for ([_]table.Style{ .grid, .rounded, .compact, .ascii, .plain }) |style| {
            output.clearRetainingCapacity();
            try write(a, &output.writer, parsed.value, .{ .max_width = width, .style = style });
            var lines = std.mem.splitScalar(u8, output.written(), '\n');
            while (lines.next()) |line| try std.testing.expect(table.displayWidth(line) <= width);
        }
    }
}

test "structured output escapes untrusted terminal control sequences" {
    const a = std.testing.allocator;
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    try write(a, &output.writer, .{ .string = "unsafe\x1b[2J" }, .{});
    try std.testing.expectEqualStrings("unsafe\\x1b[2J\n", output.written());
}
