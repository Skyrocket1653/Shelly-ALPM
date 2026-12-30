// Source-oriented public grammar. The old action/type catalog is retained as
// the internal operation ABI (including UI and elevated child processes).
const std = @import("std");
const spec = @import("spec.zig");
const parser = @import("parser.zig");
const types = @import("catalog/types.zig");

const Route = struct {
    path: []const u8,
    operation: []const u8,
    implicit: []const parser.ParsedOption = &.{},
    arguments: ?[]const spec.Argument = null,
    description: ?[]const u8 = null,
    exclude: []const []const u8 = &.{},
    scoped: []const []const u8 = &.{},
};

const query = &.{types.requiredArgument("query", "Installed package name or search term")};
const exact = &.{types.requiredArgument("package", "Exact package name")};
const packages = &.{types.repeatedArgument("packages", 1, "Package names")};
const version_options = [_]spec.Option{types.flag("--json", &.{"-j"}, "Output version and automation capabilities as JSON")};
const help_arguments = [_]spec.Argument{types.repeatedArgument("command", 0, "Command path to display help for")};
const shell = &.{spec.Argument{ .name = "shell", .minimumArity = 1, .maximumArity = 1, .description = "Shell completion format", .choices = &.{ "bash", "fish", "zsh" } }};
fn flag(comptime name: []const u8) []const parser.ParsedOption {
    return &.{.{ .name = name, .value = "true" }};
}

// These options belong to the native local builder; do not forward them to AUR.
const local_build_overrides = [_]spec.Option{
    types.flag("--prefer-repo-deps", &.{}, "Prefer repository dependencies for local PKGBUILD builds"),
    .{ .name = "--compression-level", .type = "string", .minimumArity = 1, .choices = &.{ "1", "2", "3", "4", "5" }, .description = "Select archive compression preset for local PKGBUILD builds" },
};

const force_build_options = [_]spec.Option{
    types.stringOption("--rebuild", &.{}, "Rebuild named packages even when current (repeat or separate names with |; AUR/PKGBUILD only)", false),
    types.stringOption("--clean-build", &.{}, "Rebuild named AUR/PKGBUILD packages in a fresh work directory (repeat or separate names with |)", false),
    types.stringOption("--redownload", &.{}, "Rebuild named AUR/PKGBUILD packages with fresh sources (repeat or separate names with |)", false),
};
const force_reinstall_option = types.stringOption("--reinstall", &.{}, "Reinstall named repository, Flatpak or AppImage packages even when current (repeat or separate names with |)", false);
const direct_build_options = [_]spec.Option{
    types.flag("--clean-build", &.{}, "Use a fresh work directory for the requested recipes"),
    types.flag("--redownload", &.{}, "Acquire fresh remote sources for a build or --updpkgsums without using the download cache"),
};

const backend_selection: spec.Option = .{ .name = "--backends", .type = "string", .minimumArity = 1, .choices = &.{ "alpm", "repo", "aur", "pkgbuild", "flatpak", "appimage" }, .description = "Select sources (repeat or separate with commas; alpm selects repo, aur and pkgbuild)" };

