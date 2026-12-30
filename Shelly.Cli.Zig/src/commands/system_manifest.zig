const std = @import("std");
const toml = @import("toml");

pub const default_path = "/etc/shelly/manifest.toml";
const default_users: []const []const u8 = &.{"system"};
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
pub const Pkgbuild = struct { paths: []const []const u8 = &.{} };
pub const Alpm = struct {
    prune: AlpmPrune = .{},
    ignore: []const []const u8 = &.{},
    repo: ?RepoSource = null,
    aur: ?AurSource = null,
    pkgbuild: ?Source = null,
};
pub const FlatpakPin = struct {
    id: []const u8,
    arch: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};
pub const FlatpakIgnore = struct {
    id: []const u8,
    users: []const []const u8 = default_users,
    remote: ?[]const u8 = null,
    arch: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};
pub const FlatpakSource = struct {
    users: []const []const u8 = default_users,
    remote: []const u8,
    packages: []const []const u8,
    pins: []const FlatpakPin = &.{},
};
pub const Flatpak = struct {
    prune: bool = true,
    sources: []const FlatpakSource = &.{},
    ignores: []const FlatpakIgnore = &.{},
};
pub const AppImagePackage = struct {
    name: []const u8,
    users: []const []const u8 = default_users,
    ignore: bool = false,
    source: ?[]const u8 = null,
    url: ?[]const u8 = null,
    github: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};
pub const AppImage = struct {
    prune: bool = true,
    packages: []const AppImagePackage = &.{},
};
pub const FlatpakPackage = struct {
    id: []const u8,
    remote: []const u8 = "flathub",
    users: []const []const u8 = default_users,
    arch: ?[]const u8 = null,
    branch: ?[]const u8 = null,
};
// Canonical package entries use a source discriminator and explicit fields.
pub const Entry = struct {
    from: []const u8,
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    ignore: bool = false,
    repository: ?[]const u8 = null,
    url: ?[]const u8 = null,
    remote: ?[]const u8 = null,
    users: ?[]const []const u8 = null,
    arch: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    source: ?[]const u8 = null,
    github: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};
// Keep the public TOML shape separate from the normalized execution model.
const Input = struct {
    const AlpmSettings = struct {
        const AurSettings = struct { urls: ?[]const []const u8 = null };
        prune: AlpmPrune = .{},
        aur: ?AurSettings = null,
    };
    const ApplicationSettings = struct { prune: bool = true };

    // An absent list is not the same as an intentional empty desired state.
    const PackageSettings = struct { list: ?[]const Entry = null };

    pkgs: PackageSettings = .{},
    alpm: ?AlpmSettings = null,
    flatpak: ?ApplicationSettings = null,
    appimage: ?ApplicationSettings = null,
    pkgbuild: Pkgbuild = .{},
};

pub const Manifest = struct {
    alpm: ?Alpm = null,
    flatpak: ?Flatpak = null,
    appimage: ?AppImage = null,
    pkgbuild: Pkgbuild = .{},
};

pub const Parsed = struct {
    raw: toml.Parsed(Input),
    arena: std.heap.ArenaAllocator,
    value: Manifest,

    pub fn deinit(self: Parsed) void {
        var arena = self.arena;
        arena.deinit();
        self.raw.deinit();
    }
};

const EntrySource = enum { alpm, repo, aur, pkgbuild, flatpak, appimage };

fn validateEntry(entry: Entry) !EntrySource {
    const kind = std.meta.stringToEnum(EntrySource, entry.from) orelse return error.InvalidPackageSource;
    const native = kind == .alpm or kind == .repo or kind == .aur or kind == .pkgbuild;
    if (kind == .alpm and !entry.ignore) return error.AlpmRequiresIgnore;
    if (kind == .flatpak) {
        if (entry.id == null or entry.name != null) return error.InvalidPackageIdentifier;
    } else if (entry.name == null or entry.id != null) return error.InvalidPackageIdentifier;
    if ((entry.repository != null and kind != .repo) or
        (entry.url != null and kind != .aur and kind != .appimage) or
        (entry.remote != null and kind != .flatpak) or
        (entry.users != null and native) or
        ((entry.arch != null or entry.branch != null) and kind != .flatpak) or
        ((entry.source != null or entry.github != null or entry.asset != null or entry.sha256 != null) and kind != .appimage))
        return error.InvalidPackageSourceProperty;
    if (entry.repository) |repository| if (!token(repository)) return error.InvalidRepository;
    if (kind == .aur) if (entry.url) |url| if (!@import("../config/aur_url.zig").isValidBase(url)) return error.InvalidAurUrl;
    return kind;
}

