const std = @import("std");
const diagnostics = @import("diagnostics");
const PackageManager = @import("PackageManager");
const parser = @import("../cli/parser.zig");
const log = @import("log.zig");

pub const DispatchFn = *const fn (
    user_data: ?*anyopaque,
    context: *RuntimeContext,
    invocation: *const parser.Invocation,
) anyerror!u8;

pub const Dispatcher = struct {
    user_data: ?*anyopaque = null,
    call: DispatchFn = unimplemented,
};

pub const RuntimeContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stdin: ?*std.Io.Reader = null,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    environment: ?*const std.process.Environ.Map = null,
    environ: std.process.Environ = .empty,
    config_path: ?[]const u8 = null,
    stdin_is_tty: bool = false,
    stdout_is_tty: bool = false,
    public_json: bool = false,
    dispatcher: Dispatcher = .{},
    preparation_diagnostic: ?*?PackageManager.pkgbuild.parser.Diagnostic = null,
    transaction_log: ?*log.TransactionLog = null,
    tray_refresh_requested: bool = false,
    managed_build_active: bool = false,
    child_executable: ?[]u8 = null,
    executable_snapshot: ?[]u8 = null,

    /// The coordinator owns this copy for the entire invocation. Its source
    /// is the running image, not the pathname which an upgrade might replace.
    /// Managed build users cannot always traverse the original checkout.
    // The returned path string is owned by the caller, while the snapshot
    // itself is retained by this context until all child processes finish.
    pub fn executableForChild(self: *RuntimeContext) ![]u8 {
        if (self.child_executable) |path| return self.allocator.dupe(u8, path);
        if (@import("builtin").is_test or std.c.geteuid() != 0) {
            const original = try std.process.executablePathAlloc(self.io, self.allocator);
            defer self.allocator.free(original);
            const suffix = " (deleted)";
            const path = if (std.mem.endsWith(u8, original, suffix)) original[0 .. original.len - suffix.len] else original;
            return self.allocator.dupe(u8, path);
        }
        const managed = PackageManager.user_account.managed_build;
        try managed.ensureRuntimeDirectory(self.allocator, self.io);
        const snapshot = try stageExecutable(self.allocator, self.io, managed.runtime_cache, "/proc/self/exe");
        errdefer if (self.executable_snapshot == null) {
            std.Io.Dir.cwd().deleteTree(self.io, snapshot.directory) catch {};
            self.allocator.free(snapshot.directory);
            self.allocator.free(snapshot.path);
        };
        try managed.verifyExecutable(self.allocator, self.io, snapshot.path);
        self.executable_snapshot = snapshot.directory;
        self.child_executable = snapshot.path;
        return self.allocator.dupe(u8, snapshot.path);
    }

    pub fn releaseChildExecutable(self: *RuntimeContext) void {
        if (self.executable_snapshot) |directory| {
            std.Io.Dir.cwd().deleteTree(self.io, directory) catch {};
            self.allocator.free(directory);
            self.executable_snapshot = null;
        }
        if (self.child_executable) |path| {
            self.allocator.free(path);
            self.child_executable = null;
        }
    }

    pub fn dispatch(self: *RuntimeContext, invocation: *const parser.Invocation) !u8 {
        const previous = self.config_path;
        defer self.config_path = previous;
        if (invocation.globals.config_path) |path| {
            // Keep the selection stable across elevation and subprocess cwd changes.
            const absolute = try std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator);
            defer self.allocator.free(absolute);
            self.config_path = absolute;
            return self.dispatcher.call(self.dispatcher.user_data, self, invocation);
        }
        return self.dispatcher.call(self.dispatcher.user_data, self, invocation);
    }

    pub fn childArguments(self: *const RuntimeContext, arguments: []const []const u8) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        errdefer result.deinit(self.allocator);
        var index: usize = 0;
        while (index < arguments.len) : (index += 1) {
            const argument = arguments[index];
            if (std.mem.eql(u8, argument, "--")) {
                break;
            }
            if (self.config_path != null) {
                if (std.mem.eql(u8, argument, "--config")) {
                    index += 1;
                    continue;
                }
                if (std.mem.startsWith(u8, argument, "--config=")) continue;
            }
            try result.append(self.allocator, argument);
        }
        // Preserve the leaf-local option position across elevation, before --.
        if (self.config_path) |path| try result.appendSlice(self.allocator, &.{ "--config", path });
        try result.appendSlice(self.allocator, arguments[index..]);
        return result.toOwnedSlice(self.allocator);
    }

    /// Native key operations must use the same keyring as package transactions.
    /// Returned argument strings are owned by the supplied allocator.
    pub fn keyArguments(self: *const RuntimeContext, allocator: std.mem.Allocator, arguments: []const []const u8) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        for (arguments) |argument| try result.append(allocator, try allocator.dupe(u8, argument));
        for (arguments) |argument| {
            if (std.mem.eql(u8, argument, "--user")) return result.toOwnedSlice(allocator);
        }
        try result.appendSlice(allocator, &.{ try allocator.dupe(u8, "--gpgdir"), try self.packageKeyringDirectory(allocator) });
        return result.toOwnedSlice(allocator);
    }

    pub fn packageKeyringDirectory(self: *const RuntimeContext, allocator: std.mem.Allocator) ![]const u8 {
        const Configuration = PackageManager.Manager.configuration.Configuration;
        var config = try (if (self.config_path != null) &Configuration.parseStrict else &Configuration.parse)(
            self.allocator,
            self.io,
            self.config_path orelse PackageManager.paths.config_file,
        );
        defer config.deinitialize();
        return allocator.dupe(u8, config.gpg_directory);
    }

    pub fn attachTransactionLog(
        self: *RuntimeContext,
        operation_context: *PackageManager.OperationContext,
    ) void {
        if (self.transaction_log) |transaction_log|
            _ = transaction_log.attach(operation_context) catch return;
    }
};

