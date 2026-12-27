const std = @import("std");
const toml = @import("toml");

pub const default_path = "/etc/shelly/manifest.toml";
pub const Source = struct { packages: []const []const u8 };
pub const Package = struct {
    name: []const u8,
    from: ?[]const u8 = null,
};
pub const RepoSource = struct { packages: []const Package = &.{} };
pub const AurSource = struct {
    packages: []const Package = &.{},
    urls: ?[]const []const u8 = null,
};
pub const AlpmPrune = struct {
    enabled: bool = true,
    keep_optional_dependencies: bool = false,
    keep_unknown_foreign_packages: bool = false,
};
pub const Prune = struct { enabled: bool = false };
pub const AppImagePrune = struct { enabled: bool = false, users: []const []const u8 = &.{} };
pub const Pkgbuild = struct { paths: []const []const u8 = &.{} };
pub const Alpm = struct {
    prune: AlpmPrune = .{},
    ignore: []const []const u8 = &.{},
    repo: ?RepoSource = null,
    aur: ?AurSource = null,
    pkgbuild: ?Source = null,
};
pub const FlatpakSource = struct {
    users: []const []const u8 = &.{"system"},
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
    users: []const []const u8 = &.{"system"},
    source: ?[]const u8 = null,
    url: ?[]const u8 = null,
    github: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};
pub const AppImage = struct {
    prune: AppImagePrune = .{},
    packages: []const AppImagePackage = &.{},
};
pub const FlatpakPackage = struct {
    id: []const u8,
    remote: []const u8 = "flathub",
    users: []const []const u8 = &.{"system"},
};
pub const Group = struct {
    repo: []const Package = &.{},
    aur: []const Package = &.{},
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
// respecting quoted strings, comments and multiline values. Categories
// carry no semantics; their names never determine a backend. As the typed
// parser expects a homogeneous array, normalize bare package-name strings
// into the same inline table representation as pinned package entries.
fn normalizeGroups(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var multiline: ?u8 = null;
    var array_depth: usize = 0;
    var brace_depth: usize = 0;
    var table: enum { other, group, alpm_source } = .other;
    var package_array = false;
    var wrap_string = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const prefix: ?[]const u8 = if (std.mem.startsWith(u8, trimmed, "[[pkgs.")) "[[pkgs." else if (std.mem.startsWith(u8, trimmed, "[[packages.")) "[[packages." else null;
        if (multiline == null and array_depth == 0 and brace_depth == 0 and prefix != null) {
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
            table = .group;
            try output.appendSlice(allocator, "[[groups]]\n");
            continue;
        }
        if (multiline == null and array_depth == 0 and brace_depth == 0) {
            package_array = false;
            const uncommented = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, trimmed, '#')) |i| trimmed[0..i] else trimmed, " \t");
            if (uncommented.len != 0 and uncommented[0] == '[') {
                table = if (eql(uncommented, "[[groups]]")) .group else if (eql(uncommented, "[alpm.repo]") or eql(uncommented, "[alpm.aur]")) .alpm_source else .other;
            } else if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
                const key = std.mem.trim(u8, trimmed[0..eq], " \t");
                package_array = (table == .group and (eql(key, "repo") or eql(key, "aur"))) or
                    (table == .alpm_source and eql(key, "packages"));
            }
        }
        // Track value strings/arrays so a table-looking line inside a
        // multiline value is never interpreted as an actual table header.
        var quote: ?u8 = null;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (multiline) |q| {
                try output.append(allocator, c);
                if (q == '"' and c == '\\' and i + 1 < line.len) {
                    i += 1;
                    try output.append(allocator, line[i]);
                    continue;
                }
                if (c == q and i + 2 < line.len and line[i + 1] == q and line[i + 2] == q) {
                    multiline = null;
                    try output.appendSlice(allocator, line[i + 1 .. i + 3]);
                    i += 2;
                    if (wrap_string) try output.appendSlice(allocator, " }");
                    wrap_string = false;
                }
                continue;
            }
            if (quote) |q| {
                try output.append(allocator, c);
                if (q == '"' and c == '\\' and i + 1 < line.len) {
                    i += 1;
                    try output.append(allocator, line[i]);
                    continue;
                }
                if (c == q) {
                    quote = null;
                    if (wrap_string) try output.appendSlice(allocator, " }");
                    wrap_string = false;
                }
                continue;
            }
            if (c == '#') {
                try output.appendSlice(allocator, line[i..]);
                break;
            }
            if (c == '"' or c == 39) {
                wrap_string = package_array and array_depth == 1 and brace_depth == 0;
                if (wrap_string) try output.appendSlice(allocator, "{ name = ");
                try output.append(allocator, c);
                if (i + 2 < line.len and line[i + 1] == c and line[i + 2] == c) {
                    multiline = c;
                    try output.appendSlice(allocator, line[i + 1 .. i + 3]);
                    i += 2;
                } else quote = c;
                continue;
            }
            try output.append(allocator, c);
            switch (c) {
                '[' => array_depth += 1,
                ']' => if (array_depth > 0) {
                    array_depth -= 1;
                    if (array_depth == 0) package_array = false;
                },
                '{' => brace_depth += 1,
                '}' => if (brace_depth > 0) {
                    brace_depth -= 1;
                },
                else => {},
            }
        }
        try output.append(allocator, '\n');
    }
    return output.toOwnedSlice(allocator);
}