fn addFlatpakPackage(a: std.mem.Allocator, groups: *std.ArrayList(FlatpakSource), pkg: FlatpakPackage) !void {
    try validateUsers(pkg.users);
    for (pkg.users) |user| {
        const target = canonicalUser(user);
        const pin: FlatpakPin = .{ .id = pkg.id, .arch = pkg.arch, .branch = pkg.branch };
        for (groups.items) |*source| {
            if (eql(source.users[0], target) and eql(source.remote, pkg.remote)) {
                const packages = try a.alloc([]const u8, source.packages.len + 1);
                @memcpy(packages[0..source.packages.len], source.packages);
                packages[packages.len - 1] = pkg.id;
                source.packages = packages;
                if (pin.arch != null or pin.branch != null) {
                    const pins = try a.alloc(FlatpakPin, source.pins.len + 1);
                    @memcpy(pins[0..source.pins.len], source.pins);
                    pins[pins.len - 1] = pin;
                    source.pins = pins;
                }
                break;
            }
        } else try groups.append(a, .{
            .users = try a.dupe([]const u8, &.{target}),
            .remote = pkg.remote,
            .packages = try a.dupe([]const u8, &.{pkg.id}),
            .pins = if (pin.arch != null or pin.branch != null) try a.dupe(FlatpakPin, &.{pin}) else &.{},
        });
    }
}

fn addFlatpakIgnore(a: std.mem.Allocator, ignores: *std.ArrayList(FlatpakIgnore), entry: FlatpakIgnore) !void {
    try validateUsers(entry.users);
    for (entry.users) |user| {
        var copy = entry;
        copy.users = try a.dupe([]const u8, &.{canonicalUser(user)});
        try ignores.append(a, copy);
    }
}