const routes = [_]Route{
    .{ .path = "alpm build", .operation = "build build", .description = "Build an installable package from a PKGBUILD.", .scoped = &.{ "--no-confirm", "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "alpm uninstall", .operation = "remove standard", .arguments = packages, .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "alpm downgrade", .operation = "downgrade standard", .scoped = &.{ "--no-confirm", "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm resolve", .operation = "resolve resolve", .scoped = &.{ "--json", "--config", "--aur-url" } },
    .{ .path = "alpm clean", .operation = "purify standard", .scoped = &.{ "--no-confirm", "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm query list", .operation = "list standard", .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm query info", .operation = "search standard", .description = "Show exact metadata for an installed ALPM package.", .implicit = &.{ .{ .name = "--installed", .value = "true" }, .{ .name = "--detail", .value = "true" } }, .arguments = exact, .exclude = &.{ "--available", "--local", "--repos", "--group", "--installed", "--detail" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm query search", .operation = "search standard", .description = "Search locally installed ALPM packages.", .implicit = flag("--installed"), .arguments = query, .exclude = &.{ "--available", "--local", "--repos", "--group", "--installed", "--detail" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm ignore list", .operation = "mark ignore", .description = "List ignored packages.", .implicit = flag("--list"), .arguments = &.{}, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm ignore clear", .operation = "mark ignore", .description = "Clear all ignored package marks.", .implicit = flag("--clear"), .arguments = &.{}, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm ignore mark", .operation = "mark ignore", .description = "Mark packages to be ignored.", .implicit = flag("--add"), .arguments = packages, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm ignore unmark", .operation = "mark ignore", .description = "Remove ignored package marks.", .implicit = flag("--remove"), .arguments = packages, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm hold list", .operation = "mark hold", .description = "List held packages.", .implicit = flag("--list"), .arguments = &.{}, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "alpm hold clear", .operation = "mark hold", .description = "Clear all held package marks.", .implicit = flag("--clear"), .arguments = &.{}, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm hold mark", .operation = "mark hold", .description = "Mark packages to be held.", .implicit = flag("--add"), .arguments = packages, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm hold unmark", .operation = "mark hold", .description = "Remove held package marks.", .implicit = flag("--remove"), .arguments = packages, .exclude = &.{ "--list", "--add", "--remove", "--clear" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "alpm mark explicit", .operation = "mark explicit", .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "alpm mark dependency", .operation = "mark dependency", .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "repo install", .operation = "install standard", .arguments = packages, .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "repo search", .operation = "search standard", .description = "Search packages in configured ALPM repositories.", .exclude = &.{ "--installed", "--available", "--detail", "--local", "--repos", "--explicit", "--depends" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "repo info", .operation = "search standard", .description = "Show exact repository package metadata.", .implicit = flag("--detail"), .arguments = exact, .exclude = &.{ "--installed", "--available", "--detail", "--local", "--repos", "--group", "--explicit", "--depends", "--limit", "--page", "--names-only" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "repo sync", .operation = "sync standard", .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "repo update list", .operation = "list-updates standard", .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "repo update run", .operation = "upgrade standard", .exclude = &.{"--all"}, .scoped = &.{ "--no-confirm", "--ui-mode", "--config" } },
    .{ .path = "repo config add", .operation = "utility repository", .description = "Add a configured package repository.", .implicit = flag("--add"), .arguments = &.{ types.requiredArgument("name", "Repository name"), types.requiredArgument("url", "Repository server URL") }, .exclude = &.{ "--add", "--remove", "--list" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "repo config remove", .operation = "utility repository", .description = "Remove a configured package repository.", .implicit = flag("--remove"), .arguments = &.{types.requiredArgument("name", "Repository name")}, .exclude = &.{ "--add", "--remove", "--list" }, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "repo config list", .operation = "utility repository", .description = "List configured package repositories.", .implicit = flag("--list"), .arguments = &.{}, .exclude = &.{ "--add", "--remove", "--list", "--no-sync", "--lsign-key", "--signing-key" }, .scoped = &.{ "--json", "--ui-mode", "--config" } },
    .{ .path = "aur install", .operation = "install aur", .arguments = packages, .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur uninstall", .operation = "remove aur", .arguments = packages, .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur search", .operation = "search aur", .exclude = &.{"--detail"}, .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur info", .operation = "search aur", .description = "Show exact AUR package metadata.", .implicit = flag("--detail"), .arguments = exact, .exclude = &.{ "--detail", "--pkgbuild", "--scan-pkgbuild", "--standard" }, .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur query list", .operation = "list aur", .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur query info", .operation = "list aur", .description = "Show exact metadata for an installed AUR package.", .implicit = flag("--query-exact"), .arguments = exact, .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur query search", .operation = "list aur", .description = "Search installed AUR packages.", .implicit = flag("--query-search"), .arguments = query, .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur update list", .operation = "list-updates aur", .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur update run", .operation = "upgrade aur", .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "aur update packages", .operation = "update aur", .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "all update list", .operation = "list-updates all", .scoped = &.{ "--json", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "all update run", .operation = "upgrade all", .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url", "--auto-confirm-cache-clean", "--disable-cache-clean", "--disable-appimage-update-check", "--disable-flatpak-update-check" } },
    .{ .path = "flatpak install", .operation = "install flatpak", .exclude = &.{"--repair"}, .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "flatpak uninstall", .operation = "remove flatpak", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "flatpak search", .operation = "search flatpak", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "flatpak sync", .operation = "sync flatpak", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "flatpak run", .operation = "run flatpak", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "flatpak repair", .operation = "install flatpak", .description = "Repair installed Flatpak applications.", .implicit = flag("--repair"), .exclude = &.{ "--repair", "--bundle", "--ref-file" }, .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "flatpak clean", .operation = "purify flatpak", .scoped = &.{ "--no-confirm", "--json", "--ui-mode" } },
    .{ .path = "flatpak query list", .operation = "list flatpak", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "flatpak query search", .operation = "list flatpak", .description = "Search installed Flatpak applications.", .implicit = flag("--query-search"), .arguments = query, .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "flatpak update list", .operation = "list-updates flatpak", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "flatpak update run", .operation = "upgrade flatpak", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "flatpak update packages", .operation = "update flatpak", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "appimage config", .operation = "config appimage", .scoped = &.{"--ui-mode"} },
    .{ .path = "appimage install", .operation = "install appimage", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "appimage uninstall", .operation = "remove appimage", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "appimage sync", .operation = "sync appimage", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "appimage run", .operation = "run appimage", .scoped = &.{"--ui-mode"} },
    .{ .path = "appimage query list", .operation = "list appimage", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "appimage update list", .operation = "list-updates appimage", .scoped = &.{ "--json", "--ui-mode" } },
    .{ .path = "appimage update run", .operation = "upgrade appimage", .scoped = &.{ "--no-confirm", "--ui-mode" } },
    .{ .path = "utils repair permissions", .operation = "utility utility", .description = "Repair ownership of Shelly directories.", .implicit = flag("--fix-permissions"), .arguments = &.{}, .scoped = &.{"--ui-mode"} },
    .{ .path = "utils repair db", .operation = "utility utility", .description = "Repair the local ALPM package database.", .implicit = flag("--repair-db"), .arguments = &.{}, .scoped = &.{ "--ui-mode", "--config" } },
    .{ .path = "utils docs", .operation = "utility utility", .description = "Generate the CLI reference as Markdown.", .implicit = flag("--docs"), .arguments = &.{} },
    .{ .path = "utils completions", .operation = "utility utility", .description = "Generate shell completions.", .arguments = shell },
    .{ .path = "utils pacfiles list", .operation = "utility utility", .description = "List pending pacfiles.", .implicit = &.{ .{ .name = "--pacfiles", .value = "true" }, .{ .name = "--output", .value = "true" } }, .scoped = &.{ "--json", "--config" } },
    .{ .path = "utils pacfiles manage", .operation = "utility utility", .description = "Interactively manage pending pacfiles.", .implicit = flag("--pacfiles"), .scoped = &.{ "--no-confirm", "--config" } },
    .{ .path = "utils backup export", .operation = "backup utility", .description = "Export a backup of explicitly installed packages as TOML.", .implicit = flag("--export"), .exclude = &.{ "--export", "--import" }, .scoped = &.{ "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "utils backup import", .operation = "backup utility", .description = "Install packages from a TOML backup.", .implicit = flag("--import"), .exclude = &.{ "--export", "--import" }, .scoped = &.{ "--no-confirm", "--ui-mode", "--config", "--aur-url" } },
    .{ .path = "news", .operation = "news standard", .scoped = &.{ "--json", "--ui-mode" } },
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn load(allocator: std.mem.Allocator, legacy: *const spec.Manifest) !spec.Manifest {
    var commands: std.ArrayList(spec.Command) = .empty;
    var root = legacy.root().*;
    root.description = "Shelly — unified package management by source.";
    root.arguments = &.{};
    root.hasAction = false;
    // Help is the only public root option and the only inherited option.
    const help_options = [_]spec.Option{
        types.voidOption("--help", &.{ "-h", "-?" }, "Print help", true, true),
    };
    root.options = try allocator.dupe(spec.Option, &help_options);
    try commands.append(allocator, root);

    try add(allocator, &commands, "version", .{
        .path = "version",
        .name = "version",
        .parentPath = null,
        .description = "Print version information and automation capabilities.",
        .hidden = false,
        .isBranch = false,
        .hasAction = true,
        .aliases = &.{},
        .arguments = &.{},
        .options = &version_options,
    });
    for (routes) |route| {
        const operation = try std.fmt.allocPrint(allocator, "shelly {s}", .{route.operation});
        const target = legacy.findByPath(operation) orelse continue; // feature-disabled variants
        var item = target.*;
        if (route.arguments) |arguments| item.arguments = arguments;
        if (route.description) |description| item.description = description;
        var options: std.ArrayList(spec.Option) = .empty;
        for (target.options) |option| {
            if (eql(route.path, "utils pacfiles list") and
                (eql(option.name, "--backup") or eql(option.name, "--threeway") or eql(option.name, "--sudo") or eql(option.name, "--cachedir") or eql(option.name, "--diff-program") or eql(option.name, "--merge-program"))) continue;
            if (eql(route.operation, "utility utility")) {
                if (!std.mem.startsWith(u8, route.path, "utils pacfiles ")) continue;
                if (eql(option.name, "--pacfiles") or eql(option.name, "--output") or eql(option.name, "--fix-permissions") or eql(option.name, "--repair-db") or eql(option.name, "--docs") or eql(option.name, "--completions")) continue;
            }
            var excluded = false;
            for (route.exclude) |name| if (eql(name, option.name)) {
                excluded = true;
                break;
            };
            if (!excluded) {
                var exposed = option;
                if (eql(option.name, "--required-by")) exposed.aliases = &.{"--required-by-column"};
                if (eql(option.name, "--optional-for")) exposed.aliases = &.{"--optional-for-column"};
                if (eql(option.name, "--explicitOnly")) exposed.aliases = &.{ "--explicit-only", "-e" };
                if (eql(option.name, "--dependencyOnly")) exposed.aliases = &.{ "--dependency-only", "-d" };
                try options.append(allocator, exposed);
            }
        }
        if (std.mem.indexOf(u8, route.path, " query ") != null or
            std.mem.endsWith(u8, route.path, " search") or
            std.mem.endsWith(u8, route.path, " info") or
            std.mem.endsWith(u8, route.path, " update list"))
        {
            try options.append(allocator, types.flag("--long", &.{}, "Emit complete metadata as pretty-printed JSON"));
            try options.append(allocator, types.flag("--raw", &.{}, "Emit compact metadata JSON without table formatting"));
        }
        if (eql(route.path, "all update list") or eql(route.path, "all update run")) {
            try options.append(allocator, backend_selection);
            try options.append(allocator, types.flag("--no-pkgbuild", &.{}, "Skip local PKGBUILD updates"));
        }
        if (eql(route.path, "aur update run") or eql(route.path, "aur update list") or eql(route.path, "all update run") or eql(route.path, "all update list"))
            try options.appendSlice(allocator, &force_build_options);
        if (eql(route.path, "repo update run") or eql(route.path, "repo update list") or eql(route.path, "all update run") or eql(route.path, "all update list"))
            try options.append(allocator, types.stringOption("--reinstall", &.{}, "Reinstall named installed repository packages as part of a full system upgrade (repeat or separate names with |)", false));
        if (eql(route.path, "all update run")) {
            try options.appendSlice(allocator, &local_build_overrides);
            try options.append(allocator, types.flag("--check", &.{}, "Run check() for AUR and local PKGBUILD builds"));
            try options.append(allocator, types.flag("--sign", &.{}, "Sign AUR and local PKGBUILD packages"));
            try options.append(allocator, types.flag("--nosign", &.{}, "Do not sign AUR and local PKGBUILD packages"));
            try options.append(allocator, types.flag("--reviewed", &.{"-r"}, "Treat local PKGBUILD recipes as reviewed; does not approve AUR reviews"));
            try options.append(allocator, types.flag("--rebuild-untracked", &.{}, "Rebuild local recipes without a verified install baseline"));
            try options.append(allocator, types.flag("--no-check", &.{}, "Skip check() for AUR and local PKGBUILD builds"));
        }
        item.options = try scopedOptions(allocator, legacy, options.items, route.scoped);
        try add(allocator, &commands, route.path, item);
    }
    for (legacy.commands) |command| {
        if (!command.hasAction or command.isBranch or eql(command.path, "shelly config appimage")) continue;
        for ([_][]const u8{ "shelly config ", "shelly keyring ", "shelly repo-db " }) |prefix| {
            if (!std.mem.startsWith(u8, command.path, prefix)) continue;
            var item = command;
            const names: []const []const u8 = if (eql(command.path, "shelly config list"))
                &.{ "--json", "--ui-mode" }
            else if (std.mem.startsWith(u8, command.path, "shelly config "))
                &.{"--ui-mode"}
            else if (std.mem.startsWith(u8, command.path, "shelly keyring "))
                &.{ "--config", "--ui-mode" }
            else if (eql(command.path, "shelly repo-db list"))
                &.{"--json"}
            else
                &.{};
            if (eql(command.path, "shelly config set"))
                item.description = "Set a configuration key (including table_style: grid, compact, rounded, ascii, plain).";
            item.options = try scopedOptions(allocator, legacy, command.options, names);
            try add(allocator, &commands, command.path["shelly ".len..], item);
        }
    }
    const manifest_options = comptime [_]spec.Option{
        types.stringOption("--manifest", &.{}, "Path to the declarative TOML manifest", false),
    };
    const status_options = comptime manifest_options ++ [_]spec.Option{
        types.flag("--no-prune", &.{}, "Do not plan removal of undeclared packages, including system Flatpaks and managed AppImages"),
        backend_selection,
    };
    const build_overrides = comptime [_]spec.Option{
        types.flag("--check", &.{}, "Run check() for AUR and local PKGBUILD builds"),
        types.flag("--sign", &.{}, "Sign AUR and local PKGBUILD packages"),
        types.flag("--nosign", &.{}, "Do not sign AUR and local PKGBUILD packages"),
    };
    const rebuild_options = comptime status_options ++ build_overrides ++ local_build_overrides ++ [_]spec.Option{
        types.flag("--dry-run", &.{}, "Show the reconciliation plan without changes"),
        types.flag("--no-check", &.{}, "Skip check() for AUR and local PKGBUILD builds"),
        types.flag("--reviewed", &.{"-r"}, "Treat local PKGBUILD recipes as reviewed; does not approve AUR reviews"),
    };
    const dec_update_options = comptime manifest_options ++ [_]spec.Option{ force_build_options[0], force_build_options[1] } ++ [_]spec.Option{
        types.stringOption("--redownload", &.{}, "Rebuild AUR/PKGBUILD or reinstall remote AppImage packages with fresh downloads (repeat or separate names with |)", false),
        force_reinstall_option,
        backend_selection,
        types.flag("--no-devel", &.{}, "Skip moving Git revision update checks"),
    };
    const dec_update_run_options = comptime dec_update_options ++ build_overrides ++ local_build_overrides ++ [_]spec.Option{
        types.flag("--no-check", &.{}, "Skip check() for AUR and local PKGBUILD builds"),
        types.flag("--reviewed", &.{"-r"}, "Treat local PKGBUILD recipes as reviewed; does not approve AUR reviews"),
        types.flag("--rebuild-untracked", &.{}, "Rebuild local recipes without a verified install baseline"),
    };
    const declarative = comptime [_]struct {
        path: []const u8,
        description: []const u8,
        options: []const spec.Option = &.{},
        scoped: []const []const u8 = &.{},
    }{
        .{ .path = "dec rebuild", .description = "Reconcile installed packages, pruning undeclared system applications by default.", .options = &rebuild_options, .scoped = &.{ "--no-confirm", "--json", "--config", "--aur-url" } },
        .{ .path = "dec status", .description = "Preview manifest reconciliation, including default system application pruning.", .options = &status_options, .scoped = &.{ "--json", "--config", "--aur-url" } },
        .{ .path = "dec update list", .description = "Preview updates for the manifest's managed package sources.", .options = &dec_update_options, .scoped = &.{ "--json", "--config", "--aur-url" } },
        .{ .path = "dec update run", .description = "Update managed packages without pruning or installing missing declarations.", .options = &dec_update_run_options, .scoped = &.{ "--no-confirm", "--config", "--aur-url" } },
        .{ .path = "dec export", .description = "Export installed package state as TOML to standard output.", .scoped = &.{"--config"} },
        .{ .path = "dec config init", .description = "Initialize a new manifest from installed packages without overwriting an existing file.", .options = &manifest_options, .scoped = &.{"--config"} },
        .{ .path = "dec config path", .description = "Show the selected manifest path.", .options = &manifest_options },
        .{ .path = "dec config show", .description = "Display the selected manifest.", .options = &manifest_options },
        .{ .path = "dec config validate", .description = "Validate the selected manifest without changing packages.", .options = &manifest_options },
    };
    for (declarative) |entry| {
        try add(allocator, &commands, entry.path, .{
            .path = entry.path,
            .name = entry.path,
            .parentPath = null,
            .description = entry.description,
            .hidden = false,
            .isBranch = false,
            .hasAction = true,
            .aliases = &.{},
            .arguments = &.{},
            .options = try scopedOptions(allocator, legacy, entry.options, entry.scoped),
        });
    }

    const local_commands = comptime [_]struct {
        path: []const u8,
        description: []const u8,
        arguments: []const spec.Argument = &.{},
        scoped: []const []const u8 = &.{},
        options: []const spec.Option = &.{},
    }{
        .{ .path = "pkgbuild path add", .description = "Register a directory of local package recipes.", .arguments = &.{types.requiredArgument("directory", "Directory containing PKGBUILD directories")} },
        .{ .path = "pkgbuild path remove", .description = "Unregister a recipe directory without removing packages.", .arguments = &.{types.requiredArgument("directory", "Registered directory")} },
        .{ .path = "pkgbuild path list", .description = "List registered recipe directories.", .scoped = &.{"--json"} },
        .{ .path = "pkgbuild list", .description = "List packages available from local recipes.", .scoped = &.{"--json"} },
        .{ .path = "pkgbuild search", .description = "Search local recipes by package name.", .arguments = query, .scoped = &.{"--json"} },
        .{ .path = "pkgbuild install", .description = "Build and install local packages.", .arguments = packages, .scoped = &.{ "--no-confirm", "--config", "--aur-url" }, .options = &(build_overrides ++ local_build_overrides ++ direct_build_options ++ [_]spec.Option{ types.flag("--no-check", &.{}, "Skip the package check() function"), types.flag("--reviewed", &.{"-r"}, "Treat local PKGBUILD recipes as reviewed") }) },
        .{ .path = "pkgbuild update list", .description = "Check installed local recipes for updates.", .scoped = &.{ "--json", "--config" }, .options = &(force_build_options ++ [_]spec.Option{types.flag("--no-devel", &.{}, "Skip moving Git revision checks")}) },
        .{ .path = "pkgbuild update run", .description = "Build and install available local updates.", .scoped = &.{ "--no-confirm", "--config", "--aur-url" }, .options = &(build_overrides ++ local_build_overrides ++ force_build_options ++ [_]spec.Option{ types.flag("--no-check", &.{}, "Skip the package check() function"), types.flag("--no-devel", &.{}, "Skip moving Git revision checks"), types.flag("--reviewed", &.{"-r"}, "Treat local PKGBUILD recipes as reviewed"), types.flag("--rebuild-untracked", &.{}, "Rebuild local recipes without a verified install baseline") }) },
    };
    for (local_commands) |entry| try add(allocator, &commands, entry.path, .{
        .path = entry.path,
        .name = entry.path,
        .parentPath = null,
        .description = entry.description,
        .hidden = false,
        .isBranch = false,
        .hasAction = true,
        .aliases = &.{},
        .arguments = entry.arguments,
        .options = try scopedOptions(allocator, legacy, entry.options, entry.scoped),
    });

    // Every command group exposes the same built-in help action.
    const operation_count = commands.items.len;
    for (0..operation_count) |index| {
        const parent = commands.items[index];
        if (!parent.isBranch or parent.hidden) continue;
        try commands.append(allocator, .{
            .path = try std.fmt.allocPrint(allocator, "{s} help", .{parent.path}),
            .name = "help",
            .parentPath = parent.path,
            .description = "Print help for this command or a subcommand.",
            .hidden = false,
            .isBranch = false,
            .hasAction = false,
            .aliases = &.{},
            .arguments = &help_arguments,
            .options = &.{},
        });
    }
    var result = legacy.*;
    result.commands = try commands.toOwnedSlice(allocator);
    result.commandCount = result.commands.len;
    result.leafCommandCount = 0;
    for (result.commands) |command| if (command.hasAction) {
        result.leafCommandCount += 1;
    };
    result.source_first = true;
    return result;
}

/// Reuse legacy definitions without inheriting their global scope.
fn scopedOptions(allocator: std.mem.Allocator, legacy: *const spec.Manifest, local: []const spec.Option, names: []const []const u8) ![]const spec.Option {
    var options: std.ArrayList(spec.Option) = .empty;
    try options.appendSlice(allocator, local);
    for (names) |name| {
        var exists = false;
        for (options.items) |existing| if (eql(existing.name, name)) {
            exists = true;
            break;
        };
        if (exists) continue;
        var option = (legacy.findOption(legacy.root(), name) orelse return error.InvalidCatalog).*;
        option.recursive = false;
        var aliases: std.ArrayList([]const u8) = .empty;
        for (option.aliases) |alias| {
            if (eql(name, "--ui-mode")) continue;
            for (options.items) |existing| {
                if (existing.matches(alias)) break;
            } else try aliases.append(allocator, alias);
        }
        option.aliases = try aliases.toOwnedSlice(allocator);
        if (eql(name, "--aur-url")) {
            option.name = "--aur-urls";
            option.aliases = &.{};
        }
        try options.append(allocator, option);
    }
    return options.toOwnedSlice(allocator);
}

fn add(allocator: std.mem.Allocator, commands: *std.ArrayList(spec.Command), relative: []const u8, target: spec.Command) !void {
    var parent: []const u8 = "shelly";
    var tokens = std.mem.splitScalar(u8, relative, ' ');
    while (tokens.next()) |token| {
        const path = try std.fmt.allocPrint(allocator, "{s} {s}", .{ parent, token });
        const last = tokens.peek() == null;
        var exists = false;
        for (commands.items) |command| if (eql(command.path, path)) {
            exists = true;
            break;
        };
        if (!exists) {
            var item: spec.Command = if (last) target else .{
                .path = path,
                .name = token,
                .parentPath = parent,
                .description = branchDescription(path, token),
                .hidden = false,
                .isBranch = true,
                .hasAction = false,
                .aliases = &.{},
                .arguments = &.{},
                .options = &.{},
            };
            // A route may be assembled from temporary arrays in load().
            // The returned catalog must own its argument/option descriptors.
            item.arguments = try allocator.dupe(spec.Argument, item.arguments);
            item.options = try allocator.dupe(spec.Option, item.options);
            item.path = path;
            item.name = token;
            item.parentPath = parent;
            if (eql(path, "shelly utils")) item.aliases = &.{"util"};
            item.actionCode = null;
            item.typeCode = null;
            item.aliasTypeCodes = &.{};
            item.bareActionCode = false;
            item.defaultForAction = false;
            try commands.append(allocator, item);
        }
        parent = path;
    }
}

fn branchDescription(path: []const u8, name: []const u8) ?[]const u8 {
    if (eql(path, "shelly dec config")) return "Manage the declarative TOML manifest.";
    if (eql(path, "shelly repo config")) return "Manage configured package repositories.";
    const descriptions = .{
        .{ "alpm", "Manage locally installed ALPM packages and builds." },
        .{ "repo", "Manage packages from configured ALPM repositories." },
        .{ "aur", "Manage Arch User Repository packages." },
        .{ "flatpak", "Manage Flatpak applications." },
        .{ "appimage", "Manage AppImage applications." },
        .{ "all", "Manage packages across supported sources." },
        .{ "dec", "Manage packages declaratively." },
        .{ "pkgbuild", "Manage local PKGBUILD collections." },
        .{ "config", "Manage Shelly configuration." },
        .{ "keyring", "Manage package and source signing keys." },
        .{ "repo-db", "Manage pacman repository databases." },
        .{ "utils", "Run maintenance and developer utilities." },
        .{ "query", "Query installed packages." },
        .{ "update", "Check for and apply updates." },
        .{ "ignore", "Manage ignored packages." },
        .{ "hold", "Manage held packages." },
        .{ "mark", "Change package installation reasons." },
        .{ "repair", "Repair system or Shelly state." },
        .{ "pacfiles", "Inspect and manage pacfiles." },
        .{ "backup", "Import or export package backups." },
    };
    inline for (descriptions) |entry| {
        if (eql(name, entry[0])) return entry[1];
    }
    return null;
}

pub fn translate(allocator: std.mem.Allocator, legacy: *const spec.Manifest, invocation: parser.Invocation) !parser.Invocation {
    var result = invocation;
    for (invocation.options) |option| {
        if ((eql(option.name, "--long") or eql(option.name, "--raw")) and
            !eql(option.value orelse "true", "false")) result.globals.json = true;
    }
    const relative = invocation.command.path["shelly ".len..];
    if (std.mem.startsWith(u8, relative, "dec ") or std.mem.startsWith(u8, relative, "pkgbuild ")) return result;
    for (routes) |route| {
        if (!eql(relative, route.path)) continue;
        const path = try std.fmt.allocPrint(allocator, "shelly {s}", .{route.operation});
        result.command = legacy.findByPath(path) orelse return error.InvalidCatalog;
        var options: std.ArrayList(parser.ParsedOption) = .empty;
        try options.appendSlice(allocator, invocation.options);
        try options.appendSlice(allocator, route.implicit);
        if (eql(relative, "utils completions")) {
            if (invocation.positionals.len != 1) return error.MissingShell;
            try options.append(allocator, .{ .name = "--completions", .value = invocation.positionals[0] });
            result.positionals = &.{};
        }
        result.options = try options.toOwnedSlice(allocator);
        return result;
    }
    result.command = legacy.findByPath(invocation.command.path) orelse return error.InvalidCatalog;
    return result;
}

test "fork grammar resolves nested routes and injects action flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try spec.Manifest.load(allocator);
    const manifest = try load(allocator, &legacy);
    const parsed = try parser.parse(allocator, &manifest, &.{ "alpm", "ignore", "mark", "linux" });
    try std.testing.expect(parsed == .dispatch);
    const translated = try translate(allocator, &legacy, parsed.dispatch);
    try std.testing.expectEqualStrings("shelly mark ignore", translated.command.path);
    try std.testing.expectEqualStrings("--add", translated.options[0].name);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "alpm", "ignore", "mark" })) == .failure);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "alpm", "ignore", "list", "--clear" })) == .failure);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{"firefox"})) == .failure);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{"-Syu"})) == .failure);
    const declarative = try parser.parse(allocator, &manifest, &.{ "dec", "config", "validate", "--manifest", "./test.toml" });
    try std.testing.expect(declarative == .dispatch);
    try std.testing.expectEqualStrings("shelly dec config validate", declarative.dispatch.command.path);
    try std.testing.expectEqualStrings("./test.toml", declarative.dispatch.options[0].value.?);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{})) == .help);
}

