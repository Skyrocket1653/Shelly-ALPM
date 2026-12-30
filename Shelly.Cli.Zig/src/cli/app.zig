const std = @import("std");
const diagnostics = @import("diagnostics");
const builtin = @import("builtin");
const help = @import("help.zig");
const parser = @import("parser.zig");

const spec = @import("spec.zig");
const runtime = @import("../runtime/context.zig");
const PackageManager = @import("PackageManager");

pub const sandbox_wrapper_argument = PackageManager.builder.sandbox.wrapper_argument;

pub fn run(context: *runtime.RuntimeContext, arguments: []const []const u8) !u8 {
    const manifest = try spec.Manifest.load(context.allocator);
    const public = try @import("source_first.zig").load(context.allocator, &manifest);
    const outcome = try parser.parse(context.allocator, &public, arguments);
    return switch (outcome) {
        .help => |command| renderHelp(context, &public, command),
        .version => |globals| printVersion(context, &public, globals.json),
        .dispatch => |invocation| blk: {
            if (std.mem.eql(u8, invocation.command.path, "shelly version"))
                break :blk printVersion(context, &public, invocation.globals.json);
            const translated = try @import("source_first.zig").translate(context.allocator, &manifest, invocation);
            break :blk dispatchPublic(context, &translated, invocation.command.path);
        },
        .failure => |failure| blk: {
            // Keep explicit legacy operation names for existing UI/automation
            // clients; never activate implicit search or shortcode expansion.
            if (explicitLegacyAction(&manifest, &public, arguments)) {
                const old = try parser.parse(context.allocator, &manifest, arguments);
                if (old == .dispatch and old.dispatch.command != manifest.root()) {
                    const relative = old.dispatch.command.parentPath orelse "";
                    if (!std.mem.eql(u8, relative, manifest.binary))
                        break :blk context.dispatch(&old.dispatch);
                }
                if (old == .help) break :blk renderHelp(context, &manifest, old.help);
            }
            break :blk renderFailure(context, &public, failure);
        },
    };
}

fn explicitLegacyAction(manifest: *const spec.Manifest, public: *const spec.Manifest, args: []const []const u8) bool {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const token = args[index];
        if (std.mem.eql(u8, token, "--")) return false;
        if (!std.mem.startsWith(u8, token, "-")) {
            // A public command's parse failure must never fall back to the
            // more permissive legacy grammar (including shared config/keyring).
            return public.findChild(public.root(), token) == null and manifest.findChild(manifest.root(), token) != null;
        }
        const split = std.mem.indexOfScalar(u8, token, '=');
        const name = if (split) |position| token[0..position] else token;
        const option = manifest.findOption(manifest.root(), name) orelse return false;
        if (split == null) {
            if (std.mem.eql(u8, option.type, "string")) {
                index += 1;
            } else if (std.mem.eql(u8, option.type, "bool") and index + 1 < args.len) {
                if (std.ascii.eqlIgnoreCase(args[index + 1], "true") or std.ascii.eqlIgnoreCase(args[index + 1], "false")) index += 1;
            }
        }
    }
    return false;
}