fn flatten(a: std.mem.Allocator, raw: Input) !Manifest {
    const entries = raw.pkgs.list orelse return error.EmptyManifest;
    var value: Manifest = .{ .pkgbuild = raw.pkgbuild };
    var repo: std.ArrayList(Package) = .empty;
    var aur: std.ArrayList(Package) = .empty;
    var local: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    var flatpak: std.ArrayList(FlatpakSource) = .empty;
    var flatpak_ignored: std.ArrayList(FlatpakIgnore) = .empty;
    var images: std.ArrayList(AppImagePackage) = .empty;
    for (entries) |entry| {
        const kind = try validateEntry(entry);
        switch (kind) {
            .alpm, .repo, .aur, .pkgbuild => {
                const name = entry.name.?;
                if (entry.ignore) {
                    try ignored.append(a, name);
                } else switch (kind) {
                    .repo => try repo.append(a, .{ .name = name, .from = entry.repository }),
                    .aur => try aur.append(a, .{ .name = name, .from = entry.url }),
                    .pkgbuild => try local.append(a, name),
                    else => unreachable,
                }
            },
            .flatpak => {
                const users = entry.users orelse default_users;
                if (entry.ignore) {
                    try addFlatpakIgnore(a, &flatpak_ignored, .{ .id = entry.id.?, .users = users, .remote = entry.remote, .arch = entry.arch, .branch = entry.branch });
                } else {
                    try addFlatpakPackage(a, &flatpak, .{ .id = entry.id.?, .users = users, .remote = entry.remote orelse "flathub", .arch = entry.arch, .branch = entry.branch });
                }
            },
            .appimage => try images.append(a, .{
                .name = entry.name.?,
                .users = entry.users orelse default_users,
                .ignore = entry.ignore,
                .source = entry.source,
                .url = entry.url,
                .github = entry.github,
                .asset = entry.asset,
                .sha256 = entry.sha256,
            }),
        }
    }
    if (raw.alpm != null or repo.items.len + aur.items.len + local.items.len + ignored.items.len != 0) {
        var alpm: Alpm = .{ .prune = if (raw.alpm) |config| config.prune else .{} };
        if (raw.alpm == null and repo.items.len + aur.items.len + local.items.len == 0) alpm.prune.enabled = false;
        alpm.ignore = ignored.items;
        for (repo.items) |*package| {
            if (std.mem.indexOfScalar(u8, package.name, '/')) |slash| {
                const source = package.name[0..slash];
                if (package.from) |origin| if (!eql(origin, source)) return error.ConflictingPackageOrigin;
                package.from = source;
                package.name = package.name[slash + 1 ..];
            }
        }
        alpm.repo = .{ .packages = repo.items };
        const urls: ?[]const []const u8 = if (raw.alpm) |config| if (config.aur) |source| source.urls else null else null;
        for (aur.items) |*package| if (package.from) |origin| {
            package.from = std.mem.trim(u8, origin, " \t\r\n");
        };
        alpm.aur = .{ .packages = aur.items, .urls = urls };
        alpm.pkgbuild = .{ .packages = local.items };
        value.alpm = alpm;
    }
    {
        var config: Flatpak = .{ .prune = if (raw.flatpak) |settings| settings.prune else true };
        config.sources = flatpak.items;
        config.ignores = flatpak_ignored.items;
        value.flatpak = config;
    }
    {
        var config: AppImage = .{ .prune = if (raw.appimage) |settings| settings.prune else true };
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
    var reader = toml.Parser(Input).init(allocator);
    defer reader.deinit();
    reader.options.disallow_unknown_fields = true;
    const raw = try reader.parseString(content);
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
        for (alpm.ignore) |name| if (containsPackage(repo, name) or containsPackage(aur, name) or contains(local, name)) return error.DuplicatePackage;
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
            for (group.pins, 0..) |pin, pin_index| {
                if (!contains(group.packages, pin.id)) return error.InvalidFlatpakPin;
                if (pin.arch) |arch| if (!token(arch)) return error.InvalidFlatpakPin;
                if (pin.branch) |branch| if (!token(branch)) return error.InvalidFlatpakPin;
                for (group.pins[0..pin_index]) |previous| if (eql(previous.id, pin.id)) return error.DuplicatePackage;
            }
            for (flatpak.sources[0..index]) |previous| {
                if (!eql(group.users[0], previous.users[0])) continue;
                if (eql(group.remote, previous.remote)) return error.DuplicateFlatpakSource;
                for (group.packages) |id| if (contains(previous.packages, id)) return error.ConflictingFlatpakOrigin;
            }
        }
        for (flatpak.ignores, 0..) |entry, index| {
            try validateUsers(entry.users);
            if (!token(entry.id) or std.mem.count(u8, entry.id, ".") < 2) return error.InvalidFlatpakId;
            if (entry.remote) |remote| if (!token(remote)) return error.InvalidFlatpakRemote;
            if (entry.arch) |arch| if (!token(arch)) return error.InvalidFlatpakPin;
            if (entry.branch) |branch| if (!token(branch)) return error.InvalidFlatpakPin;
            for (flatpak.sources) |group| if (eql(group.users[0], entry.users[0]) and contains(group.packages, entry.id)) return error.DuplicatePackage;
            for (flatpak.ignores[0..index]) |previous| if (eql(previous.users[0], entry.users[0]) and eql(previous.id, entry.id)) return error.DuplicatePackage;
        }
    }
    if (manifest.appimage) |appimage| {
        for (appimage.packages, 0..) |package, index| {
            if (!token(package.name)) return error.InvalidPackageName;
            try validateUsers(package.users);
            for (appimage.packages[0..index]) |previous| if (eql(previous.name, package.name) and eql(previous.users[0], package.users[0])) return error.DuplicatePackage;
            const count = @as(u8, @intFromBool(package.source != null)) + @as(u8, @intFromBool(package.url != null)) + @as(u8, @intFromBool(package.github != null));
            if (count > 1 or (!package.ignore and count != 1)) return error.AppImageRequiresOneSource;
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

// A regression that accidentally accepts an invalid manifest should report
// the assertion failure without also leaking the successfully parsed arenas.
fn expectParseError(expected: anyerror, a: std.mem.Allocator, content: []const u8) !void {
    const result = parse(a, content);
    defer {
        if (result) |parsed| parsed.deinit() else |_| {}
    }
    try std.testing.expectError(expected, result);
}

test "package list defaults to enabled pruning for every declared backend" {
    const allocator = std.testing.allocator;
    const parsed = try parse(allocator,
        \\[pkgs]
        \\list = [
        \\  {from="repo",name="linux",repository="core"},
        \\  {from="aur",name="demo-git"},
        \\  {from="pkgbuild",name="custom"},
        \\  {from="flatpak",id="org.mozilla.firefox"},
        \\  {from="appimage",name="demo",url="https://example.org/demo.AppImage"},
        \\]
        \\[pkgbuild]
        \\paths=["../pkgbuilds"]
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.value.alpm.?.prune.enabled);
    try std.testing.expect(!parsed.value.alpm.?.prune.keep_optional_dependencies);
    try std.testing.expectEqualStrings("linux", parsed.value.alpm.?.repo.?.packages[0].name);
    try std.testing.expectEqualStrings("custom", parsed.value.alpm.?.pkgbuild.?.packages[0]);
    try std.testing.expect(parsed.value.flatpak.?.prune);
    try std.testing.expect(parsed.value.appimage.?.prune);
}

test "manifest rejects invalid or destructive empty declarations" {
    const a = std.testing.allocator;
    try expectParseError(error.UnknownField, a, "[alpm]\nprun=true");
    try expectParseError(error.EmptyAlpmPrune, a, "[alpm.prune]\nenabled=true\n[pkgs]\nlist=[]");
    try expectParseError(error.EmptyManifest, a, "[pkgs]\n");
    try expectParseError(error.EmptyManifest, a, "[alpm.prune]\nenabled=false");
    try expectParseError(error.EmptyManifest, a, "[flatpak]\nprune=true");
    try expectParseError(error.EmptyManifest, a, "[appimage]\nprune=true");
    try expectParseError(error.EmptyManifest, a, "[pkgbuild]\npaths=['../pkgbuilds']");
    try expectParseError(error.UnknownField, a, "[appimage]\nprune_users=['system']");
    try expectParseError(error.DuplicatePackage, a, "[pkgs]\nlist=[{from='repo',name='demo'},{from='aur',name='demo'}]");
    try expectParseError(error.MissingPkgbuildPaths, a, "[pkgs]\nlist=[{from='pkgbuild',name='demo'}]");
}

test "blank or comment-only manifests cannot authorize pruning" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", " \n\t", "# no package list\n" }) |content| {
        if (parse(a, content)) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "retired category and prune-table syntax is rejected rather than ignored" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "pkgs=[{from='repo',name='linux'}]",
        "[pkgs]\nboot=[{from='repo',name='linux'}]",
        "[[pkgs.boot]]\nrepo=['linux']",
        "pkgs.boot=[{from='repo',name='linux'}]",
        "[pkgs]\nlist=[{from='repo',name='linux'}]\n[flatpak.prune]\nenabled=false",
        "[pkgs]\nlist=[{from='repo',name='linux'}]\n[appimage.prune]\nusers=['system']",
        "[pkgs]\nlist=[{from='repo',name='linux'}]\n[alpm.repo]\npackages=['git']",
    }) |old| {
        if (parse(a, old)) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "application users expand independently and canonicalize root to system" {
    const a = std.testing.allocator;
    const parsed = try parse(a,
        \\[pkgs]
        \\list=[
        \\  {from="flatpak",id="org.example.App",users=["root","bluewy","jason"]},
        \\  {from="appimage",name="demo",url="https://example.org/demo.AppImage",users=["system","bluewy"]},
        \\  {from="flatpak",id="org.example.Other",users=["bluewy"]},
        \\]
    );
    defer parsed.deinit();
    const groups = parsed.value.flatpak.?.sources;
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    try std.testing.expectEqualStrings("system", groups[0].users[0]);
    try std.testing.expectEqualStrings("bluewy", groups[1].users[0]);
    try std.testing.expectEqual(@as(usize, 2), groups[1].packages.len);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.appimage.?.packages.len);
    try expectParseError(error.DuplicateApplicationUser, a, "[pkgs]\nlist=[{from='flatpak',id='org.example.App',users=['root','system']}]");
    try expectParseError(error.EmptyApplicationUsers, a, "[pkgs]\nlist=[{from='appimage',name='demo',url='https://example.org/demo.AppImage',users=[]}]");
}

