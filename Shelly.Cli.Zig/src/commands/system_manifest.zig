const std = @import("std");
const toml = @import("toml");

pub const default_path = "/etc/shelly/manifest.toml";
pub const Source = struct { packages: []const []const u8 };
pub const AlpmPrune = struct {
    enabled: bool = true,
    keep_optional_dependencies: bool = false,
    keep_unknown_foreign_packages: bool = false,
};
pub const Prune = struct { enabled: bool = false };
pub const Pkgbuild = struct { paths: []const []const u8 = &.{} };
pub const Alpm = struct {
    prune: AlpmPrune = .{},
    ignore: []const []const u8 = &.{},
    repo: ?Source = null,
    aur: ?Source = null,
    pkgbuild: ?Source = null,
};
pub const FlatpakSource = struct {
    scope: []const u8,
    remote: []const u8,
    packages: []const []const u8,
    prune: ?bool = null,
};
pub const Flatpak = struct {
    prune: Prune = .{},
    sources: []const FlatpakSource = &.{},
};
pub const AppImagePackage = struct {
    name: []const u8,
    source: ?[]const u8 = null,
    url: ?[]const u8 = null,
    github: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};
pub const AppImage = struct {
    prune: Prune = .{},
    directory: []const u8 = "~/.local/bin",
    packages: []const AppImagePackage = &.{},
};
pub const FlatpakPackage = struct {
    id: []const u8,
    remote: []const u8 = "flathub",
    scope: []const u8 = "user",
};
pub const Group = struct {
    repo: []const []const u8 = &.{},
    aur: []const []const u8 = &.{},
    pkgbuild: []const []const u8 = &.{},
    flatpak: []const FlatpakPackage = &.{},
    appimage: []const AppImagePackage = &.{},
};
pub const Manifest = struct {
    alpm: ?Alpm = null,
    flatpak: ?Flatpak = null,
    appimage: ?AppImage = null,
    pkgbuild: Pkgbuild = .{},
    groups: []const Group = &.{},
};
pub const Parsed = struct {
    raw: toml.Parsed(Manifest),
    arena: std.heap.ArenaAllocator,
    value: Manifest,

    pub fn deinit(self: Parsed) void {
        var arena = self.arena;
        arena.deinit();
        self.raw.deinit();
    }
};

// The upstream typed TOML parser only accepts known field names. Rewrite
// array-table category headers to a single typed array before parsing, while
// leaving quoted strings, comments and multiline values alone. Categories
// carry no semantics; their names never determine a backend.
fn normalizeGroups(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var multiline: ?u8 = null;
    var array_depth: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const prefix: ?[]const u8 = if (std.mem.startsWith(u8, trimmed, "[[pkgs.")) "[[pkgs." else if (std.mem.startsWith(u8, trimmed, "[[packages.")) "[[packages." else null;
        if (multiline == null and array_depth == 0 and prefix != null) {
            const end = std.mem.indexOf(u8, trimmed, "]]") orelse return error.InvalidPackageCategory;
            const key = std.mem.trim(u8, trimmed[prefix.?.len..end], " \t");
            if (key.len == 0) return error.InvalidPackageCategory;
            if ((key[0] == '"' or key[0] == 39) and key.len >= 2 and key[key.len - 1] == key[0]) {
                // A quoted category can contain spaces and punctuation.
            } else {
                for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidPackageCategory;
            }
            const tail = std.mem.trim(u8, trimmed[end + 2 ..], " \t");
            if (tail.len != 0 and tail[0] != '#') return error.InvalidPackageCategory;
            try output.appendSlice(allocator, "[[groups]]\n");
            continue;
        }
        try output.appendSlice(allocator, line);
        try output.append(allocator, '\n');
        // Track value strings/arrays so a table-looking line inside a
        // multiline value is never interpreted as an actual table header.
        var quote: ?u8 = null;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (multiline) |q| {
                if (q == '"' and c == '\\') {
                    i += 1;
                    continue;
                }
                if (c == q and i + 2 < line.len and line[i + 1] == q and line[i + 2] == q) {
                    multiline = null;
                    i += 2;
                }
                continue;
            }
            if (quote) |q| {
                if (q == '"' and c == '\\') {
                    i += 1;
                    continue;
                }
                if (c == q) quote = null;
                continue;
            }
            if (c == '#') break;
            if (c == '"' or c == 39) {
                if (i + 2 < line.len and line[i + 1] == c and line[i + 2] == c) {
                    multiline = c;
                    i += 2;
                } else quote = c;
            } else if (c == '[') {
                array_depth += 1;
            } else if (c == ']' and array_depth > 0) {
                array_depth -= 1;
            }
        }
    }
    return output.toOwnedSlice(allocator);
}