/// Keep the GUI's framed JSON ABI unchanged; normalize public query output only.
fn dispatchPublic(context: *runtime.RuntimeContext, invocation: *const parser.Invocation, path: []const u8) !u8 {
    const previous_public = context.public_json;
    context.public_json = invocation.globals.json and !invocation.globals.ui_mode;
    defer context.public_json = previous_public;
    var running_list = false;
    if (std.mem.eql(u8, path, "shelly flatpak run")) {
        for (invocation.options) |option| {
            if (std.mem.eql(u8, option.name, "--list") and !std.mem.eql(u8, option.value orelse "true", "false")) running_list = true;
        }
    }
    if (!context.public_json or
        (std.mem.indexOf(u8, path, " query ") == null and
            !std.mem.endsWith(u8, path, " search") and !std.mem.endsWith(u8, path, " info") and
            !std.mem.endsWith(u8, path, " update list") and
            !std.mem.eql(u8, path, "shelly news") and
            !std.mem.eql(u8, path, "shelly repo-db list") and !running_list))
        return context.dispatch(invocation);

    var buffer = std.Io.Writer.Allocating.init(context.allocator);
    defer buffer.deinit();
    const previous = context.stdout;
    context.stdout = &buffer.writer;
    defer context.stdout = previous;
    const code = try context.dispatch(invocation);
    const raw = buffer.writer.buffered();
    if (code != 0) {
        if (std.mem.trim(u8, raw, " \t\r\n").len != 0) try context.stderr.writeAll(raw);
        return code;
    }
    // Elevated children may write the response directly to inherited stdout.
    // The declarative update path already emits its own structured document.
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0 and std.mem.startsWith(u8, path, "shelly dec ")) return code;
    var parsed = std.json.parseFromSlice(std.json.Value, context.allocator, raw, .{}) catch {
        try context.stderr.writeAll("Could not produce a valid JSON response.\n");
        if (raw.len != 0) try context.stderr.writeAll(raw);
        return 1;
    };
    defer parsed.deinit();
    var long = false;
    var raw_output = false;
    for (invocation.options) |option| {
        if (std.mem.eql(u8, option.value orelse "true", "false")) continue;
        if (std.mem.eql(u8, option.name, "--long")) long = true;
        if (std.mem.eql(u8, option.name, "--raw")) raw_output = true;
    }
    var json: std.json.Stringify = .{ .writer = previous, .options = .{ .whitespace = if (long and !raw_output) .indent_2 else .minified } };
    if (std.mem.eql(u8, path, "shelly all update list") and parsed.value == .object) {
        try json.beginObject();
        var it = parsed.value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            try json.objectField(if (std.mem.eql(u8, key, "Packages")) "repo" else if (std.mem.eql(u8, key, "AppImage")) "appimage" else if (std.mem.eql(u8, key, "Aur")) "aur" else if (std.mem.eql(u8, key, "Flatpak")) "flatpak" else key);
            try writeSnakeJson(context.allocator, &json, entry.value_ptr.*);
        }
        try json.endObject();
    } else {
        try writeSnakeJson(context.allocator, &json, parsed.value);
    }
    try previous.writeByte('\n');
    return code;
}

fn writeSnakeJson(allocator: std.mem.Allocator, json: *std.json.Stringify, value: std.json.Value) anyerror!void {
    switch (value) {
        .object => |object| {
            try json.beginObject();
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                var name: std.ArrayList(u8) = .empty;
                defer name.deinit(allocator);
                for (key, 0..) |c, index| {
                    if (index > 0 and std.ascii.isUpper(c) and
                        (std.ascii.isLower(key[index - 1]) or
                            (index + 1 < key.len and std.ascii.isLower(key[index + 1]))))
                        try name.append(allocator, '_');
                    try name.append(allocator, std.ascii.toLower(c));
                }
                const normalized = if (std.mem.eql(u8, key, "UpdateURl")) "update_url"
                    else if (std.mem.eql(u8, key, "OptDepends")) "optional_depends"
                    else if (std.mem.eql(u8, key, "OptDependsInstalled")) "optional_depends_installed"
                    else if (std.mem.eql(u8, key, "AppImage")) "appimage"
                    else if (std.mem.eql(u8, key, "License") and (entry.value_ptr.* == .array or entry.value_ptr.* == .null)) "licenses"
                    else name.items;
                if (std.mem.eql(u8, normalized, "optional_depends_installed") and object.get("OptDepends") != null) continue;
                try json.objectField(normalized);
                if (isRelationshipKey(normalized)) {
                    const optional = std.mem.eql(u8, normalized, "optional_depends");
                    const flags = object.get("OptDependsInstalled");
                    const values = entry.value_ptr.*;
                    if (values == .array or values == .null) {
                        try json.beginArray();
                        if (values == .array) for (values.array.items, 0..) |item, index| {
                            if (item != .string) {
                                try writeSnakeJson(allocator, json, item);
                                continue;
                            }
                            const installed: ?bool = if (optional and flags != null and flags.? == .array and index < flags.?.array.items.len and flags.?.array.items[index] == .bool) flags.?.array.items[index].bool else null;
                            try @import("../output/relationship.zig").writeJson(json, item.string, optional, installed);
                        };
                        try json.endArray();
                        continue;
                    }
                }
                if (entry.value_ptr.* == .null and isListKey(normalized)) {
                    try json.beginArray();
                    try json.endArray();
                    continue;
                }
                try writeSnakeJson(allocator, json, entry.value_ptr.*);
            }
            try json.endObject();
        },
        .array => |array| {
            try json.beginArray();
            for (array.items) |entry| try writeSnakeJson(allocator, json, entry);
            try json.endArray();
        },
        else => try json.write(value),
    }
}