test "ordered AUR URLs and per-package origins coexist in the package list" {
    const a = std.testing.allocator;
    const parsed = try parse(a,
        \\[pkgs]
        \\list=[
        \\  {from="aur",name="ordinary"},
        \\  {from="aur",name="pinned",url="https://other.example"},
        \\  {from="repo",name="linux",repository="core"},
        \\  {from="repo",name="mesa",repository="extra"},
        \\  {from="aur",name="custom",url="https://first.example"},
        \\  {from="aur",name="another"},
        \\]
        \\[alpm.aur]
        \\urls=["https://first.example","https://aur.archlinux.org"]
    );
    defer parsed.deinit();
    const alpm = parsed.value.alpm.?;
    try std.testing.expectEqualStrings("https://first.example", alpm.aur.?.urls.?[0]);
    try std.testing.expectEqualStrings("https://other.example", alpm.aur.?.packages[1].from.?);
    try std.testing.expectEqualStrings("core", alpm.repo.?.packages[0].from.?);
    try std.testing.expectEqualStrings("extra", alpm.repo.?.packages[1].from.?);
    try expectParseError(error.InvalidAurUrl, a, "[pkgs]\nlist=[{from='aur',name='demo',url='https://a|https://b'}]");
    try expectParseError(error.DuplicatePackage, a, "[pkgs]\nlist=[{from='repo',name='extra/demo'},{from='repo',name='demo',repository='core'}]");
}

