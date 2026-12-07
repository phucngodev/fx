const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const command_specs = @import("../slash_commands/command_specs.zig");

const Allocator = std.mem.Allocator;

pub const commands_dir_name = "commands";
pub const max_name_bytes = 64;
pub const max_file_bytes = 256 * 1024;
const max_commands = 256;
/// Bounds the token list that `$1`, `$2`, ... read from, so a huge pasted
/// argument list cannot make expansion allocate without limit (R3.7).
const max_positional_arguments = 65_536;
const extension = ".md";

pub const Command = struct {
    /// The slash token, such as `/review`.
    full_name: []u8,
    /// The first non-empty line, terminal-safe for the completion row.
    description: []u8,
    /// The whole markdown file, as read.
    prompt: []u8,
};

pub const Warning = struct {
    body: []u8,
};

pub const Runtime = struct {
    loaded: bool = false,
    commands: []Command = &.{},
    dynamic_specs: []command_specs.DynamicSlashSpec = &.{},
    combined_specs: []command_specs.PackedSlashSpec = &.{},
    warnings: []Warning = &.{},

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.freeContents(alloc);
        self.loaded = false;
    }

    fn freeContents(self: *Runtime, alloc: Allocator) void {
        if (self.combined_specs.len > 0) alloc.free(self.combined_specs);
        if (self.dynamic_specs.len > 0) alloc.free(self.dynamic_specs);
        for (self.commands) |command| freeCommand(alloc, command);
        if (self.commands.len > 0) alloc.free(self.commands);
        for (self.warnings) |warning| alloc.free(warning.body);
        if (self.warnings.len > 0) alloc.free(self.warnings);
        self.commands = &.{};
        self.dynamic_specs = &.{};
        self.combined_specs = &.{};
        self.warnings = &.{};
    }

    /// The registry command slice with custom commands appended after the
    /// built-ins, or null when no custom command loaded.
    pub fn combinedCommands(self: *const Runtime) ?[]const command_specs.PackedSlashSpec {
        if (self.combined_specs.len == 0) return null;
        return self.combined_specs;
    }

    /// Loads `$FX_HOME/commands` once. Call after the first frame so startup
    /// does not wait on the folder.
    pub fn load(
        self: *Runtime,
        alloc: Allocator,
        home: ?[]const u8,
        base_registry: command_specs.SlashRegistry,
    ) !void {
        if (self.loaded) return;
        const root = (try profile_paths.activeRoot(alloc, home)) orelse {
            self.loaded = true;
            return;
        };
        defer alloc.free(root);
        const dir_path = try std.Io.Dir.path.join(alloc, &.{ root, commands_dir_name });
        defer alloc.free(dir_path);
        try self.loadAt(alloc, dir_path, base_registry);
    }

    /// Loads commands from an explicit folder. The caller owns `dir_path`.
    pub fn loadAt(
        self: *Runtime,
        alloc: Allocator,
        dir_path: []const u8,
        base_registry: command_specs.SlashRegistry,
    ) !void {
        if (self.loaded) return;
        self.loaded = true;
        self.freeContents(alloc);

        var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => {
                var warnings: std.ArrayList(Warning) = .empty;
                errdefer freeWarningList(alloc, &warnings);
                try appendWarningFmt(alloc, &warnings, "Custom commands folder could not be read ({s}).", .{@errorName(err)});
                self.warnings = try warnings.toOwnedSlice(alloc);
                return;
            },
        };
        defer dir.close(io_mod.getIo());

        var commands: std.ArrayList(Command) = .empty;
        errdefer {
            for (commands.items) |command| freeCommand(alloc, command);
            commands.deinit(alloc);
        }
        var warnings: std.ArrayList(Warning) = .empty;
        errdefer freeWarningList(alloc, &warnings);

        var it = dir.iterate();
        while (true) {
            const entry = it.next(io_mod.getIo()) catch |err| {
                try appendWarningFmt(
                    alloc,
                    &warnings,
                    "Custom commands folder could not be read completely ({s}).",
                    .{@errorName(err)},
                );
                break;
            } orelse break;
            if (!std.mem.endsWith(u8, entry.name, extension)) continue;
            const base = entry.name[0 .. entry.name.len - extension.len];
            if (!validName(base)) {
                try appendWarningFmt(
                    alloc,
                    &warnings,
                    "Skipped custom command file \"{f}\": its name must be 1 to 64 ASCII letters, digits, - or _.",
                    .{text_utils.terminalSafeTextLine(entry.name)},
                );
                continue;
            }

            var name_buf: [max_name_bytes + 2]u8 = undefined;
            const full_name = std.mem.print(&name_buf, "/{s}", .{base}) catch continue;
            if (base_registry.lookup(full_name) != null) {
                try appendWarningFmt(
                    alloc,
                    &warnings,
                    "Skipped custom command {s}: a built-in command has that name.",
                    .{full_name},
                );
                continue;
            }
            if (commands.items.len >= max_commands) {
                try appendWarningFmt(
                    alloc,
                    &warnings,
                    "Skipped custom command {s}: at most {d} custom commands are loaded.",
                    .{ full_name, max_commands },
                );
                break;
            }

            var file = io_mod.openExistingReadOnlyRegularFile(dir, entry.name, .follow) catch |err| {
                switch (err) {
                    error.FileNotFound => continue,
                    else => {
                        try appendWarningFmt(
                            alloc,
                            &warnings,
                            "Skipped custom command {s}: the file could not be read ({s}).",
                            .{ full_name, @errorName(err) },
                        );
                        continue;
                    },
                }
            };
            defer file.close(io_mod.getIo());

            const data = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| {
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => try appendWarningFmt(
                        alloc,
                        &warnings,
                        "Skipped custom command {s}: the file is larger than {d} KiB.",
                        .{ full_name, max_file_bytes / 1024 },
                    ),
                    else => try appendWarningFmt(
                        alloc,
                        &warnings,
                        "Skipped custom command {s}: the file could not be read ({s}).",
                        .{ full_name, @errorName(err) },
                    ),
                }
                continue;
            };
            errdefer alloc.free(data);

            if (!std.unicode.utf8ValidateSlice(data)) {
                try appendWarningFmt(
                    alloc,
                    &warnings,
                    "Skipped custom command {s}: the file is not valid UTF-8.",
                    .{full_name},
                );
                alloc.free(data);
                continue;
            }

            const raw_description = try extractDescription(alloc, data);
            defer alloc.free(raw_description);
            const description = try sanitizeLine(alloc, raw_description);
            errdefer alloc.free(description);
            const owned_name = try alloc.dupe(u8, full_name);
            errdefer alloc.free(owned_name);

            try commands.append(alloc, .{
                .full_name = owned_name,
                .description = description,
                .prompt = data,
            });
        }

        sort_utils.sort(Command, commands.items, {}, struct {
            fn lessThan(_: void, lhs: Command, rhs: Command) bool {
                return std.mem.lessThan(u8, lhs.full_name, rhs.full_name);
            }
        }.lessThan);

        self.commands = try commands.toOwnedSlice(alloc);
        errdefer self.freeContents(alloc);
        self.warnings = try warnings.toOwnedSlice(alloc);
        try self.buildCombined(alloc, base_registry);
    }

    fn buildCombined(
        self: *Runtime,
        alloc: Allocator,
        base_registry: command_specs.SlashRegistry,
    ) !void {
        if (self.commands.len == 0) return;
        const dynamic_specs = try alloc.alloc(command_specs.DynamicSlashSpec, self.commands.len);
        errdefer alloc.free(dynamic_specs);
        for (self.commands, dynamic_specs) |command, *dynamic| {
            dynamic.* = .{
                .command = command.full_name,
                .help_entry = command.full_name,
                .description = command.description,
            };
        }

        const specs = try alloc.alloc(command_specs.PackedSlashSpec, base_registry.commands.len + dynamic_specs.len);
        errdefer alloc.free(specs);
        @memcpy(specs[0..base_registry.commands.len], base_registry.commands);
        for (dynamic_specs, specs[base_registry.commands.len..]) |*dynamic, *spec| {
            spec.* = .{
                .command = .{},
                .aliases = .{},
                .help_entry = .{},
                .completion_description = .{},
                .kind = .custom,
                .presentation_category = .extensions,
                .show_aliases_in_completion = false,
                .show_in_welcome = false,
                .has_args = true,
                .requires_args = false,
                .accepts_payload = true,
                .requires_prompt_credential = false,
                .dynamic = dynamic,
            };
        }
        self.dynamic_specs = dynamic_specs;
        self.combined_specs = specs;
    }

    pub fn takeWarnings(self: *Runtime) []Warning {
        const warnings = self.warnings;
        self.warnings = &.{};
        return warnings;
    }

    pub fn freeWarnings(alloc: Allocator, warnings: []Warning) void {
        for (warnings) |warning| alloc.free(warning.body);
        if (warnings.len > 0) alloc.free(warnings);
    }

    /// Finds a command by its slash token, such as `/review`.
    pub fn find(self: *const Runtime, token: []const u8) ?*const Command {
        for (self.commands) |*command| {
            if (std.mem.eql(u8, command.full_name, token)) return command;
        }
        return null;
    }

    /// Expands `input`, a submitted slash command such as `/review foo bar`,
    /// into the prompt its file defines. Returns null when no custom command
    /// has that name. The caller owns the returned bytes.
    pub fn expand(self: *const Runtime, alloc: Allocator, input: []const u8) !?[]u8 {
        const text = std.mem.trimStart(u8, input, " \t\r\n");
        const token_end = std.mem.findAny(u8, text, " \t\r\n") orelse text.len;
        const command = self.find(text[0..token_end]) orelse return null;
        const args = std.mem.trim(u8, text[token_end..], " \t\r\n");
        return try expandPrompt(alloc, command.prompt, args);
    }
};

