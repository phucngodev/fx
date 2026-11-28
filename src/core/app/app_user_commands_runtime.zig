//! Builds the live slash-command catalog from built-ins, local runtime
//! commands, and the user's markdown command files in `$FX_HOME/commands`.

const std = @import("std");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const user_commands = @import("../user_commands/user_commands.zig");

// Kept out of the built-in registry so upstream's built-in catalog and its
// count tests stay unchanged. App.slashRegistry exposes these at runtime.
const local_runtime_specs = [_]command_specs.SlashSpec{
    .{
        .kind = .thinking,
        .command = "/thinking",
        .help_entry = "/thinking [on|off]",
        .completion_description = "toggle streaming raw thinking text",
        .presentation_category = .appearance,
        .has_args = true,
        .accepts_payload = true,
    },
};

fn isReserved(token: []const u8) bool {
    if (builtin_commands.slash_registry.lookup(token) != null) return true;
    for (local_runtime_specs) |spec| {
        if (std.mem.eql(u8, spec.command, token)) return true;
    }
    return false;
}

pub fn configure(app: anytype) void {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "user_commands")) return;
    app.user_commands.deinit(app.alloc);
    app.user_commands = user_commands.Catalog.load(app.alloc, isReserved) catch .{};
    rebuildSpecs(app);
}

pub fn reportProblems(app: anytype) void {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "user_commands")) return;
    for (app.user_commands.problems.items) |problem| {
        // A failed notice is diagnostic-only; the startup must still paint.
        app.writeDomainNotice(.{
            .topic = "commands",
            .tone = .warning,
            .body = problem,
        }, true) catch {};
    }
}

fn rebuildSpecs(app: anytype) void {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "slash_specs")) return;
    app.slash_specs.clearRetainingCapacity();
    app.slash_specs.appendSlice(app.alloc, builtin_commands.slash_registry.commands) catch return;
    app.slash_specs.appendSlice(app.alloc, &local_runtime_specs) catch return;
    for (app.user_commands.commands.items) |*command| {
        app.slash_specs.append(app.alloc, .{
            // The submit path expands these before command dispatch; the
            // dedicated kind keeps shortcuts refusing profile-owned text.
            .kind = .custom_command,
            .command = command.name,
            .help_entry = command.name,
            .completion_description = command.description,
            .presentation_category = .general,
            .has_args = true,
            .accepts_payload = true,
        }) catch return;
    }
}

test "local runtime commands stay out of the built-in registry" {
    try std.testing.expect(builtin_commands.slash_registry.lookup("/thinking") == null);
    const spec = local_runtime_specs[0];
    try std.testing.expectEqualStrings("/thinking", spec.command);
    try std.testing.expectEqual(command_specs.SlashKind.thinking, spec.kind);
    try std.testing.expect(isReserved("/thinking"));
}
