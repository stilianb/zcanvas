//! Functions provided by the JS shim (web/main.js). Kept deliberately tiny:
//! everything else happens in Zig.

extern "env" fn js_send(ptr: [*]const u8, len: usize) void;
extern "env" fn js_set_cursor(ptr: [*]const u8, len: usize) void;
extern "env" fn js_log(level: u32, ptr: [*]const u8, len: usize) void;
extern "env" fn js_store_get(key_ptr: [*]const u8, key_len: usize, ptr: [*]u8, cap: usize) i32;
extern "env" fn js_store_set(key_ptr: [*]const u8, key_len: usize, ptr: [*]const u8, len: usize) void;

/// Send one binary WebSocket message (dropped if not connected).
pub fn send(bytes: []const u8) void {
    js_send(bytes.ptr, bytes.len);
}

/// Set the CSS cursor of the canvas element.
pub fn setCursor(css: []const u8) void {
    js_set_cursor(css.ptr, css.len);
}

pub fn log(level: u32, msg: []const u8) void {
    js_log(level, msg.ptr, msg.len);
}

/// Read a stored text value (browser localStorage). Caller frees.
pub fn storeGet(gpa: @import("std").mem.Allocator, key: []const u8) ?[]u8 {
    var empty: [0]u8 = .{};
    const len = js_store_get(key.ptr, key.len, &empty, 0);
    if (len < 0) return null;
    const buf = gpa.alloc(u8, @intCast(len)) catch return null;
    if (js_store_get(key.ptr, key.len, buf.ptr, buf.len) != len) {
        gpa.free(buf);
        return null;
    }
    return buf;
}

/// Store a text value (browser localStorage).
pub fn storeSet(key: []const u8, value: []const u8) void {
    js_store_set(key.ptr, key.len, value.ptr, value.len);
}