test "canonical package list retains source-specific overrides and independent application targets" {
    const a = std.testing.allocator;
    const parsed = try parse(a,
        \\[pkgs]
        \\list = [
        \\  # boot
        \\  { from = "repo", name = "linux", repository = "core" },
        \\  { from = "aur", name = "demo-git", url = "https://other.example" },
        \\  # desktop & media
        \\  { from = "pkgbuild", name = "custom" },
        \\  { from = "alpm", name = "manual-native", ignore = true },
        \\  { from = "aur", name = "manual-git", ignore = true },
        \\  { from = "flatpak", id = "org.example.App", remote = "flathub", users = ["system"], branch = "stable", arch = "x86_64" },
        \\  { from = "flatpak", id = "org.example.App", users = ["bluewy"], ignore = true },
        \\  { from = "appimage", name = "demo", github = "owner/project", asset = "*AppImage", users = ["system"] },
        \\  { from = "appimage", name = "demo", users = ["bluewy"], ignore = true },
        \\]
        \\[alpm.aur]
        \\urls = ["https://first.example", "https://aur.archlinux.org"]
        \\[pkgbuild]
        \\paths = ["../pkgbuilds"]
    );
    defer parsed.deinit();
    const alpm = parsed.value.alpm.?;
    try std.testing.expectEqualStrings("core", alpm.repo.?.packages[0].from.?);
    try std.testing.expectEqualStrings("https://other.example", alpm.aur.?.packages[0].from.?);
    try std.testing.expectEqualStrings("https://first.example", alpm.aur.?.urls.?[0]);
    try std.testing.expectEqualStrings("custom", alpm.pkgbuild.?.packages[0]);
    try std.testing.expectEqual(@as(usize, 1), alpm.aur.?.packages.len);
    try std.testing.expect(contains(alpm.ignore, "manual-native") and contains(alpm.ignore, "manual-git"));
    const flatpak = parsed.value.flatpak.?;
    try std.testing.expectEqual(@as(usize, 1), flatpak.sources.len);
    try std.testing.expectEqualStrings("stable", flatpak.sources[0].pins[0].branch.?);
    try std.testing.expectEqualStrings("x86_64", flatpak.sources[0].pins[0].arch.?);
    try std.testing.expectEqualStrings("bluewy", flatpak.ignores[0].users[0]);
    try std.testing.expect(flatpak.ignores[0].remote == null);
    const images = parsed.value.appimage.?.packages;
    try std.testing.expectEqualStrings("owner/project", images[0].github.?);
    try std.testing.expect(images[1].ignore and images[1].github == null);
}