const ExecutableSnapshot = struct {
    directory: []u8,
    path: []u8,
};

// Create a fresh root-owned directory, private until the executable is
// completely copied. Neither its contents nor the parent may be writable
// by the build account. Explicit chmod also handles restrictive umasks.
fn stageExecutable(a: std.mem.Allocator, io: std.Io, parent: []const u8, source: []const u8) !ExecutableSnapshot {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const directory = try std.fs.path.join(a, &.{ parent, &std.fmt.bytesToHex(random, .lower) });
    errdefer a.free(directory);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, directory, .fromMode(0o700));
    errdefer cwd.deleteTree(io, directory) catch {};
    try cwd.setFilePermissions(io, directory, .fromMode(0o700), .{});
    var dir = try cwd.openDir(io, directory, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const path = try std.fs.path.join(a, &.{ directory, "shelly" });
    errdefer a.free(path);
    try std.Io.Dir.copyFile(cwd, source, dir, "shelly", io, .{ .permissions = .fromMode(0o555), .replace = false });
    try dir.setFilePermissions(io, "shelly", .fromMode(0o555), .{});
    try dir.setPermissions(io, .fromMode(0o755));
    return .{ .directory = directory, .path = path };
}

test "executable snapshot is independent of the original path and non-writable" {
    const t = std.testing;
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(t.io, .{ .sub_path = "original", .data = "binary content" });
    const parent = try temporary.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(parent);
    const original = try std.fs.path.join(t.allocator, &.{ parent, "original" });
    defer t.allocator.free(original);
    const snapshot = try stageExecutable(t.allocator, t.io, parent, original);
    defer t.allocator.free(snapshot.directory);
    defer t.allocator.free(snapshot.path);
    defer std.Io.Dir.cwd().deleteTree(t.io, snapshot.directory) catch {};
    try temporary.dir.deleteFile(t.io, "original");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, snapshot.path, t.allocator, .limited(1024));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("binary content", bytes);
    const stat = try std.Io.Dir.cwd().statFile(t.io, snapshot.path, .{});
    try t.expectEqual(@as(u32, 0o555), @as(u32, @intCast(stat.permissions.toMode())) & 0o777);
}

pub fn unimplemented(
    _: ?*anyopaque,
    context: *RuntimeContext,
    invocation: *const parser.Invocation,
) !u8 {
    try context.stderr.print(
        "Command '{0f}' is not implemented in this Shelly version. See 'shelly --help' for supported commands.\n",
        .{diagnostics.safe(invocation.command.path)},
    );
    return 1;
}

test "config selection reaches dispatch and reconstructed children without leaking into later commands" {
    const t = std.testing;
    const app = @import("../cli/app.zig");
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(t.io, .{ .sub_path = "custom.conf", .data = "[options]\n" });
    const path = try temporary.dir.realPathFileAlloc(t.io, "custom.conf", t.allocator);
    defer t.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const Capture = struct {
        expected: ?[]const u8,
        calls: usize = 0,
        fn dispatch(data: ?*anyopaque, context: *RuntimeContext, _: *const parser.Invocation) !u8 {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.calls += 1;
            if (self.expected) |expected| {
                try t.expectEqualStrings(expected, context.config_path.?);
                const args = try context.childArguments(&.{ "install", "standard", "--config=old", "--", "--config=package" });
                defer context.allocator.free(args);
                try t.expectEqualStrings("--config", args[2]);
                try t.expectEqualStrings(expected, args[3]);
                try t.expectEqualStrings("--", args[4]);
                try t.expectEqualStrings("--config=package", args[5]);
            } else try t.expect(context.config_path == null);
            return 0;
        }
    };
    var capture: Capture = .{ .expected = path };
    var context: RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = t.io,
        .stdout = &output.writer,
        .stderr = &output.writer,
        .dispatcher = .{ .user_data = &capture, .call = Capture.dispatch },
    };
    try t.expectEqual(@as(u8, 0), try app.run(&context, &.{ "repo", "search", "test", "--config", path }));
    try t.expect(context.config_path == null);
    capture.expected = null;
    try t.expectEqual(@as(u8, 0), try app.run(&context, &.{ "search", "standard", "test" }));
    try t.expectEqual(@as(usize, 2), capture.calls);
}

test "keyring config follows package configuration while user keyrings stay independent" {
    const t = std.testing;
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(t.io, .{ .sub_path = "custom.conf", .data = "[options]\nGPGDir = /custom/signing-keys\n" });
    const path = try temporary.dir.realPathFileAlloc(t.io, "custom.conf", t.allocator);
    defer t.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const context: RuntimeContext = .{
        .allocator = t.allocator,
        .io = t.io,
        .stdout = &output.writer,
        .stderr = &output.writer,
        .config_path = path,
    };
    const args = try context.keyArguments(arena.allocator(), &.{ "shelly-key", "--init" });
    try t.expectEqualStrings("--gpgdir", args[2]);
    try t.expectEqualStrings("/custom/signing-keys", args[3]);
    const user_args = try context.keyArguments(arena.allocator(), &.{ "shelly-key", "--user", "--recv-keys", "KEY" });
    try t.expectEqual(@as(usize, 4), user_args.len);
}
