//! Declarative AppImages are installed as executable files without executing
//! downloaded content (including --appimage-extract) in the root process.
const std = @import("std");
const pm = @import("PackageManager");
const schema = @import("system_manifest.zig");
const runtime = @import("../runtime/context.zig");
const Target = @import("application_target.zig").Target;

pub const Receipt = struct {
    name: []const u8,
    target: []const u8,
    uid: u32,
    path: []const u8,
    declaration: []const u8,
    version: []const u8,
    sha256: []const u8,
};

const root = "/var/lib/shelly/appimages";
const cwd = std.Io.Dir.cwd;

pub fn receiptDirectory(context: *runtime.RuntimeContext, target: Target) ![]const u8 {
    // Use UID and name together so a renamed/recreated account cannot inherit
    // a previous account's removal authorizations.
    return std.fs.path.join(context.allocator, &.{ root, try std.fmt.allocPrint(context.allocator, "{s}-{d}", .{ target.name, if (target.account) |account| account.uid else 0 }) });
}

fn receiptPath(context: *runtime.RuntimeContext, target: Target, name: []const u8) ![]const u8 {
    if (!schema.token(name)) return error.InvalidPackageName;
    return std.fs.path.join(context.allocator, &.{ try receiptDirectory(context, target), name });
}

pub fn path(context: *runtime.RuntimeContext, target: Target, name: []const u8) ![]const u8 {
    return std.fs.path.join(context.allocator, &.{ try target.directory(context.allocator), try std.fmt.allocPrint(context.allocator, "{s}.AppImage", .{name}) });
}

pub fn desktopPath(context: *runtime.RuntimeContext, target: Target, name: []const u8) ![]const u8 {
    return std.fs.path.join(context.allocator, &.{ try target.desktopDirectory(context.allocator), try std.fmt.allocPrint(context.allocator, "shelly-{s}.desktop", .{name}) });
}