fn flatten(a: std.mem.Allocator, raw: Manifest) !Manifest {
    var value = raw;
    var repo: std.ArrayList(Package) = .empty;
    var aur: std.ArrayList(Package) = .empty;
    var local: std.ArrayList([]const u8) = .empty;
    var flatpak: std.ArrayList(FlatpakSource) = .empty;
    var images: std.ArrayList(AppImagePackage) = .empty;
    if (raw.alpm) |alpm| {
        if (alpm.repo) |source| try repo.appendSlice(a, source.packages);
        if (alpm.aur) |source| try aur.appendSlice(a, source.packages);
        if (alpm.pkgbuild) |source| try local.appendSlice(a, source.packages);
    }
    if (raw.flatpak) |config| for (config.sources) |group| {
        try validateUsers(group.users);
        for (group.users) |user| {
            const target = canonicalUser(user);
            try flatpak.append(a, .{ .users = try a.dupe([]const u8, &.{target}), .remote = group.remote, .packages = group.packages, .prune = group.prune });
        }
    };
    if (raw.appimage) |config| try images.appendSlice(a, config.packages);
    for (raw.groups) |group| {
        try repo.appendSlice(a, group.repo);
        try aur.appendSlice(a, group.aur);
        try local.appendSlice(a, group.pkgbuild);
        try images.appendSlice(a, group.appimage);
        for (group.flatpak) |pkg| {
            try validateUsers(pkg.users);
            for (pkg.users) |user| {
                const target = canonicalUser(user);
                for (flatpak.items) |*source| {
                    if (eql(source.users[0], target) and eql(source.remote, pkg.remote)) {
                        const packages = try a.alloc([]const u8, source.packages.len + 1);
                        @memcpy(packages[0..source.packages.len], source.packages);
                        packages[packages.len - 1] = pkg.id;
                        source.packages = packages;
                        break;
                    }
                } else try flatpak.append(a, .{ .users = try a.dupe([]const u8, &.{target}), .remote = pkg.remote, .packages = try a.dupe([]const u8, &.{pkg.id}) });
            }
        }
    }
    if (raw.alpm != null or repo.items.len + aur.items.len + local.items.len != 0) {
        var alpm = raw.alpm orelse Alpm{};
        for (repo.items) |*package| {
            if (std.mem.indexOfScalar(u8, package.name, '/')) |slash| {
                const source = package.name[0..slash];
                if (package.from) |origin| if (!eql(origin, source)) return error.ConflictingPackageOrigin;
                package.from = source;
                package.name = package.name[slash + 1 ..];
            }
        }
        alpm.repo = .{ .packages = repo.items };
        const urls = if (alpm.aur) |source| source.urls else null;
        for (aur.items) |*package| if (package.from) |origin| {
            package.from = std.mem.trim(u8, origin, " \t\r\n");
        };
        alpm.aur = .{ .packages = aur.items, .urls = urls };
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
        var expanded: std.ArrayList(AppImagePackage) = .empty;
        for (images.items) |package| {
            try validateUsers(package.users);
            for (package.users) |user| {
                var copy = package;
                copy.users = try a.dupe([]const u8, &.{canonicalUser(user)});
                try expanded.append(a, copy);
            }
        }
        config.packages = expanded.items;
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
pub fn containsPackage(items: []const Package, name: []const u8) bool {
    for (items) |item| if (eql(item.name, name)) return true;
    return false;
}
pub fn repoTarget(a: std.mem.Allocator, package: Package) ![]const u8 {
    if (package.from) |origin| return std.fmt.allocPrint(a, "{s}/{s}", .{ origin, package.name });
    return package.name;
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
pub fn canonicalUser(user: []const u8) []const u8 {
    return if (eql(user, "root")) "system" else user;
}

fn validateUsers(users: []const []const u8) !void {
    if (users.len == 0) return error.EmptyApplicationUsers;
    for (users, 0..) |user, index| {
        if (!token(user) or eql(user, "user")) return error.InvalidApplicationUser;
        for (users[0..index]) |previous| if (eql(canonicalUser(previous), canonicalUser(user))) return error.DuplicateApplicationUser;
    }
}

pub fn validate(manifest: Manifest) !void {
    if (manifest.alpm == null and manifest.flatpak == null and manifest.appimage == null) return error.EmptyManifest;
    if (manifest.alpm) |alpm| {
        try validateNames(alpm.ignore, false);
        const repo = if (alpm.repo) |source| source.packages else &.{};
        const aur = if (alpm.aur) |source| source.packages else &.{};
        const local = if (alpm.pkgbuild) |source| source.packages else &.{};
        try validateNames(local, false);
        if (local.len > 0 and manifest.pkgbuild.paths.len == 0) return error.MissingPkgbuildPaths;
        for (repo, 0..) |package, i| {
            if (!token(package.name)) return error.InvalidPackageName;
            if (package.from) |origin| if (!token(origin)) return error.InvalidRepository;
            if (containsPackage(repo[0..i], package.name) or containsPackage(aur, package.name) or contains(local, package.name)) return error.DuplicatePackage;
        }
        const urls = @import("../config/aur_url.zig");
        for (aur, 0..) |package, i| {
            if (!token(package.name)) return error.InvalidPackageName;
            if (package.from) |origin| if (!urls.isValidBase(origin)) return error.InvalidAurUrl;
            if (containsPackage(aur[0..i], package.name) or contains(local, package.name)) return error.DuplicatePackage;
        }
        if (alpm.aur) |source| if (source.urls) |bases| {
            if (bases.len == 0) return error.InvalidAurUrl;
            for (bases) |base| if (!urls.isValidBase(base)) return error.InvalidAurUrl;
        };
        if (alpm.prune.enabled) {
            const repo_count = if (alpm.repo) |source| source.packages.len else 0;
            const aur_count = if (alpm.aur) |source| source.packages.len else 0;
            if (repo_count + aur_count + local.len == 0) return error.EmptyAlpmPrune;
        }
    }
    if (manifest.flatpak) |flatpak| {
        for (flatpak.sources, 0..) |group, index| {
            try validateUsers(group.users);
            if (!token(group.remote)) return error.InvalidFlatpakRemote;
            try validateNames(group.packages, false);
            for (group.packages) |id| if (std.mem.count(u8, id, ".") < 2) return error.InvalidFlatpakId;
            for (flatpak.sources[0..index]) |previous| {
                if (!eql(group.users[0], previous.users[0])) continue;
                if (eql(group.remote, previous.remote)) return error.DuplicateFlatpakSource;
                for (group.packages) |id| if (contains(previous.packages, id)) return error.ConflictingFlatpakOrigin;
            }
        }
    }
    if (manifest.appimage) |appimage| {
        if (appimage.prune.users.len != 0) try validateUsers(appimage.prune.users);
        for (appimage.packages, 0..) |package, index| {
            if (!token(package.name)) return error.InvalidPackageName;
            try validateUsers(package.users);
            for (appimage.packages[0..index]) |previous| if (eql(previous.name, package.name) and eql(previous.users[0], package.users[0])) return error.DuplicatePackage;
            const count = @as(u8, @intFromBool(package.source != null)) + @as(u8, @intFromBool(package.url != null)) + @as(u8, @intFromBool(package.github != null));
            if (count != 1) return error.AppImageRequiresOneSource;
            if (package.source) |source| if (!std.fs.path.isAbsolute(source)) return error.InvalidAppImageSource;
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
    try std.testing.expectEqualStrings("linux", parsed.value.alpm.?.repo.?.packages[0].name);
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

test "application users expand independently and canonicalize root to system" {
    const a = std.testing.allocator;
    const parsed = try parse(a, "[[pkgs.desktop]]\n" ++
        "flatpak=[{id=\"org.example.App\",users=[\"root\",\"bluewy\",\"jason\"]}]\n" ++
        "appimage=[{name=\"demo\",url=\"https://example.org/demo.AppImage\",users=[\"system\",\"bluewy\"]}]\n" ++
        "[[pkgs.media]]\nflatpak=[{id=\"org.example.Other\",users=[\"bluewy\"]}]\n");
    defer parsed.deinit();
    const groups = parsed.value.flatpak.?.sources;
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    try std.testing.expectEqualStrings("system", groups[0].users[0]);
    try std.testing.expectEqualStrings("bluewy", groups[1].users[0]);
    try std.testing.expectEqual(@as(usize, 2), groups[1].packages.len);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.appimage.?.packages.len);
    try std.testing.expectError(error.DuplicateApplicationUser, parse(a, "[[pkgs.a]]\nflatpak=[{id=\"org.example.App\",users=[\"root\",\"system\"]}]"));
    try std.testing.expectError(error.EmptyApplicationUsers, parse(a, "[[pkgs.a]]\nappimage=[{name=\"demo\",url=\"https://example.org/demo.AppImage\",users=[]}]"));
}

test "ordered AUR URLs and per-package origins coexist with string declarations" {
    const a = std.testing.allocator;
    const parsed = try parse(a, "[alpm.aur]\nurls=['https://first.example','https://aur.archlinux.org']\n" ++
        "packages=['ordinary',{name='pinned',from='https://other.example'}]\n" ++
        "[[pkgs.desktop]]\nrepo=['core/linux',{name='mesa',from='extra'}]\n" ++
        "aur=[{name='custom',from='https://first.example'},'another']\n");
    defer parsed.deinit();
    const alpm = parsed.value.alpm.?;
    try std.testing.expectEqualStrings("https://first.example", alpm.aur.?.urls.?[0]);
    try std.testing.expectEqualStrings("https://other.example", alpm.aur.?.packages[1].from.?);
    try std.testing.expectEqualStrings("core", alpm.repo.?.packages[0].from.?);
    try std.testing.expectEqualStrings("extra", alpm.repo.?.packages[1].from.?);
    try std.testing.expectError(error.InvalidAurUrl, parse(a, "[[pkgs.a]]\naur=[{name='demo',from='https://a|https://b'}]"));
    try std.testing.expectError(error.DuplicatePackage, parse(a, "[[pkgs.a]]\nrepo=['extra/demo',{name='demo',from='core'}]"));
}
