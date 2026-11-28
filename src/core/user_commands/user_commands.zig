//! User-defined slash commands stored as markdown under `$FX_HOME/commands`.
//!
//! `<name>.md` becomes `/<name>`. The file body is the prompt; `$ARGUMENTS`,
//! `$@`, and `$<n>` for a positive index substitute the text typed after the
//! command. The catalog lives in the profile and is loaded once at startup.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");

pub const max_name_bytes = 64;
pub const max_file_bytes = 256 * 1024;
pub const max_expanded_bytes = 256 * 1024;
pub const max_commands = 256;
pub const max_problems = 256;
pub const max_description_bytes = 100;

pub const Command = struct {
    name: []u8,
    body: []u8,
    description: []u8,

    pub fn deinit(self: *Command, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.body);
        alloc.free(self.description);
    }
};

pub const Match = struct {
    command: *const Command,
    arguments: []const u8,
};

pub const Catalog = struct {
    commands: std.ArrayList(Command) = .empty,
    problems: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Catalog, alloc: std.mem.Allocator) void {
        for (self.commands.items) |*command| command.deinit(alloc);
        self.commands.deinit(alloc);
        for (self.problems.items) |problem| alloc.free(problem);
        self.problems.deinit(alloc);
        self.* = .{};
    }

    /// `is_reserved` receives a full command token such as `/statusline` and
    /// returns true when a built-in already owns it. Built-ins always win.
    pub fn load(
        alloc: std.mem.Allocator,
        is_reserved: *const fn ([]const u8) bool,
    ) !Catalog {
        var catalog: Catalog = .{};
        errdefer catalog.deinit(alloc);
        const home = io_mod.homeDir() orelse return catalog;
        const dir_path = try profile_paths.commandsDir(alloc, home);
        defer alloc.free(dir_path);
        var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{ .iterate = true }) catch return catalog;
        defer dir.close(io_mod.getIo());

        var iterator = dir.iterate();
        while (iterator.next(io_mod.getIo()) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const name = entry.name[0 .. entry.name.len - ".md".len];
            if (!validName(name)) {
                try catalog.note(alloc, entry.name, "skipped: a command name uses 1 to 64 letters, digits, -, or _");
                continue;
            }
            const token = try std.mem.concat(alloc, u8, &.{ "/", name });
            defer alloc.free(token);
            if (is_reserved(token)) {
                try catalog.note(alloc, token, "skipped: a built-in command owns this name");
                continue;
            }

            var file = io_mod.openExistingRegularFile(dir, entry.name, .read_only) catch {
                try catalog.note(alloc, token, "skipped: the file could not be opened");
                continue;
            };
            defer file.close(io_mod.getIo());
            const stat = file.stat(io_mod.getIo()) catch {
                try catalog.note(alloc, token, "skipped: the file could not be read");
                continue;
            };
            if (stat.size > max_file_bytes) {
                try catalog.note(alloc, token, "skipped: the file is too large");
                continue;
            }
            const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes) catch {
                try catalog.note(alloc, token, "skipped: the file could not be read");
                continue;
            };
            defer alloc.free(bytes);
            if (!std.unicode.utf8ValidateSlice(bytes)) {
                try catalog.note(alloc, token, "skipped: the file is not UTF-8");
                continue;
            }

            const owned_token = try alloc.dupe(u8, token);
            errdefer alloc.free(owned_token);
            const body = try alloc.dupe(u8, std.mem.trim(u8, bytes, " \t\r\n"));
            errdefer alloc.free(body);
            const description = try deriveDescription(alloc, body);
            errdefer alloc.free(description);
            if (catalog.commands.items.len >= max_commands) {
                alloc.free(description);
                alloc.free(body);
                alloc.free(owned_token);
                break;
            }
            try catalog.commands.append(alloc, .{
                .name = owned_token,
                .body = body,
                .description = description,
            });
        }
        sort_utils.sort(Command, catalog.commands.items, {}, lessThan);
        return catalog;
    }

    fn note(self: *Catalog, alloc: std.mem.Allocator, name: []const u8, why: []const u8) !void {
        if (self.problems.items.len >= max_problems) return;
        const message = try std.mem.concat(alloc, u8, &.{ name, ": ", why });
        errdefer alloc.free(message);
        try self.problems.append(alloc, message);
        debug_trace.logf("commands", "ignored {s}", .{message});
    }

    pub fn find(self: *const Catalog, token: []const u8) ?*const Command {
        for (self.commands.items) |*command| {
            if (std.mem.eql(u8, command.name, token)) return command;
        }
        return null;
    }

    /// Given composer text starting with `/name`, returns the matching command
    /// and the text after it. Returns null for built-ins and unknown names.
    pub fn resolve(self: *const Catalog, text: []const u8) ?Match {
        if (text.len == 0 or text[0] != '/') return null;
        var end: usize = 1;
        while (end < text.len and !std.ascii.isWhitespace(text[end])) : (end += 1) {}
        const command = self.find(text[0..end]) orelse return null;
        return .{ .command = command, .arguments = std.mem.trim(u8, text[end..], " \t\r\n") };
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn lessThan(_: void, a: Command, b: Command) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn deriveDescription(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    var line = body;
    while (line.len > 0) {
        const first_end = std.mem.findScalar(u8, line, '\n') orelse line.len;
        const candidate = std.mem.trim(u8, line[0..first_end], " \t\r#*-");
        if (candidate.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (candidate[0..@min(candidate.len, max_description_bytes)]) |byte| {
                try out.append(alloc, if (byte >= 0x20 and byte < 0x7f) byte else '?');
            }
            return out.toOwnedSlice(alloc);
        }
        line = if (first_end < line.len) line[first_end + 1 ..] else "";
    }
    return alloc.dupe(u8, "run a saved command");
}

/// Expands one command's placeholders. Returns an owned prompt; the caller
/// frees it. When no placeholder appears, arguments go on a new line so any
/// markdown file works with `/name arguments`.
pub fn expand(
    alloc: std.mem.Allocator,
    command: *const Command,
    arguments: []const u8,
) ![]u8 {
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(alloc);
    var parts = std.mem.tokenizeAny(u8, arguments, " \t\r\n");
    while (parts.next()) |word| try words.append(alloc, word);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    var substituted = false;
    while (index < command.body.len) {
        if (command.body[index] != '$') {
            try appendCapped(alloc, &out, command.body[index .. index + 1]);
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, command.body[index..], "$ARGUMENTS")) {
            try appendCapped(alloc, &out, arguments);
            substituted = true;
            index += "$ARGUMENTS".len;
            continue;
        }
        if (std.mem.startsWith(u8, command.body[index..], "$@")) {
            try appendCapped(alloc, &out, arguments);
            substituted = true;
            index += 2;
            continue;
        }
        if (index + 1 < command.body.len and std.ascii.isDigit(command.body[index + 1])) {
            var end = index + 1;
            while (end < command.body.len and std.ascii.isDigit(command.body[end])) : (end += 1) {}
            const number = std.fmt.parseInt(usize, command.body[index + 1 .. end], 10) catch 0;
            if (number > 0 and number <= words.items.len) try appendCapped(alloc, &out, words.items[number - 1]);
            substituted = true;
            index = end;
            continue;
        }
        try appendCapped(alloc, &out, "$");
        index += 1;
    }
    if (!substituted and arguments.len > 0) {
        try appendCapped(alloc, &out, "\n\n");
        try appendCapped(alloc, &out, arguments);
    }
    return out.toOwnedSlice(alloc);
}