pub fn signature(context: *runtime.RuntimeContext, package: schema.AppImagePackage) ![]const u8 {
    // Keep the existing on-disk declaration fingerprint stable. Ignore is a
    // reconciliation policy, not a change to the installed image's identity.
    const bytes = try std.json.Stringify.valueAlloc(context.allocator, .{
        .name = package.name,
        .users = package.users,
        .source = package.source,
        .url = package.url,
        .github = package.github,
        .asset = package.asset,
        .sha256 = package.sha256,
    }, .{});
    defer context.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return context.allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub fn receipt(context: *runtime.RuntimeContext, target: Target, name: []const u8) !?Receipt {
    const bytes = cwd().readFileAlloc(context.io, try receiptPath(context, target, name), context.allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const value = (try std.json.parseFromSlice(Receipt, context.allocator, bytes, .{ .allocate = .alloc_always })).value;
    if (!schema.eql(value.name, name) or !schema.eql(value.target, target.name) or
        value.uid != (if (target.account) |account| account.uid else 0) or
        !schema.eql(value.path, try path(context, target, name))) return error.InvalidAppImageReceipt;
    return value;
}

pub fn available(context: *runtime.RuntimeContext, package: schema.AppImagePackage, current: []const u8) !?pm.appimage.AppImageUpdate {
    if (package.ignore or package.source != null or package.sha256 != null) return null;
    var updater = pm.appimage.UpdateManager{ .allocator = context.allocator, .io = context.io, .environ = context.environ, .install_directory = "", .local_db_path = "" };
    defer updater.deinit();
    if (package.github) |github| {
        const slash = std.mem.indexOfScalar(u8, github, '/').?;
        return updater.check_github_update_pattern(github[0..slash], github[slash + 1 ..], package.name, current, false, package.asset);
    }
    return updater.check_static_url_update(package.url.?, package.name, current);
}

fn hashFile(context: *runtime.RuntimeContext, target: Target, file_path: []const u8) ![]const u8 {
    // --zero prevents filename escapes from changing the checksum prefix.
    const output = try target.checked(context, &.{ "/usr/bin/sha256sum", "--zero", "--", file_path });
    if (output.len < 65 or output[64] != ' ') return error.InvalidAppImageChecksum;
    for (output[0..64]) |c| if (!std.ascii.isHex(c)) return error.InvalidAppImageChecksum;
    return output[0..64];
}

pub fn verifyReceipt(context: *runtime.RuntimeContext, target: Target, record: Receipt) !void {
    if (try target.exists(context, record.path)) {
        if (!schema.eql(record.sha256, try hashFile(context, target, record.path))) return error.AppImageContentConflict;
    }
}

pub fn install(context: *runtime.RuntimeContext, target: Target, package: schema.AppImagePackage, update: ?pm.appimage.AppImageUpdate) !void {
    if (package.ignore) return error.IgnoredAppImage;
    const a = context.allocator;
    const dest = try path(context, target, package.name);
    const desktop = try desktopPath(context, target, package.name);
    const previous = try receipt(context, target, package.name);
    if (previous == null and ((try target.exists(context, dest)) or (try target.exists(context, desktop)))) return error.UnmanagedAppImageFile;
    if (previous) |record| try verifyReceipt(context, target, record);

    var random: [16]u8 = undefined;
    context.io.random(&random);
    const stage = try std.fmt.allocPrint(a, "/tmp/shelly-appimage-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try cwd().createDir(context.io, stage, .fromMode(0o700));
    defer cwd().deleteTree(context.io, stage) catch {};
    const image = try std.fs.path.join(a, &.{ stage, "image" });
    const launcher = try std.fs.path.join(a, &.{ stage, "launcher" });
    var version: []const u8 = "0";
    if (package.source) |source| {
        // Absolute paths are unambiguous in a multi-user manifest.
        try std.Io.Dir.copyFile(.cwd(), source, .cwd(), image, context.io, .{});
    } else {
        const candidate = if (update) |value| value else if (package.github != null) blk: {
            var unpinned = package;
            unpinned.sha256 = null;
            break :blk (try available(context, unpinned, "0")) orelse return error.NoAppImageRelease;
        } else if (package.sha256 == null) try available(context, package, "0") else null;
        const url = if (candidate) |value| value.download_url else package.url.?;
        if (candidate) |value| version = value.version;
        if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidAppImageUrl;
        var downloader = pm.shared.Downloader.init(a, context.io, pm.shared.downloader.DownloadConfiguration.default());
        defer downloader.deinit();
        if (downloader.downloadToFile(url, image, true) == .failure) return error.DownloadFailed;
    }
    {
        var file = try cwd().openFile(context.io, image, .{});
        defer file.close(context.io);
        var header: [11]u8 = undefined;
        if (try file.readPositionalAll(context.io, &header, 0) != header.len or
            !std.mem.eql(u8, header[0..4], "\x7fELF") or !std.mem.eql(u8, header[8..10], "AI") or
            (header[10] != 1 and header[10] != 2)) return error.NotAnAppImage;
    }
    const checksum = try hashFile(context, .{ .name = "system", .account = null }, image);
    if (package.sha256) |digest| {
        if (!std.ascii.eqlIgnoreCase(digest, checksum)) return error.ChecksumMismatch;
    }
    // Never copy an upstream desktop file with executable directives. Generate
    // a minimal entry; quote/escape is unnecessary for validated simple paths
    // except for spaces. Reject desktop Exec metacharacters in account homes.
    if (std.mem.indexOfAny(u8, dest, "\n\r\"\\`$%") != null) return error.InvalidApplicationHome;
    const content = try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName={s}\nExec=\"{s}\"\nTerminal=false\n", .{ package.name, dest });
    try cwd().writeFile(context.io, .{ .sub_path = launcher, .data = content });
    // The target only reads the root-owned staging files after validation.
    for ([_][]const u8{ image, launcher }) |file_path| {
        var file = try cwd().openFile(context.io, file_path, .{ .mode = .read_write });
        defer file.close(context.io);
        try file.setPermissions(context.io, .fromMode(0o644));
    }
    var dir = try cwd().openDir(context.io, stage, .{ .iterate = true });
    defer dir.close(context.io);
    try dir.setPermissions(context.io, .fromMode(0o755));
    if (target.system()) {
        try pm.user_account.managed_build.ensureSystemAppImageDirectory(a, context.io);
    } else {
        _ = try target.checked(context, &.{ "/usr/bin/mkdir", "-p", "-m", "700", "--", try target.directory(a) });
    }
    _ = try target.checked(context, &.{ "/usr/bin/mkdir", "-p", "-m", if (target.system()) "755" else "700", "--", try target.desktopDirectory(a) });
    for ([_][]const u8{ try target.directory(a), try target.desktopDirectory(a) }) |directory| {
        _ = try target.checked(context, &.{ "/usr/bin/test", "-d", directory, "-a", "-w", directory, "-a", "-x", directory });
    }
    try pm.user_account.managed_build.ensureApplicationReceiptDirectory(a, context.io, try receiptDirectory(context, target));
    // GNU install never follows a destination symlink; normal user writes
    // always run with that user's actual credentials.
    _ = try target.checked(context, &.{ "/usr/bin/install", "-m", "0755", "-T", "--", image, dest });
    _ = try target.checked(context, &.{ "/usr/bin/install", "-m", "0644", "-T", "--", launcher, desktop });

    const record = Receipt{ .name = package.name, .target = target.name, .uid = if (target.account) |account| account.uid else 0, .path = dest, .declaration = try signature(context, package), .version = version, .sha256 = checksum };
    var file = try cwd().createFileAtomic(context.io, try receiptPath(context, target, package.name), .{ .make_path = true, .replace = true });
    defer file.deinit(context.io);
    try file.file.setPermissions(context.io, .fromMode(0o644));
    try file.file.writeStreamingAll(context.io, try std.json.Stringify.valueAlloc(a, record, .{}));
    try file.replace(context.io);
}

pub fn remove(context: *runtime.RuntimeContext, target: Target, name: []const u8) !void {
    const record = (try receipt(context, target, name)) orelse return error.UnmanagedAppImageFile;
    try verifyReceipt(context, target, record);
    _ = try target.checked(context, &.{ "/usr/bin/rm", "-f", "--", record.path, try desktopPath(context, target, name) });
    try cwd().deleteFile(context.io, try receiptPath(context, target, name));
}
