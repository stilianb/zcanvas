//! Who else is here: pure helpers for the presence count, display names and
//! editing your own name. The name is kept in browser storage under
//! `store_key` and sent to the server (`protocol.ClientTag.set_name`).
const std = @import("std");
const protocol = @import("shared").protocol;

pub const store_key = "nand-canvas/name";

pub const Name = protocol.UserName;

/// "1 OTHER", "2 OTHERS", "0 OTHERS".
pub fn othersLabel(buf: []u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "{d} OTHER{s}", .{ n, if (n == 1) "" else "S" }) catch "";
}

/// What to call `user`: their name, or "USER n" if they haven't set one.
pub fn label(buf: []u8, user: u32, name: ?*const Name) []const u8 {
    return labelShared(buf, user, name, false);
}

/// Like `label`, but when `shared` (another connected user has the same
/// name) the name is disambiguated as "NAME-<user id>". `buf` needs room for
/// a whole name, a dash and a u32 (24 bytes is enough).
pub fn labelShared(buf: []u8, user: u32, name: ?*const Name, shared: bool) []const u8 {
    if (name) |n| {
        const s = protocol.userNameSlice(n);
        if (s.len > 0) {
            if (!shared) return s;
            return std.fmt.bufPrint(buf, "{s}-{d}", .{ s, user }) catch s;
        }
    }
    return std.fmt.bufPrint(buf, "USER {d}", .{user}) catch "";
}

/// Apply a typed key (DOM `KeyboardEvent.key`) to a name being edited:
/// letters (uppercased), digits and '-' are added up to
/// `protocol.max_user_name_len`; Backspace deletes. Returns whether the key
/// is one name editing uses (even if the name is full).
pub fn editName(name: *Name, key: []const u8) bool {
    const len = protocol.userNameSlice(name).len;
    if (std.mem.eql(u8, key, "Backspace")) {
        if (len > 0) name[len - 1] = 0;
        return true;
    }
    if (key.len != 1) return false;
    const c = std.ascii.toUpper(key[0]);
    if (!protocol.isNameChar(c)) return false;
    if (len < name.len) name[len] = c;
    return true;
}

/// A stored name, or an empty one if it's missing or invalid.
pub fn parseStored(text: []const u8) Name {
    return protocol.makeUserName(text) orelse @splat(0);
}

test "others label pluralizes" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0 OTHERS", othersLabel(&buf, 0));
    try std.testing.expectEqualStrings("1 OTHER", othersLabel(&buf, 1));
    try std.testing.expectEqualStrings("2 OTHERS", othersLabel(&buf, 2));
}

test "label falls back to user number" {
    var buf: [16]u8 = undefined;
    var n: Name = @splat(0);
    try std.testing.expectEqualStrings("USER 3", label(&buf, 3, null));
    try std.testing.expectEqualStrings("USER 3", label(&buf, 3, &n));
    n = protocol.makeUserName("ADA").?;
    try std.testing.expectEqualStrings("ADA", label(&buf, 3, &n));
}

test "shared names get the user id" {
    var buf: [24]u8 = undefined;
    var a = protocol.makeUserName("ADA").?;
    try std.testing.expectEqualStrings("ADA", labelShared(&buf, 4, &a, false));
    try std.testing.expectEqualStrings("ADA-4", labelShared(&buf, 4, &a, true));
    try std.testing.expectEqualStrings("ADA-4294967295", labelShared(&buf, std.math.maxInt(u32), &a, true));
    // No name: always "USER n", even if flagged shared.
    const none: Name = @splat(0);
    try std.testing.expectEqualStrings("USER 4", labelShared(&buf, 4, null, true));
    try std.testing.expectEqualStrings("USER 4", labelShared(&buf, 4, &none, true));
}

test "editing a name" {
    var n: Name = @splat(0);
    try std.testing.expect(editName(&n, "a"));
    try std.testing.expect(editName(&n, "-"));
    try std.testing.expect(editName(&n, "7"));
    try std.testing.expectEqualStrings("A-7", protocol.userNameSlice(&n));
    try std.testing.expect(!editName(&n, " "));
    try std.testing.expect(!editName(&n, "?"));
    try std.testing.expect(!editName(&n, "Shift"));
    for (0..10) |_| _ = editName(&n, "z");
    try std.testing.expectEqualStrings("A-7ZZZZZ", protocol.userNameSlice(&n));
    try std.testing.expect(protocol.validUserName(&n));
    try std.testing.expect(editName(&n, "Backspace"));
    try std.testing.expectEqualStrings("A-7ZZZZ", protocol.userNameSlice(&n));
    try std.testing.expectEqualStrings("", protocol.userNameSlice(&parseStored("bad name")));
    try std.testing.expectEqualStrings("BOB", protocol.userNameSlice(&parseStored("BOB")));
}