fn flatten(a: std.mem.Allocator, raw: Manifest) !Manifest {
    var value = raw;
    var repo: std.ArrayList([]const u8) = .empty;
    var aur: std.ArrayList([]const u8) = .empty;
    var local: std.ArrayList([]const u8) = .empty;
    var flatpak: std.ArrayList(FlatpakSource) = .empty;
    var images: std.ArrayList(AppImagePackage) = .empty;
    if (raw.alpm) |alpm| {
        if (alpm.repo) |source| try repo.appendSlice(a, source.packages);
        if (alpm.aur) |source| try aur.appendSlice(a, source.packages);
        if (alpm.pkgbuild) |source| try local.appendSlice(a, source.packages);
    }
    if (raw.flatpak) |config| try flatpak.appendSlice(a, config.sources);
    if (raw.appimage) |config| try images.appendSlice(a, config.packages);
    for (raw.groups) |group| {
        try repo.appendSlice(a, group.repo);
        try aur.appendSlice(a, group.aur);
        try local.appendSlice(a, group.pkgbuild);
        try images.appendSlice(a, group.appimage);
        for (group.flatpak) |pkg| {
            for (flatpak.items) |*source| {
                if (eql(source.scope, pkg.scope) and eql(source.remote, pkg.remote)) {
                    const packages = try a.alloc([]const u8, source.packages.len + 1);
                    @memcpy(packages[0..source.packages.len], source.packages);
                    packages[packages.len - 1] = pkg.id;
                    source.packages = packages;
                    break;
                }
            } else try flatpak.append(a, .{ .scope = pkg.scope, .remote = pkg.remote, .packages = try a.dupe([]const u8, &.{pkg.id}) });
        }
    }
    if (raw.alpm != null or repo.items.len + aur.items.len + local.items.len != 0) {
        var alpm = raw.alpm orelse Alpm{};
        alpm.repo = .{ .packages = repo.items };
        alpm.aur = .{ .packages = aur.items };
        alpm.pkgbuild = .{ .packages = local.items };
        value.alpm = alpm;
    }
    if (raw.flatpak != null or flatpak.items.len != 0) {
        var config = raw.flatpak orelse Flatpak{};
        config.sources = flatpak.items;
        value.flatpak = config;
    }
    if (raw.appimage != null or images.items.len != 0) {
        var config = raw.appimage orelse AppImage{};
        config.packages = images.items;
        value.appimage = config;
    }
    return value;
}