fn appendCapped(alloc: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len > max_expanded_bytes -| out.items.len) return error.ExpandedTooLarge;
    try out.appendSlice(alloc, bytes);
}

test "expansion stops at a bounded size even with repeated placeholders" {
    const alloc = std.testing.allocator;
    var body: [600]u8 = undefined;
    for (0..300) |index| {
        body[index * 2] = '$';
        body[index * 2 + 1] = '@';
    }
    const arguments = try alloc.alloc(u8, 1000);
    defer alloc.free(arguments);
    @memset(arguments, 'x');
    const command: Command = .{
        .name = @constCast("/big"),
        .body = &body,
        .description = @constCast("big"),
    };
    try std.testing.expectError(error.ExpandedTooLarge, expand(alloc, &command, arguments));
}

test "user command names are bounded and safe" {
    try std.testing.expect(validName("review"));
    try std.testing.expect(validName("my-command_2"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName(".."));
    try std.testing.expect(!validName("a/b"));
}

test "user command placeholders substitute arguments and fall back to a new line" {
    const alloc = std.testing.allocator;
    const command: Command = .{
        .name = @constCast("/review"),
        .body = @constCast("Review $1 and $2.\nAll: $ARGUMENTS\nAll: $@\nMissing: $4\nKeep $OTHER."),
        .description = @constCast("review"),
    };
    const expanded = try expand(alloc, &command, "auth tokens carefully");
    defer alloc.free(expanded);
    try std.testing.expectEqualStrings(
        "Review auth and tokens.\nAll: auth tokens carefully\nAll: auth tokens carefully\nMissing: \nKeep $OTHER.",
        expanded,
    );

    const plain: Command = .{
        .name = @constCast("/review"),
        .body = @constCast("Review the code."),
        .description = @constCast("review"),
    };
    const appended = try expand(alloc, &plain, "focus on auth");
    defer alloc.free(appended);
    try std.testing.expectEqualStrings("Review the code.\n\nfocus on auth", appended);
}
