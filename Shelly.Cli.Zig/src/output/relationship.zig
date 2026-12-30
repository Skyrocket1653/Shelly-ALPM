//! ALPM dependency expressions are metadata, not human-formatted columns.
const std = @import("std");

pub const Relationship = struct {
    name: []const u8,
    operator: ?[]const u8 = null,
    version: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

// Optional dependency descriptions are separated by ": ", never by the
// colon in an Arch version epoch (e.g. libfoo>=2:1.0).
pub fn parse(raw: []const u8, optional: bool) Relationship {
    var expression = raw;
    var description: ?[]const u8 = null;
    if (optional) {
        if (std.mem.indexOf(u8, raw, ": ")) |separator| {
            expression = raw[0..separator];
            description = raw[separator + 2 ..];
        }
    }
    const index = std.mem.indexOfAny(u8, expression, "<=>") orelse return .{ .name = expression, .description = description };
    const tail = expression[index..];
    const length: usize = if (std.mem.startsWith(u8, tail, ">=") or std.mem.startsWith(u8, tail, "<=")) 2 else 1;
    // Preserve malformed expressions instead of inventing a constraint.
    if (index == 0 or tail.len <= length or std.mem.indexOfAny(u8, tail[length..], "<=>") != null)
        return .{ .name = expression, .description = description };
    return .{ .name = expression[0..index], .operator = tail[0..length], .version = tail[length..], .description = description };
}

pub fn writeJson(json: *std.json.Stringify, value: []const u8, optional: bool, installed: ?bool) !void {
    const relation = parse(value, optional);
    try json.beginObject();
    try json.objectField("name");
    try json.write(relation.name);
    try json.objectField("operator");
    try json.write(relation.operator);
    try json.objectField("version");
    try json.write(relation.version);
    if (optional) {
        try json.objectField("description");
        try json.write(relation.description);
        try json.objectField("installed");
        try json.write(installed);
    }
    try json.endObject();
}

test "dependency metadata retains epochs, descriptions and operators" {
    const item = parse("libfoo>=2:1.0-1: optional GPU support", true);
    try std.testing.expectEqualStrings("libfoo", item.name);
    try std.testing.expectEqualStrings(">=", item.operator.?);
    try std.testing.expectEqualStrings("2:1.0-1", item.version.?);
    try std.testing.expectEqualStrings("optional GPU support", item.description.?);
    try std.testing.expect(parse("glibc", false).version == null);
    try std.testing.expectEqualStrings("foo>=", parse("foo>=", false).name);
}