test "fork grammar scopes modifiers in parsing, help and completions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try spec.Manifest.load(allocator);
    const manifest = try load(allocator, &legacy);
    const install = manifest.findByPath("shelly repo install").?;
    const search = manifest.findByPath("shelly repo search").?;
    try std.testing.expect(manifest.findOption(install, "--no-confirm") != null);
    try std.testing.expect(manifest.findOption(search, "--no-confirm") == null);
    try std.testing.expect(manifest.findOption(manifest.root(), "--no-confirm") == null);
    try std.testing.expect(manifest.findOption(manifest.findByPath("shelly repo").?, "--no-confirm") == null);
    const accepted = try parser.parse(allocator, &manifest, &.{ "repo", "install", "--no-confirm", "minecraft" });
    try std.testing.expect(accepted == .dispatch);
    try std.testing.expect(accepted.dispatch.globals.no_confirm);
    const translated = try translate(allocator, &legacy, accepted.dispatch);
    try std.testing.expect(translated.globals.no_confirm);
    const rejected = [_][]const []const u8{
        &.{"--no-confirm"},
        &.{"--version"},
        &.{"-V"},
        &.{"--json"},
        &.{"/?"},
        &.{"/h"},
        &.{ "version", "--no-confirm" },
        &.{ "version", "unexpected" },
        &.{ "--no-confirm", "repo", "install", "minecraft" },
        &.{ "repo", "--no-confirm", "install", "minecraft" },
        &.{ "repo", "search", "minecraft", "--no-confirm" },
        &.{ "repo", "search", "minecraft", "--aur-urls", "https://example.org" },
        &.{ "repo", "search", "--config", "--json" },
        &.{ "repo", "search", "--installed", "minecraft" },
        &.{ "utils", "docs", "--json" },
        &.{ "--json", "repo", "search", "minecraft" },
        &.{ "--version", "repo", "search", "minecraft" },
        &.{ "--", "repo", "install", "minecraft" },
    };
    for (rejected) |args| try std.testing.expect((try parser.parse(allocator, &manifest, args)) == .failure);
    for ([_][]const u8{ "--help", "-h", "-?" }) |alias| {
        try std.testing.expect((try parser.parse(allocator, &manifest, &.{alias})) == .help);
        try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "version", alias })) == .help);
    }
    const version = try parser.parse(allocator, &manifest, &.{ "version", "--json" });
    try std.testing.expect(version == .dispatch);
    try std.testing.expect(version.dispatch.globals.json);
    try std.testing.expectEqualStrings("shelly version", version.dispatch.command.path);
    const aur = try parser.parse(allocator, &manifest, &.{ "aur", "search", "minecraft", "--aur-urls", "https://example.org", "--json" });
    try std.testing.expect(aur == .dispatch);
    try std.testing.expect(aur.dispatch.globals.json);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "repo", "update" })) == .help);

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try @import("help.zig").render(allocator, &manifest, manifest.root(), &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "--no-confirm") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "--json") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "--version") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "Usage: shelly [OPTIONS] <COMMAND>") != null);
    output.writer.end = 0;
    try @import("help.zig").render(allocator, &manifest, manifest.findByPath("shelly alpm build").?, &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "Usage: shelly alpm build [OPTIONS] [PKGBUILD]") != null);
    output.writer.end = 0;
    try @import("help.zig").render(allocator, &manifest, install, &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "--no-confirm") != null);
    output.writer.end = 0;
    try @import("help.zig").render(allocator, &manifest, search, &output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "--no-confirm") == null);
    output.writer.end = 0;
    try @import("source_completions.zig").render(&manifest, .bash, &output.writer);
    const completions = output.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, completions, "'help alpm build') candidates='--help") != null);
    const install_line = std.mem.indexOf(u8, completions, "'repo install') candidates='").?;
    const search_line = std.mem.indexOf(u8, completions, "'repo search') candidates='").?;
    try std.testing.expect(std.mem.indexOf(u8, completions[install_line .. install_line + std.mem.indexOfScalar(u8, completions[install_line..], '\n').?], "--no-confirm") != null);
    try std.testing.expect(std.mem.indexOf(u8, completions[search_line .. search_line + std.mem.indexOfScalar(u8, completions[search_line..], '\n').?], "--no-confirm") == null);
}