fn isRelationshipKey(key: []const u8) bool {
    for ([_][]const u8{ "depends", "make_depends", "check_depends", "optional_depends", "provides", "conflicts", "replaces" }) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

fn isListKey(key: []const u8) bool {
    for ([_][]const u8{ "licenses", "groups", "keywords", "required_by", "optional_for" }) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

test "public JSON encodes constraints and optional metadata without modifying wire fields" {
    const a = std.testing.allocator;
    const input = try std.json.parseFromSlice(std.json.Value, a,
        "{\"Name\":\"demo\",\"Depends\":[\"libfoo>=2:1.0\",\"glibc\"],\"OptDepends\":[\"foo: extra\"] ,\"OptDependsInstalled\":[true],\"CheckDepends\":null}", .{});
    defer input.deinit();
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try writeSnakeJson(a, &json, input.value);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, output.written(), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    const depends = object.get("depends").?.array.items;
    try std.testing.expectEqualStrings("libfoo", depends[0].object.get("name").?.string);
    try std.testing.expectEqualStrings(">=", depends[0].object.get("operator").?.string);
    try std.testing.expectEqualStrings("2:1.0", depends[0].object.get("version").?.string);
    try std.testing.expect(depends[1].object.get("operator").? == .null);
    const opt = object.get("optional_depends").?.array.items[0].object;
    try std.testing.expectEqualStrings("extra", opt.get("description").?.string);
    try std.testing.expect(opt.get("installed").?.bool);
    try std.testing.expect(object.get("optional_depends_installed") == null);
    try std.testing.expectEqual(@as(usize, 0), object.get("check_depends").?.array.items.len);
}

fn renderHelp(
    context: *runtime.RuntimeContext,
    manifest: *const spec.Manifest,
    command: *const spec.Command,
) !u8 {
    try help.render(context.allocator, manifest, command, context.stdout);
    return 0;
}

const AutomationCapability = struct {
    name: []const u8,
    version: u32,
};

const automation_capabilities = [_]AutomationCapability{
    .{ .name = "remora.build-backend", .version = 1 },
    .{ .name = "build.review", .version = 1 },
    .{ .name = "build.resolve-dependencies", .version = 1 },
    .{ .name = "build.result", .version = 1 },
    .{ .name = "build.isolated", .version = 1 },
    .{ .name = "build.package-destination", .version = 1 },
    .{ .name = "operation.cancellation", .version = 1 },
    .{ .name = "resolve.package-base", .version = 1 },
};

fn printVersion(
    context: *runtime.RuntimeContext,
    manifest: *const spec.Manifest,
    json_output: bool,
) !u8 {
    if (!json_output) {
        try context.stdout.print("{s}\n", .{manifest.informationalVersion});
        return 0;
    }

    var json: std.json.Stringify = .{ .writer = context.stdout };
    try json.beginObject();
    try json.objectField("schemaVersion");
    try json.write(1);
    try json.objectField("name");
    try json.write(manifest.binary);
    try json.objectField("version");
    try json.write(manifest.version);
    try json.objectField("capabilities");
    try json.beginArray();
    for (automation_capabilities) |capability| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(capability.name);
        try json.objectField("version");
        try json.write(capability.version);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try context.stdout.writeByte('\n');
    return 0;
}

fn renderFailure(
    context: *runtime.RuntimeContext,
    manifest: *const spec.Manifest,
    failure: parser.Failure,
) !u8 {
    // Parser failures are diagnostics, never normal command output.
    try context.stderr.print("error: {s}\n\n", .{failure.message});
    if (failure.help_command.isBranch) {
        try help.render(context.allocator, manifest, failure.help_command, context.stderr);
    } else {
        try help.renderSourceUsage(context.allocator, failure.help_command, context.stderr);
        try context.stderr.writeByte('\n');
    }
    try context.stderr.print("For more information, try '{s} --help'.\n", .{failure.help_command.path});
    return 2;
}

/// Entry point for the re-executed Landlock sandbox wrapper. Applies the
/// policy parsed from `arguments` and replaces the process with the child
/// command. Invoked from `main` before manifest loading or argument parsing
/// so the wrapped bash body never touches the CLI grammar. Returns the exit
/// code to terminate with; on success it does not return.
pub fn runSandboxExec(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    stderr: *std.Io.Writer,
    arguments: []const []const u8,
) u8 {
    const sandbox = PackageManager.builder.sandbox;
    const parsed = sandbox.parseWrapperArguments(allocator, arguments) catch |err| {
        stderr.print("Could not start the build sandbox because its wrapper arguments are invalid. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) }) catch {};
        return 1;
    };
    defer {
        allocator.free(parsed.read_write_paths);
        allocator.free(parsed.read_only_paths);
    }

    PackageManager.builder.setNoNewPrivs() catch {
        stderr.print("Could not start the build sandbox because process privileges could not be locked.\n", .{}) catch {};
        return 1;
    };

    const read_write_paths = joinSandboxPaths(allocator, sandbox.base_read_write_paths, parsed.read_write_paths) catch {
        stderr.print("Could not start the build sandbox because Shelly ran out of memory. Close other applications and try again.\n", .{}) catch {};
        return 1;
    };
    defer allocator.free(read_write_paths);
    const read_only_paths = joinSandboxPaths(allocator, sandbox.base_read_only_paths, parsed.read_only_paths) catch {
        stderr.print("Could not start the build sandbox because Shelly ran out of memory. Close other applications and try again.\n", .{}) catch {};
        return 1;
    };
    defer allocator.free(read_only_paths);

    sandbox.applyPolicy(allocator, .{
        .read_write_paths = read_write_paths,
        .read_only_paths = read_only_paths,
        .optional_read_only_paths = sandbox.base_optional_read_only_paths,
    }) catch |err| {
        stderr.print("Could not apply the sandbox restrictions for {0f}. {1s}\n\nTechnical details: {2s}\n", .{ diagnostics.safe("the build step"), diagnostics.cause(err), @errorName(err) }) catch {};
        return 1;
    };

    return execSandboxChild(allocator, environ, stderr, parsed.child_argv);
}

fn joinSandboxPaths(
    allocator: std.mem.Allocator,
    base: []const []const u8,
    extra: []const []const u8,
) ![][]const u8 {
    const joined = try allocator.alloc([]const u8, base.len + extra.len);
    @memcpy(joined[0..base.len], base);
    @memcpy(joined[base.len..], extra);
    return joined;
}

fn execSandboxChild(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    stderr: *std.Io.Writer,
    child_argv: []const []const u8,
) u8 {
    switch (builtin.os.tag) {
        .linux => {
            const argv = buildPosixArgv(allocator, child_argv) catch {
                stderr.print("Could not start the build sandbox because Shelly ran out of memory. Close other applications and try again.\n", .{}) catch {};
                return 1;
            };
            const rc = std.os.linux.execve(argv[0].?, argv.ptr, environ.block.slice.ptr);
            stderr.print(
                "Could not start {0f} inside the build sandbox. The operating system rejected the request. Review the technical details.\n\nTechnical details: {1t}\n",
                .{ diagnostics.safe(child_argv[0]), std.os.linux.errno(rc) },
            ) catch {};
            return 127;
        },
        else => {
            stderr.print("The build sandbox is not supported on this platform. Run this build on a supported Linux system.\n", .{}) catch {};
            return 1;
        },
    }
}

fn buildPosixArgv(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) ![:null]?[*:0]const u8 {
    const argv = try allocator.alloc(?[*:0]const u8, args.len + 1);
    errdefer {
        for (argv) |entry| if (entry) |value| allocator.free(std.mem.span(value));
        allocator.free(argv);
    }
    for (args, 0..) |arg, index| {
        argv[index] = (try allocator.dupeSentinel(u8, arg, 0)).ptr;
    }
    argv[args.len] = null;
    return argv[0..args.len :null];
}

test "no arguments show help without upgrading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var observed = false;
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
        .dispatcher = .{ .user_data = &observed, .call = struct {
            fn dispatch(
                data: ?*anyopaque,
                _: *runtime.RuntimeContext,
                invocation: *const parser.Invocation,
            ) !u8 {
                const called: *bool = @ptrCast(@alignCast(data.?));
                called.* = true;
                try std.testing.expectEqualStrings("shelly upgrade all", invocation.command.path);
                return 37;
            }
        }.dispatch },
    };

    try std.testing.expectEqual(@as(u8, 0), try run(&context, &.{}));
    try std.testing.expect(!observed);
}

test "version remains human-readable unless JSON capabilities are requested" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };

    try std.testing.expectEqual(@as(u8, 0), try run(&context, &.{"version"}));
    const manifest = try spec.Manifest.load(arena.allocator());
    const expected_plain = try std.fmt.allocPrint(arena.allocator(), "{s}\n", .{manifest.informationalVersion});
    try std.testing.expectEqualStrings(expected_plain, stdout.writer.buffered());
    try std.testing.expectEqual(@as(usize, 0), stderr.writer.buffered().len);

    stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 0), try run(&context, &.{ "version", "--json" }));
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), stdout.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), object.get("schemaVersion").?.integer);
    try std.testing.expectEqualStrings("shelly", object.get("name").?.string);
    try std.testing.expectEqualStrings(manifest.version, object.get("version").?.string);
    const capabilities = object.get("capabilities").?.array.items;
    try std.testing.expectEqual(automation_capabilities.len, capabilities.len);
    try std.testing.expectEqualStrings(
        "remora.build-backend",
        capabilities[0].object.get("name").?.string,
    );
    try std.testing.expectEqual(@as(i64, 1), capabilities[0].object.get("version").?.integer);
    try std.testing.expectEqual(@as(usize, 0), stderr.writer.buffered().len);
}