pub fn parse(allocator: std.mem.Allocator, content: []const u8) !Parsed {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var reader = toml.Parser(Manifest).init(allocator);
    defer reader.deinit();
    reader.options.disallow_unknown_fields = true;
    const raw = try reader.parseString(try normalizeGroups(arena.allocator(), content));
    errdefer raw.deinit();
    const value = try flatten(arena.allocator(), raw.value);
    try validate(value);
    return .{ .raw = raw, .arena = arena, .value = value };
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn contains(items: []const []const u8, name: []const u8) bool {
    for (items) |item| if (eql(item, name)) return true;
    return false;
}
pub fn packageName(value: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, value, '/')) |slash| value[slash + 1 ..] else value;
}
pub fn token(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-' or value[0] == '.') return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._+-@", c) == null) return false;
    return true;
}
fn validateNames(values: []const []const u8, qualified: bool) !void {
    for (values, 0..) |value, index| {
        if (qualified and std.mem.indexOfScalar(u8, value, '/') != null) {
            const slash = std.mem.indexOfScalar(u8, value, '/').?;
            if (!token(value[0..slash]) or !token(value[slash + 1 ..])) return error.InvalidPackageName;
        } else if (!token(value)) return error.InvalidPackageName;
        for (values[0..index]) |previous| if (eql(packageName(previous), packageName(value))) return error.DuplicatePackage;
    }
}
pub fn validate(manifest: Manifest) !void {
    if (manifest.alpm == null and manifest.flatpak == null and manifest.appimage == null) return error.EmptyManifest;
    if (manifest.alpm) |alpm| {
        try validateNames(alpm.ignore, false);
        if (alpm.repo) |repo| try validateNames(repo.packages, true);
        if (alpm.aur) |aur| try validateNames(aur.packages, false);
        if (alpm.repo != null and alpm.aur != null) {
            for (alpm.repo.?.packages) |name| if (contains(alpm.aur.?.packages, packageName(name))) return error.DuplicatePackage;
        }
        const local = if (alpm.pkgbuild) |source| source.packages else &.{};
        try validateNames(local, false);
        if (local.len > 0 and manifest.pkgbuild.paths.len == 0) return error.MissingPkgbuildPaths;
        if (alpm.repo) |repo| for (repo.packages) |name| if (contains(local, packageName(name))) return error.DuplicatePackage;
        if (alpm.aur) |aur| for (aur.packages) |name| if (contains(local, name)) return error.DuplicatePackage;
        if (alpm.prune.enabled) {
            const repo_count = if (alpm.repo) |source| source.packages.len else 0;
            const aur_count = if (alpm.aur) |source| source.packages.len else 0;
            if (repo_count + aur_count + local.len == 0) return error.EmptyAlpmPrune;
        }
    }
    if (manifest.flatpak) |flatpak| {
        for (flatpak.sources, 0..) |group, index| {
            if (!eql(group.scope, "user") and !eql(group.scope, "system")) return error.InvalidFlatpakScope;
            if (!token(group.remote)) return error.InvalidFlatpakRemote;
            try validateNames(group.packages, false);
            for (group.packages) |id| if (std.mem.count(u8, id, ".") < 2) return error.InvalidFlatpakId;
            for (flatpak.sources[0..index]) |previous| {
                if (!eql(group.scope, previous.scope)) continue;
                if (eql(group.remote, previous.remote)) return error.DuplicateFlatpakSource;
                for (group.packages) |id| if (contains(previous.packages, id)) return error.ConflictingFlatpakOrigin;
            }
        }
    }
    if (manifest.appimage) |appimage| {
        if (!std.fs.path.isAbsolute(appimage.directory) and !std.mem.startsWith(u8, appimage.directory, "~/")) return error.InvalidAppImageDirectory;
        for (appimage.packages, 0..) |package, index| {
            if (!token(package.name)) return error.InvalidPackageName;
            for (appimage.packages[0..index]) |previous| if (eql(previous.name, package.name)) return error.DuplicatePackage;
            const count = @as(u8, @intFromBool(package.source != null)) + @as(u8, @intFromBool(package.url != null)) + @as(u8, @intFromBool(package.github != null));
            if (count != 1) return error.AppImageRequiresOneSource;
            if (package.source) |source| if (!std.fs.path.isAbsolute(source) and !std.mem.startsWith(u8, source, "~/")) return error.InvalidAppImageSource;
            if (package.url) |url| if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidAppImageUrl;
            if (package.github) |github| {
                const slash = std.mem.indexOfScalar(u8, github, '/') orelse return error.InvalidGitHubRepository;
                if (!token(github[0..slash]) or !token(github[slash + 1 ..])) return error.InvalidGitHubRepository;
            } else if (package.asset != null) return error.AssetRequiresGitHub;
            if (package.sha256) |digest| {
                if (digest.len != 64) return error.InvalidChecksum;
                for (digest) |c| if (!std.ascii.isHex(c)) return error.InvalidChecksum;
            }
        }
    }
}

test "grouped manifest flattens categories and defaults to strict ALPM pruning" {
    const allocator = std.testing.allocator;
    const parsed = try parse(allocator, "[pkgbuild]\npaths=[\"../pkgbuilds\"]\n" ++
        "[[pkgs.boot]]\nrepo=[\"core/linux\"]\n" ++
        "[[packages.desktop]]\naur=[\"demo-git\"]\npkgbuild=[\"custom\"]\n" ++
        "flatpak=[{id=\"org.mozilla.firefox\"}]\n" ++
        "appimage=[{name=\"demo\",url=\"https://example.org/demo.AppImage\"}]\n");
    defer parsed.deinit();
    try std.testing.expect(parsed.value.alpm.?.prune.enabled);
    try std.testing.expect(!parsed.value.alpm.?.prune.keep_optional_dependencies);
    try std.testing.expectEqualStrings("linux", packageName(parsed.value.alpm.?.repo.?.packages[0]));
    try std.testing.expectEqualStrings("custom", parsed.value.alpm.?.pkgbuild.?.packages[0]);
    try std.testing.expect(!parsed.value.flatpak.?.prune.enabled);
    try std.testing.expect(!parsed.value.appimage.?.prune.enabled);
}

test "manifest rejects invalid or destructive empty declarations" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnknownField, parse(a, "[alpm]\nprun=true"));
    try std.testing.expectError(error.EmptyAlpmPrune, parse(a, "[alpm.prune]\nenabled=true"));
    try std.testing.expectError(error.DuplicatePackage, parse(a, "[[pkgs.a]]\nrepo=[\"demo\"]\n[[packages.b]]\naur=[\"demo\"]"));
    try std.testing.expectError(error.MissingPkgbuildPaths, parse(a, "[[pkgs.a]]\npkgbuild=[\"demo\"]"));
}