test "fork grammar declarative commands have distinct operation-specific modifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try spec.Manifest.load(allocator);
    const manifest = try load(allocator, &legacy);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{"dec"})) == .help);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "dec", "config" })) == .help);
    const rebuild = try parser.parse(allocator, &manifest, &.{ "dec", "rebuild", "--no-confirm", "--backends", "alpm", "--manifest", "./manifest.toml" });
    try std.testing.expect(rebuild == .dispatch);
    try std.testing.expect(rebuild.dispatch.globals.no_confirm);
    const translated = try translate(allocator, &legacy, rebuild.dispatch);
    try std.testing.expectEqualStrings("shelly dec rebuild", translated.command.path);
    try std.testing.expect(translated.globals.no_confirm);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "dec", "status", "--json", "--no-prune" })) == .dispatch);
    try std.testing.expect((try parser.parse(allocator, &manifest, &.{ "dec", "rebuild", "--dry-run" })) == .dispatch);
    const rejected = [_][]const []const u8{
        &.{ "system", "rebuild" },
        &.{ "dec", "--no-confirm", "rebuild" },
        &.{ "dec", "plan" },
        &.{ "dec", "status", "--no-confirm" },
        &.{ "dec", "status", "--dry-run" },
        &.{ "dec", "config", "validate", "--json" },
        &.{ "dec", "config", "show", "--backends", "alpm" },
        &.{ "dec", "export", "--manifest", "./manifest.toml" },
    };
    for (rejected) |args| try std.testing.expect((try parser.parse(allocator, &manifest, args)) == .failure);
}

