//! Human-editable system config uses snake_case. The internal property names
//! and framed GUI JSON ABI remain unchanged. Absent keys use defaults.
const std = @import("std");
const toml = @import("toml");

const Settings = struct {
    native_package_backend: ?[]const u8 = null,
    file_size_display: ?[]const u8 = null,
    parallel_download_count: ?i64 = null,
    download_address_family_policy: ?[]const u8 = null,
    progress_bar_style: ?[]const u8 = null,
    progress_bar_width: ?i64 = null,
    output_mode: ?[]const u8 = null,
    table_style: ?[]const u8 = null,
    appimage_install_path: ?[]const u8 = null,
    disable_appimage_update_check: ?bool = null,
    disable_flatpak_update_check: ?bool = null,
    auto_confirm_cache_clean: ?bool = null,
    disable_cache_clean: ?bool = null,
    collapse_pkgbuild_diff: ?bool = null,
    aur_urls: ?[]const []const u8 = null,

    // Transitional aliases for TOML written by the previous patch series.
    NativePackageBackend: ?[]const u8 = null,
    FileSizeDisplay: ?[]const u8 = null,
    ParallelDownloadCount: ?i64 = null,
    DownloadAddressFamilyPolicy: ?[]const u8 = null,
    ProgressBarStyle: ?[]const u8 = null,
    ProgressBarWidth: ?i64 = null,
    OutputMode: ?[]const u8 = null,
    TableStyle: ?[]const u8 = null,
    AppImageInstallPath: ?[]const u8 = null,
    DisableAppImageUpdateCheck: ?bool = null,
    DisableFlatpakUpdateCheck: ?bool = null,
    AutoConfirmCacheClean: ?bool = null,
    DisableCacheClean: ?bool = null,
    CollapsePkgbuildDiff: ?bool = null,
    AurUrls: ?[]const []const u8 = null,
};

const keys = [_]struct { model: []const u8, toml: []const u8 }{
    .{ .model = "NativePackageBackend", .toml = "native_package_backend" },
    .{ .model = "FileSizeDisplay", .toml = "file_size_display" },
    .{ .model = "ParallelDownloadCount", .toml = "parallel_download_count" },
    .{ .model = "DownloadAddressFamilyPolicy", .toml = "download_address_family_policy" },
    .{ .model = "ProgressBarStyle", .toml = "progress_bar_style" },
    .{ .model = "ProgressBarWidth", .toml = "progress_bar_width" },
    .{ .model = "OutputMode", .toml = "output_mode" },
    .{ .model = "TableStyle", .toml = "table_style" },
    .{ .model = "AppImageInstallPath", .toml = "appimage_install_path" },
    .{ .model = "DisableAppImageUpdateCheck", .toml = "disable_appimage_update_check" },
    .{ .model = "DisableFlatpakUpdateCheck", .toml = "disable_flatpak_update_check" },
    .{ .model = "AutoConfirmCacheClean", .toml = "auto_confirm_cache_clean" },
    .{ .model = "DisableCacheClean", .toml = "disable_cache_clean" },
    .{ .model = "CollapsePkgbuildDiff", .toml = "collapse_pkgbuild_diff" },
    .{ .model = "AurUrls", .toml = "aur_urls" },
};

pub fn publicKey(model_key: []const u8) []const u8 {
    for (keys) |key| if (std.mem.eql(u8, model_key, key.model)) return key.toml;
    return model_key;
}

pub fn modelKey(toml_key: []const u8) ?[]const u8 {
    for (keys) |key| if (std.ascii.eqlIgnoreCase(toml_key, key.toml)) return key.model;
    return null;
}

pub fn parse(a: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    var parser = toml.Parser(Settings).init(a);
    defer parser.deinit();
    parser.options.disallow_unknown_fields = true;
    const parsed = try parser.parseString(bytes);
    defer parsed.deinit();
    // Normalize both spellings through the existing typed model. Refuse an
    // ambiguous configuration rather than silently preferring either spelling.
    var object: std.json.ObjectMap = .empty;
    inline for (keys) |key| {
        const modern = @field(parsed.value, key.toml);
        const legacy = @field(parsed.value, key.model);
        if (modern != null and legacy != null) return error.DuplicateConfigKey;
        const selected = if (modern != null) modern else legacy;
        if (selected) |value| {
            const json = try std.json.Stringify.valueAlloc(a, value, .{});
            defer a.free(json);
            try object.put(a, key.model, try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .allocate = .alloc_always }));
        }
    }
    return object;
}

pub fn write(writer: *std.Io.Writer, values: std.json.ObjectMap) !void {
    var it = values.iterator();
    while (it.next()) |entry| {
        const value = entry.value_ptr.*;
        // TOML has no null. Missing optional settings resolve to defaults.
        if (value == .null) continue;
        switch (value) {
            .bool, .integer, .string, .array => {},
            else => return error.InvalidConfig,
        }
        const name = for (keys) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key.model)) break key.toml;
        } else return error.InvalidConfig;
        try writer.print("{s} = ", .{name});
        // JSON basic strings and arrays of basic strings are also TOML.
        try std.json.Stringify.value(value, .{ .escape_unicode = false }, writer);
        try writer.writeByte('\n');
    }
}

test "snake_case settings preserve the model and legacy TOML is readable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const values = try parse(a,
        \\parallel_download_count = 22
        \\AurUrls = ["https://first.example", "https://aur.archlinux.org"]
        \\disable_cache_clean = true
        \\table_style = "rounded"
    );
    try std.testing.expectEqual(@as(i64, 22), values.get("ParallelDownloadCount").?.integer);
    try std.testing.expect(values.get("DisableCacheClean").?.bool);
    try std.testing.expectEqualStrings("rounded", values.get("TableStyle").?.string);
    const urls = values.get("AurUrls").?.array.items;
    try std.testing.expectEqualStrings("https://first.example", urls[0].string);
    try std.testing.expectEqualStrings("https://aur.archlinux.org", urls[1].string);

    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try write(&output.writer, values);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "parallel_download_count = 22") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "aur_urls = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "AurUrls") == null);
    _ = try parse(a, output.written());
    try std.testing.expectError(error.DuplicateConfigKey, parse(a, "parallel_download_count = 22\nParallelDownloadCount = 100"));
}