test "help and parser errors bypass dispatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };

    try std.testing.expectEqual(@as(u8, 0), try run(&context, &.{ "repo", "search", "--help" }));
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "shelly repo search [OPTIONS] [PACKAGE]") != null);

    stdout.writer.end = 0;
    stderr.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 0), try run(&context, &.{ "help", "alpm", "build" }));
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "Usage: shelly alpm build [OPTIONS] [PKGBUILD]") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.writer.buffered().len);

    stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{ "alpm", "build", "--does-not-exist" }));
    try std.testing.expect(std.mem.indexOf(u8, stderr.writer.buffered(), "error: Unexpected option '--does-not-exist'") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr.writer.buffered(), "Usage: shelly alpm build [OPTIONS] [PKGBUILD]") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.writer.buffered().len);

    stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{"-Sah"}));
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "shelly search aur <query>...") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "AurManager.searchPackages") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "Implementation:") == null);

    stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{"-Iah"}));
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "shelly install aur [<packages>...]") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.writer.buffered(), "AurManager.installPackages") == null);

    stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{ "config", "get" }));
    try std.testing.expect(std.mem.indexOf(u8, stderr.writer.buffered(), "Command 'shelly config get' requires 'key'") != null);

    // Public failures cannot be rescued by the legacy recursive globals.
    for ([_][]const []const u8{
        &.{ "config", "list", "--no-confirm" },
        &.{ "--no-confirm", "config", "list" },
        &.{ "config", "--json" },
        &.{ "repo", "search", "minecraft", "--no-confirm" },
        &.{"minecraft"},
    }) |args| {
        stdout.writer.end = 0;
        stderr.writer.end = 0;
        try std.testing.expectEqual(@as(u8, 2), try run(&context, args));
        try std.testing.expect(std.mem.indexOf(u8, stderr.writer.buffered(), "Usage:") != null);
        try std.testing.expectEqual(@as(usize, 0), stdout.writer.buffered().len);
    }
}