test "fork grammar help is available on every public command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try spec.Manifest.load(allocator);
    const manifest = try load(allocator, &legacy);
    for (manifest.commands) |*command| {
        if (command.hidden or eql(command.name, "help")) continue;
        var path = std.mem.tokenizeScalar(u8, command.path, ' ');
        _ = path.next();
        var args: std.ArrayList([]const u8) = .empty;
        while (path.next()) |token| try args.append(allocator, token);
        for ([_][]const u8{ "--help", "-h", "-?" }) |flag_name| {
            try args.append(allocator, flag_name);
            const outcome = try parser.parse(allocator, &manifest, args.items);
            try std.testing.expect(outcome == .help);
            try std.testing.expectEqualStrings(command.path, outcome.help.path);
            _ = args.pop();
        }
    }

    const examples = [_]struct { args: []const []const u8, path: []const u8 }{
        .{ .args = &.{"help"}, .path = "shelly" },
        .{ .args = &.{ "help", "alpm", "build" }, .path = "shelly alpm build" },
        .{ .args = &.{ "alpm", "help", "build" }, .path = "shelly alpm build" },
        .{ .args = &.{ "repo", "install", "--help", "--does-not-exist" }, .path = "shelly repo install" },
        .{ .args = &.{ "--help", "repo", "install" }, .path = "shelly" },
        .{ .args = &.{ "util", "docs", "--help" }, .path = "shelly utils docs" },
        .{ .args = &.{ "help", "help" }, .path = "shelly help" },
    };
    for (examples) |example| {
        const outcome = try parser.parse(allocator, &manifest, example.args);
        try std.testing.expect(outcome == .help);
        try std.testing.expectEqualStrings(example.path, outcome.help.path);
    }
    const invalid = [_][]const []const u8{
        &.{ "help", "unknown" },
        &.{ "repo", "install", "--unknown" },
        &.{ "repo", "install", "--config", "--help" },
        &.{ "repo", "install", "--help=true" },
        &.{ "repo", "install", "--unknown", "--help" },
    };
    for (invalid) |args| try std.testing.expect((try parser.parse(allocator, &manifest, args)) == .failure);
    const literal = try parser.parse(allocator, &manifest, &.{ "repo", "install", "--", "--help" });
    try std.testing.expect(literal == .dispatch);
    try std.testing.expectEqualStrings("--help", literal.dispatch.positionals[0]);
}

