//! Recovery for a `toolbox {open}` target when a model leaks its own
//! tool-call argument markup into the string, as in
//! `skill</arg_key:ab><arg_value:ab>sync-fork`. The recovered value is used by
//! execution, permission lookup, and titles alike, so all paths agree on the
//! name that is opened.

const std = @import("std");

const value_open = "<arg_value:";
const value_close = "</arg_value:";
const max_recovered_len = 256;

/// The name marked as an argument value, or null when `target` has no such
/// markup. Returns a slice of `target`; plain names are returned as null so
/// callers keep them unchanged.
pub fn recover(target: []const u8) ?[]const u8 {
    const first = std.mem.find(u8, target, value_open) orelse return null;
    var pos = first;
    var last: ?[]const u8 = null;
    while (std.mem.findPos(u8, target, pos, value_open)) |tag| {
        const after_type = tag + value_open.len;
        const gt = std.mem.findScalarPos(u8, target, after_type, '>') orelse break;
        const start = gt + 1;
        const end = if (std.mem.findPos(u8, target, start, value_close)) |close_tag|
            close_tag
        else
            target.len;
        const value = std.mem.trim(u8, target[start..end], " \t\r\n");
        if (plainName(value)) {
            last = value;
            pos = end;
        } else if (std.mem.find(u8, value, value_open) != null) {
            // A leaked fragment may start before the value tag that matters.
            pos = start;
        } else {
            pos = end;
        }
    }
    return last;
}

fn plainName(value: []const u8) bool {
    if (value.len == 0 or value.len > max_recovered_len) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte == '<' or byte == '>') return false;
    }
    return true;
}

test "recovers a skill name from leaked argument markup" {
    try std.testing.expectEqualStrings("sync-fork", recover("skill</arg_key:6124c78e><arg_value:6124c78e>sync-fork").?);
    try std.testing.expectEqualStrings("sync-fork", recover("skill</arg_key:ab><arg_value:ab>sync-fork</arg_value:ab>").?);
    try std.testing.expectEqualStrings("demo-review", recover("skill</arg_value:ab></arg_value:ab><arg_value:ab> demo-review </arg_value:ab>").?);
    try std.testing.expectEqualStrings("sync-fork", recover("<arg_value:ab><arg_value:cd>sync-fork").?);
}

test "leaves plain and unsafe targets untouched" {
    try std.testing.expect(recover("sync-fork") == null);
    try std.testing.expect(recover("/Users/example/skills/sync-fork") == null);
    try std.testing.expect(recover("<arg_key:ab>sync-fork") == null);
    try std.testing.expect(recover("<arg_value:ab></arg_value:ab>") == null);
    try std.testing.expect(recover("<arg_value:ab>bad\nname</arg_value:ab>") == null);
}