fn freeCommand(alloc: Allocator, command: Command) void {
    alloc.free(command.full_name);
    alloc.free(command.description);
    alloc.free(command.prompt);
}

fn freeWarningList(alloc: Allocator, warnings: *std.ArrayList(Warning)) void {
    for (warnings.items) |warning| alloc.free(warning.body);
    warnings.deinit(alloc);
}

fn appendWarningFmt(
    alloc: Allocator,
    warnings: *std.ArrayList(Warning),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print(fmt, args);
    const body = try out.toOwnedSlice();
    errdefer alloc.free(body);
    try warnings.append(alloc, .{ .body = body });
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn extractDescription(alloc: Allocator, body: []const u8) ![]u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var start: usize = 0;
        while (start < line.len) : (start += 1) {
            switch (line[start]) {
                '#', '*', '-', ' ', '\t' => {},
                else => break,
            }
        }
        return try alloc.dupe(u8, std.mem.trimEnd(u8, line[start..], " \t\r"));
    }
    return try alloc.dupe(u8, "");
}

fn sanitizeLine(alloc: Allocator, raw: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("{f}", .{text_utils.terminalSafeTextLine(raw)});
    return try out.toOwnedSlice();
}

/// Replaces the placeholders in `template` with `args`, or appends `args`
/// after a blank line when the template has no recognised placeholder.
/// The caller owns the returned bytes.
pub fn expandPrompt(alloc: Allocator, template: []const u8, args: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var arg_words: ?std.ArrayList([]const u8) = null;
    defer if (arg_words) |*words| words.deinit(alloc);
    var has_placeholder = false;
    var index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        if (byte == '$' and index + 1 < template.len) {
            const next = template[index + 1];
            if (next == '@') {
                has_placeholder = true;
                try out.appendSlice(alloc, args);
                index += 2;
                continue;
            }
            if (std.ascii.isDigit(next)) {
                var end = index + 1;
                var number: usize = 0;
                var overflow = false;
                while (end < template.len and std.ascii.isDigit(template[end])) : (end += 1) {
                    const digit: usize = template[end] - '0';
                    if (number > (std.math.maxInt(usize) - digit) / 10) {
                        overflow = true;
                    } else {
                        number = number * 10 + digit;
                    }
                }
                if (!overflow and number > 0) {
                    has_placeholder = true;
                    if (arg_words == null) {
                        arg_words = .empty;
                        var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
                        while (words.next()) |word| {
                            if (arg_words.?.items.len >= max_positional_arguments) break;
                            try arg_words.?.append(alloc, word);
                        }
                    }
                    if (number <= arg_words.?.items.len) {
                        try out.appendSlice(alloc, arg_words.?.items[number - 1]);
                    }
                    index = end;
                    continue;
                }
            }
        }
        try out.append(alloc, byte);
        index += 1;
    }

    if (!has_placeholder and args.len > 0) {
        if (out.items.len > 0) {
            var newline_count: usize = 0;
            var cursor = out.items.len;
            while (cursor > 0 and out.items[cursor - 1] == '\n') {
                newline_count += 1;
                cursor -= 1;
                if (cursor > 0 and out.items[cursor - 1] == '\r') cursor -= 1;
            }
            if (newline_count == 0) {
                try out.appendSlice(alloc, "\n\n");
            } else if (newline_count == 1) {
                try out.append(alloc, '\n');
            }
        }
        try out.appendSlice(alloc, args);
    }
    return try out.toOwnedSlice(alloc);
}