test "local PKGBUILD commands have command-scoped flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try spec.Manifest.load(a);
    const manifest = try load(a, &legacy);
    try std.testing.expect((try parser.parse(a, &manifest, &.{"pkgbuild"})) == .help);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "path", "add" })) == .failure);
    const install = try parser.parse(a, &manifest, &.{ "pkgbuild", "install", "demo", "--no-confirm", "--no-check" });
    try std.testing.expect(install == .dispatch and install.dispatch.globals.no_confirm);
    const translated = try translate(a, &legacy, install.dispatch);
    try std.testing.expectEqualStrings("shelly pkgbuild install", translated.command.path);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "list", "--no-confirm" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "update", "list", "--no-check" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "install", "demo", "--reviewed", "--check", "--nosign" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "update", "run", "--reviewed" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "install", "demo", "--prefer-repo-deps", "--compression-level", "3" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "update", "run", "--compression-level", "6" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "all", "update", "run", "--prefer-repo-deps" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "aur", "update", "run", "--prefer-repo-deps" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "update", "list", "--json" })) == .dispatch);
}

test "declarative update grammar separates plan and mutation flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try spec.Manifest.load(a);
    const manifest = try load(a, &legacy);
    const list = try parser.parse(a, &manifest, &.{ "dec", "update", "list", "--json", "--backends", "alpm" });
    try std.testing.expect(list == .dispatch and list.dispatch.globals.json);
    const run = try parser.parse(a, &manifest, &.{ "dec", "update", "run", "--manifest", "./manifest.toml", "--no-confirm", "--rebuild-untracked" });
    try std.testing.expect(run == .dispatch and run.dispatch.globals.no_confirm);
    const translated = try translate(a, &legacy, run.dispatch);
    try std.testing.expectEqualStrings("shelly dec update run", translated.command.path);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "update", "list", "--no-confirm" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "update", "run", "--no-prune" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "update", "run", "--reviewed", "--check", "--sign" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "rebuild", "--reviewed", "--no-check", "--aur-urls", "https://example.org" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "update", "list", "--reviewed" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "all", "update", "run", "--rebuild-untracked", "--no-check", "--nosign" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "all", "update", "list", "--rebuild-untracked" })) == .failure);
}