test "explicit pruning switches override defaults and omitted applications reconcile system scope" {
    const a = std.testing.allocator;
    const parsed = try parse(a,
        \\[alpm.prune]
        \\enabled=false
        \\[flatpak]
        \\prune=false
        \\[appimage]
        \\prune=false
        \\[pkgs]
        \\list=[
        \\  {from="repo", name="linux"},
        \\  {from="flatpak", id="org.example.App"},
        \\  {from="appimage", name="demo", url="https://example.org/demo.AppImage"},
        \\]
    );
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.alpm.?.prune.enabled);
    try std.testing.expect(!parsed.value.flatpak.?.prune);
    try std.testing.expect(!parsed.value.appimage.?.prune);
    const native_only = try parse(a, "[pkgs]\nlist=[{from='repo',name='linux'}]");
    defer native_only.deinit();
    try std.testing.expect(native_only.value.alpm.?.prune.enabled);
    try std.testing.expect(native_only.value.flatpak.?.prune);
    try std.testing.expectEqual(@as(usize, 0), native_only.value.flatpak.?.sources.len);
    try std.testing.expect(native_only.value.appimage.?.prune);
    try std.testing.expectEqual(@as(usize, 0), native_only.value.appimage.?.packages.len);
    const empty = try parse(a, "[pkgs]\nlist=[]");
    defer empty.deinit();
    try std.testing.expect(empty.value.alpm == null);
    try std.testing.expect(empty.value.flatpak.?.prune and empty.value.appimage.?.prune);
    const disabled = try parse(a, "[flatpak]\nprune=false\n[appimage]\nprune=false\n[pkgs]\nlist=[]");
    defer disabled.deinit();
    try std.testing.expect(!disabled.value.flatpak.?.prune and !disabled.value.appimage.?.prune);
}

test "canonical ignored declarations never require a build recipe or download source" {
    const a = std.testing.allocator;
    const parsed = try parse(a,
        \\[pkgs]
        \\list = [
        \\  { from = "pkgbuild", name = "custom", ignore = true },
        \\  { from = "flatpak", id = "org.example.App", users = ["root", "bluewy"], ignore = true },
        \\  { from = "appimage", name = "manual", ignore = true },
        \\]
    );
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.alpm.?.prune.enabled);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.alpm.?.pkgbuild.?.packages.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.flatpak.?.sources.len);
    try std.testing.expectEqualStrings("system", parsed.value.flatpak.?.ignores[0].users[0]);
    try std.testing.expect(parsed.value.appimage.?.packages[0].ignore);
}

test "canonical application entries default to the system target" {
    const parsed = try parse(std.testing.allocator,
        \\[pkgs]
        \\list = [
        \\  { from = "flatpak", id = "org.example.App" },
        \\  { from = "flatpak", id = "org.example.Ignored", ignore = true },
        \\  { from = "appimage", name = "demo", url = "https://example.org/demo.AppImage" },
        \\  { from = "appimage", name = "ignored", ignore = true },
        \\]
    );
    defer parsed.deinit();
    const flatpak = parsed.value.flatpak.?;
    try std.testing.expectEqualStrings("system", flatpak.sources[0].users[0]);
    try std.testing.expectEqualStrings("system", flatpak.ignores[0].users[0]);
    for (parsed.value.appimage.?.packages) |image| {
        try std.testing.expectEqual(@as(usize, 1), image.users.len);
        try std.testing.expectEqualStrings("system", image.users[0]);
    }
}

test "canonical entries reject invalid sources, mismatched properties and conflicting policies" {
    const a = std.testing.allocator;
    try expectParseError(error.InvalidPackageSource, a, "[pkgs]\nlist=[{from='unknown',name='demo'}]");
    try expectParseError(error.AlpmRequiresIgnore, a, "[pkgs]\nlist=[{from='alpm',name='demo'}]");
    try expectParseError(error.InvalidPackageSourceProperty, a, "[pkgs]\nlist=[{from='repo',name='demo',url='https://example.org'}]");
    try expectParseError(error.InvalidPackageIdentifier, a, "[pkgs]\nlist=[{from='flatpak',name='demo'}]");
    try expectParseError(error.InvalidFlatpakPin, a, "[pkgs]\nlist=[{from='flatpak',id='org.example.App',branch='--bad'}]");
    try expectParseError(error.AppImageRequiresOneSource, a, "[pkgs]\nlist=[{from='appimage',name='demo'}]");
    try expectParseError(error.DuplicatePackage, a, "[pkgs]\nlist=[{from='repo',name='demo'},{from='alpm',name='demo',ignore=true}]");
    try expectParseError(error.DuplicatePackage, a, "[pkgs]\nlist=[{from='flatpak',id='org.example.App'},{from='flatpak',id='org.example.App',ignore=true}]");
    try expectParseError(error.DuplicatePackage, a, "[pkgs]\nlist=[{from='appimage',name='demo',url='https://example.org/demo'},{from='appimage',name='demo',ignore=true}]");
    try expectParseError(error.EmptyAlpmPrune, a, "[pkgs]\nlist=[{from='alpm',name='demo',ignore=true}]\n[alpm.prune]\nenabled=true");
}