const test_specs = [_]command_specs.SlashSpec{
    .{
        .kind = .status,
        .command = "/status",
        .help_entry = "/status",
        .completion_description = "show runtime configuration",
        .presentation_category = .general,
    },
};
const test_registry = command_specs.SlashRegistry.fromSpecs(test_specs[0..]);

fn writeTestFile(tmp: *std.testing.TmpDir, sub_path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = sub_path, .data = data });
}

test "custom command file names allow only 1 to 64 ASCII letters, digits, - and _" {
    try std.testing.expect(validName("review"));
    try std.testing.expect(validName("review-2_test"));
    try std.testing.expect(validName("A"));
    try std.testing.expect(validName("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("."));
    try std.testing.expect(!validName(".."));
    try std.testing.expect(!validName("a.b"));
    try std.testing.expect(!validName("a/b"));
    try std.testing.expect(!validName("a b"));
    try std.testing.expect(!validName("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!validName("caf\u{e9}"));
}

test "custom command placeholders expand $@ and positional arguments and leave unknown names literal" {
    const alloc = std.testing.allocator;
    const expanded = try expandPrompt(alloc, "Review $1 against $2. All: $@. Literal: $NAME $0 $$", "main feature extra words");
    defer alloc.free(expanded);
    try std.testing.expectEqualStrings(
        "Review main against feature. All: main feature extra words. Literal: $NAME $0 $$",
        expanded,
    );

    const missing = try expandPrompt(alloc, "one=$1 two=$2 three=$3", "alpha beta");
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("one=alpha two=beta three=", missing);

    const many = try expandPrompt(alloc, "$10", "1 2 3 4 5 6 7 8 9 ten eleven");
    defer alloc.free(many);
    try std.testing.expectEqualStrings("ten", many);

    const glued = try expandPrompt(alloc, "$1abc", "x");
    defer alloc.free(glued);
    try std.testing.expectEqualStrings("xabc", glued);
}

test "custom command arguments append after a blank line only without a placeholder" {
    const alloc = std.testing.allocator;

    const plain = try expandPrompt(alloc, "Review this change.", "src/main.zig");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("Review this change.\n\nsrc/main.zig", plain);

    const trailing_newline = try expandPrompt(alloc, "Review this change.\n", "src/main.zig");
    defer alloc.free(trailing_newline);
    try std.testing.expectEqualStrings("Review this change.\n\nsrc/main.zig", trailing_newline);

    const trailing_blank = try expandPrompt(alloc, "Review this change.\n\n", "src/main.zig");
    defer alloc.free(trailing_blank);
    try std.testing.expectEqualStrings("Review this change.\n\nsrc/main.zig", trailing_blank);

    const crlf = try expandPrompt(alloc, "Review this change.\r\n", "src/main.zig");
    defer alloc.free(crlf);
    try std.testing.expectEqualStrings("Review this change.\r\n\nsrc/main.zig", crlf);

    const crlf_blank = try expandPrompt(alloc, "Review this change.\r\n\r\n", "src/main.zig");
    defer alloc.free(crlf_blank);
    try std.testing.expectEqualStrings("Review this change.\r\n\r\nsrc/main.zig", crlf_blank);

    const empty_body = try expandPrompt(alloc, "", "src/main.zig");
    defer alloc.free(empty_body);
    try std.testing.expectEqualStrings("src/main.zig", empty_body);

    const no_args = try expandPrompt(alloc, "Review this change.\n", "");
    defer alloc.free(no_args);
    try std.testing.expectEqualStrings("Review this change.\n", no_args);

    const with_placeholder = try expandPrompt(alloc, "Review $@", "src/main.zig");
    defer alloc.free(with_placeholder);
    try std.testing.expectEqualStrings("Review src/main.zig", with_placeholder);
}

test "custom command description takes the first non-empty line without leading markers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, expected: []const u8 }{
        .{ .body = "# Review PR\n\nbody", .expected = "Review PR" },
        .{ .body = "\n  \n  ### Review PR  \r\nbody", .expected = "Review PR" },
        .{ .body = "* item", .expected = "item" },
        .{ .body = "- item", .expected = "item" },
        .{ .body = "  - # Title", .expected = "Title" },
        .{ .body = "no markers", .expected = "no markers" },
        .{ .body = "", .expected = "" },
    };
    for (cases) |case| {
        const description = try extractDescription(alloc, case.body);
        defer alloc.free(description);
        try std.testing.expectEqualStrings(case.expected, description);
    }
}

test "custom command load adds completions, skips built-ins and bad files with warnings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(&tmp, "commands/review.md", "# Review code\nReview $@");
    try writeTestFile(&tmp, "commands/note.md", "Write a note.");
    try writeTestFile(&tmp, "commands/status.md", "# Built-in name\nbody");
    try writeTestFile(&tmp, "commands/bad.name.md", "body");
    try writeTestFile(&tmp, "commands/binary.md", "\xff\xfe");
    try writeTestFile(&tmp, "commands/readme.txt", "not a command");
    const big = try alloc.alloc(u8, max_file_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'a');
    try writeTestFile(&tmp, "commands/big.md", big);

    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "commands");
    defer alloc.free(dir_path);

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.loadAt(alloc, dir_path, test_registry);

    try std.testing.expectEqual(@as(usize, 2), runtime.commands.len);
    try std.testing.expectEqualStrings("/note", runtime.commands[0].full_name);
    try std.testing.expectEqualStrings("/review", runtime.commands[1].full_name);
    try std.testing.expectEqual(@as(usize, 4), runtime.warnings.len);

    const registry = blk: {
        var attached = test_registry;
        attached.commands = runtime.combinedCommands().?;
        break :blk attached;
    };
    try std.testing.expectEqual(@as(usize, test_registry.commands.len + 2), registry.commands.len);
    try std.testing.expectEqual(command_specs.SlashKind.custom, registry.lookup("/review").?.kind);
    try std.testing.expectEqual(command_specs.SlashKind.status, registry.lookup("/status").?.kind);
    try std.testing.expectEqual(@as(usize, 1), command_specs.slashCompletionCount(registry, "/rev"));
    try std.testing.expectEqualStrings("/review", command_specs.nthSlashCompletion(registry, "/rev", 0).?);
    try std.testing.expectEqualStrings("Review code", command_specs.nthSlashCompletionDescription(registry, "/rev", 0).?);
    try std.testing.expectEqualStrings("/review", command_specs.firstSlashCompletion(registry, "/re").?);

    const prompt = (try runtime.expand(alloc, "/review src/main.zig")).?;
    defer alloc.free(prompt);
    try std.testing.expectEqualStrings("# Review code\nReview src/main.zig", prompt);

    const note = (try runtime.expand(alloc, "/note hello")).?;
    defer alloc.free(note);
    try std.testing.expectEqualStrings("Write a note.\n\nhello", note);

    try std.testing.expect((try runtime.expand(alloc, "/unknown hello")) == null);
}

test "custom command file exactly at the 256 KiB cap loads and one byte more is skipped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const exact = try alloc.alloc(u8, max_file_bytes);
    defer alloc.free(exact);
    @memset(exact, 'x');
    try writeTestFile(&tmp, "commands/exact.md", exact);

    const over = try alloc.alloc(u8, max_file_bytes + 1);
    defer alloc.free(over);
    @memset(over, 'y');
    try writeTestFile(&tmp, "commands/over.md", over);

    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "commands");
    defer alloc.free(dir_path);

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.loadAt(alloc, dir_path, test_registry);

    try std.testing.expectEqual(@as(usize, 1), runtime.commands.len);
    try std.testing.expectEqualStrings("/exact", runtime.commands[0].full_name);
    try std.testing.expectEqual(@as(usize, max_file_bytes), runtime.commands[0].prompt.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.warnings.len);
}

test "custom command load with a missing folder leaves the runtime empty" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try runtime.loadAt(alloc, "/tmp/fx-no-such-commands-folder-for-test", test_registry);
    try std.testing.expect(runtime.loaded);
    try std.testing.expectEqual(@as(usize, 0), runtime.commands.len);
    try std.testing.expect(runtime.combinedCommands() == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.warnings.len);
}