test "ordered URL and backend lists accept mixed repeated options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try spec.Manifest.load(a);
    const manifest = try load(a, &legacy);
    const result = try parser.parse(a, &manifest, &.{ "dec", "update", "run", "--backends=aur,repo", "--backends", "flatpak", "--aur-urls=https://one.example|https://two.example", "--aur-urls", "https://three.example" });
    try std.testing.expect(result == .dispatch);
    try std.testing.expect(parser.backendSelected(&result.dispatch, "aur"));
    try std.testing.expect(parser.backendSelected(&result.dispatch, "repo"));
    try std.testing.expect(parser.backendSelected(&result.dispatch, "flatpak"));
    try std.testing.expect(!parser.backendSelected(&result.dispatch, "pkgbuild"));
    for (result.dispatch.options) |option| if (eql(option.name, "--aur-urls")) {
        try std.testing.expectEqualStrings("https://one.example|https://two.example|https://three.example", option.value.?);
    };
    const alias = try parser.parse(a, &manifest, &.{ "all", "update", "list", "--backends=alpm" });
    try std.testing.expect(alias == .dispatch);
    try std.testing.expect(parser.backendSelected(&alias.dispatch, "pkgbuild"));
    try std.testing.expect(!parser.backendSelected(&alias.dispatch, "flatpak"));
    for ([_][]const []const u8{
        &.{ "dec", "status", "--backend=aur" },
        &.{ "dec", "status", "--backends=aur,unknown" },
        &.{ "dec", "status", "--backends=aur," },
        &.{ "aur", "search", "demo", "--aur-url=https://one.example" },
        &.{ "aur", "search", "demo", "--aur-urls=https://one.example|" },
    }) |args| try std.testing.expect((try parser.parse(a, &manifest, args)) == .failure);
}

