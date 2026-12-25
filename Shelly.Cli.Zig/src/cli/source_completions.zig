const std = @import("std");
const spec = @import("spec.zig");
const Shell = @import("completions.zig").Shell;

pub fn render(manifest: *const spec.Manifest, shell: Shell, writer: *std.Io.Writer) !void {
    switch (shell) {
        .bash, .zsh => {
            if (shell == .zsh) try writer.writeAll("#compdef shelly\n_shelly() {\n  local prefix=${words[2,CURRENT-1]}\n  local candidates\n  case \"$prefix\" in\n") else try writer.writeAll("_shelly() {\n  local prefix=\"${COMP_WORDS[*]:1:COMP_CWORD-1}\"\n  local candidates\n  case \"$prefix\" in\n");
            for (manifest.commands) |command| {
                const relative = if (command.parentPath == null) "" else command.path["shelly ".len..];
                try writer.print("    '{s}') candidates='", .{relative});
                try words(manifest, command, writer);
                try writer.writeAll("' ;;\n");
            }
            try helpPaths(manifest, shell, writer);
            try writer.writeAll("  esac\n");
            if (shell == .zsh) try writer.writeAll("  compadd -- ${=candidates}\n}\n_shelly \"$@\"\n") else try writer.writeAll("  COMPREPLY=( $(compgen -W \"$candidates\" -- \"${COMP_WORDS[COMP_CWORD]}\") )\n}\ncomplete -F _shelly shelly\n");
        },
        .fish => {
            try writer.writeAll("function __shelly_source_path\n  test (string join ' ' (commandline -opc)[2..]) = \"$argv[1]\"\nend\n");
            for (manifest.commands) |command| {
                const relative = if (command.parentPath == null) "" else command.path["shelly ".len..];
                try writer.print("complete -c shelly -n '__shelly_source_path \"{s}\"' -a '", .{relative});
                try words(manifest, command, writer);
                try writer.writeAll("'\n");
            }
            try helpPaths(manifest, shell, writer);
        },
    }
}

fn words(manifest: *const spec.Manifest, command: spec.Command, writer: *std.Io.Writer) !void {
    if (std.mem.eql(u8, command.name, "help") and !command.hasAction) {
        try childWords(manifest, command.parentPath.?, writer);
    } else {
        try childWords(manifest, command.path, writer);
    }
    for (command.options) |option| if (!option.hidden) {
        try writer.print("{s} ", .{option.name});
        for (option.aliases) |alias| try writer.print("{s} ", .{alias});
    };
    if (command.parentPath != null) {
        for (manifest.root().options) |option| if (!option.hidden and option.recursive) {
            try writer.print("{s} ", .{option.name});
            for (option.aliases) |alias| try writer.print("{s} ", .{alias});
        };
    }
}


fn childWords(manifest: *const spec.Manifest, path: []const u8, writer: *std.Io.Writer) !void {
    for (manifest.commands) |child| {
        if (child.parentPath) |parent| {
            if (std.mem.eql(u8, parent, path) and !child.hidden)
                try writer.print("{s} ", .{child.name});
        }
    }
}

fn helpPaths(manifest: *const spec.Manifest, shell: Shell, writer: *std.Io.Writer) !void {
    for (manifest.commands) |help_command| {
        if (!std.mem.eql(u8, help_command.name, "help") or help_command.hasAction) continue;
        const parent = help_command.parentPath.?;
        for (manifest.commands) |target| {
            if (target.hidden or target.path.len <= parent.len or
                !std.mem.startsWith(u8, target.path, parent) or target.path[parent.len] != ' ') continue;
            const relative_help = help_command.path["shelly ".len..];
            const relative_target = target.path[parent.len + 1 ..];
            if (shell == .fish) {
                try writer.print("complete -c shelly -n '__shelly_source_path \"{s} {s}\"' -a '", .{ relative_help, relative_target });
            } else {
                try writer.print("    '{s} {s}') candidates='", .{ relative_help, relative_target });
            }
            try childWords(manifest, target.path, writer);
            for (manifest.root().options) |option| {
                if (option.hidden or !option.recursive) continue;
                try writer.print("{s} ", .{option.name});
                for (option.aliases) |alias| try writer.print("{s} ", .{alias});
            }
            try writer.writeAll(if (shell == .fish) "'\n" else "' ;;\n");
        }
    }
}
