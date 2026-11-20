//! Custom components: ones a user designs on a custom board (see
//! challenge.zig) instead of solving a challenge. This file has the pure
//! rules: names and how the list is kept in browser storage.
//!
//! Storage (localStorage, see platform.storeGet/storeSet):
//! - `nand-canvas/customs`: the names, in panel order, joined by ",".
//! - `nand-canvas/custom/<NAME>`: each blueprint, base64 (as challenge
//!   blueprints, which live under `nand-canvas/blueprint/<NAME>`).
//! Deleting a component drops it from the list and blanks its value (the
//! shim has no remove).
const std = @import("std");
const protocol = @import("shared").protocol;
const challenge = @import("challenge.zig");

pub const index_key = "nand-canvas/customs";
pub const prefix = "nand-canvas/custom/";
/// Most custom components kept.
pub const max_count = 32;

pub const Name = protocol.Name;

/// The character typing `key` (a DOM `KeyboardEvent.key`) adds to a name:
/// letters (uppercased), digits and '-'. Null for anything else.
pub fn nameChar(key: []const u8) ?u8 {
    if (key.len != 1) return null;
    const c = std.ascii.toUpper(key[0]);
    return if (protocol.isNameChar(c)) c else null;
}

pub const NameError = enum { empty, challenge };

/// Why `name` can't be saved under, or null if it can: it must be non-empty
/// and not a challenge's name (those label challenge components).
pub fn nameProblem(name: []const u8) ?NameError {
    if (name.len == 0) return .empty;
    for (challenge.list) |c| if (std.mem.eql(u8, c.name, name)) return .challenge;
    return null;
}

pub fn storeKey(buf: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, prefix ++ "{s}", .{name}) catch unreachable;
}

/// Parse the stored list: valid, distinct names (others are skipped), at
/// most `max_count`. Returns how many entries of `out` are filled.
pub fn parseIndex(text: []const u8, out: *[max_count]Name) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |s| {
        if (n == max_count) break;
        const name = protocol.makeName(s) orelse continue;
        if (nameProblem(s) != null) continue;
        const dup = for (out[0..n]) |o| {
            if (std.mem.eql(u8, &o, &name)) break true;
        } else false;
        if (!dup) {
            out[n] = name;
            n += 1;
        }
    }
    return n;
}

/// The stored list for `names`.
pub fn formatIndex(buf: *[max_count * (protocol.max_name_len + 1)]u8, names: []const Name) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (names, 0..) |*n, i| {
        if (i > 0) w.writeByte(',') catch unreachable;
        w.writeAll(protocol.nameSlice(n)) catch unreachable;
    }
    return w.buffered();
}

const testing = std.testing;

test "typing a name" {
    try testing.expectEqual(@as(?u8, 'A'), nameChar("a"));
    try testing.expectEqual(@as(?u8, '7'), nameChar("7"));
    try testing.expectEqual(@as(?u8, '-'), nameChar("-"));
    try testing.expectEqual(@as(?u8, null), nameChar(" "));
    try testing.expectEqual(@as(?u8, null), nameChar("_"));
    try testing.expectEqual(@as(?u8, null), nameChar("Shift"));
    try testing.expectEqual(@as(?NameError, .empty), nameProblem(""));
    try testing.expectEqual(@as(?NameError, .challenge), nameProblem("XOR"));
    try testing.expectEqual(@as(?NameError, null), nameProblem("ADD4"));
}

test "stored list round trip" {
    var names: [max_count]Name = undefined;
    const n = parseIndex("HA,,bad,FA,HA,TOOLONG,AND,X-1", &names);
    try testing.expectEqual(@as(usize, 3), n);
    var buf: [max_count * (protocol.max_name_len + 1)]u8 = undefined;
    const text = formatIndex(&buf, names[0..n]);
    try testing.expectEqualStrings("HA,FA,X-1", text);
    var again: [max_count]Name = undefined;
    try testing.expectEqual(@as(usize, 3), parseIndex(text, &again));
    try testing.expectEqualSlices(Name, names[0..3], again[0..3]);
    try testing.expectEqual(@as(usize, 0), parseIndex("", &again));
    var key: [64]u8 = undefined;
    try testing.expectEqualStrings("nand-canvas/custom/HA", storeKey(&key, "HA"));
}