test "appimage configuration is scoped to the appimage backend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try spec.Manifest.load(a);
    const public = try load(a, &legacy);
    const result = try parser.parse(a, &public, &.{ "appimage", "config", "Editor", "--clear-args" });
    try std.testing.expect(result == .dispatch);
    const translated = try translate(a, &legacy, result.dispatch);
    try std.testing.expectEqualStrings("shelly config appimage", translated.command.path);
    try std.testing.expect(public.findByPath("shelly config appimage") == null);
}


test "package force options are scoped and accumulate ordered targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy = try spec.Manifest.load(a);
    const manifest = try load(a, &legacy);
    const parsed = try parser.parse(a, &manifest, &.{ "dec", "update", "run", "--rebuild=one|two", "--rebuild", "three", "--redownload=two" });
    try std.testing.expect(parsed == .dispatch);
    try std.testing.expectEqual(@as(usize, 2), parsed.dispatch.options.len);
    try std.testing.expectEqualStrings("one|two|three", parsed.dispatch.options[0].value.?);
    try std.testing.expectEqualStrings("two", parsed.dispatch.options[1].value.?);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "pkgbuild", "update", "run", "--rebuild=one||two" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "repo", "update", "run", "--rebuild=one" })) == .failure);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "alpm", "build", "--redownload" })) == .dispatch);
    try std.testing.expect((try parser.parse(a, &manifest, &.{ "dec", "status", "--rebuild=one" })) == .failure);
}