test "combined search shortcodes are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();

    const Capture = struct { calls: usize = 0 };
    var capture: Capture = .{};
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
        .dispatcher = .{ .user_data = &capture, .call = struct {
            fn dispatch(
                data: ?*anyopaque,
                _: *runtime.RuntimeContext,
                invocation: *const parser.Invocation,
            ) !u8 {
                const observed: *Capture = @ptrCast(@alignCast(data.?));
                const expected_paths = [_][]const u8{
                    "shelly search standard",
                    "shelly search aur",
                    "shelly search flatpak",
                };
                try std.testing.expect(observed.calls < expected_paths.len);
                try std.testing.expectEqualStrings(expected_paths[observed.calls], invocation.command.path);
                try std.testing.expectEqual(@as(usize, if (observed.calls == 0) 1 else 0), invocation.options.len);
                if (observed.calls == 0)
                    try std.testing.expectEqualStrings("--available", invocation.options[0].name);
                observed.calls += 1;
                return 0;
            }
        }.dispatch },
    };

    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{ "-Ssafv", "firefox" }));
    try std.testing.expectEqual(@as(usize, 0), capture.calls);
}

test "implicit-standard input and missing package arguments are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };

    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{ "aur", "install" }));
    stdout.writer.end = 0;
    stderr.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try run(&context, &.{ "install", "pkg" }));
}
