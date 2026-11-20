//! WASM entry points called by the JS shim (web/main.js).
const std = @import("std");
const Editor = @import("Editor.zig");
const gpu = @import("gpu.zig");
const input = @import("input.zig");
const platform = @import("platform.zig");

const gpa = std.heap.wasm_allocator;

var editor: Editor = undefined;
var key_buf: [32]u8 = undefined;

pub const std_options: std.Options = .{ .logFn = logFn };

/// Report panics (safety-check failures) to the browser console before
/// trapping, instead of an anonymous "unreachable" error.
pub const panic = std.debug.FullPanic(panicFn);

fn panicFn(msg: []const u8, _: ?usize) noreturn {
    platform.log(0, "panic: ");
    platform.log(0, msg);
    @trap();
}

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [512]u8 = undefined;
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const msg = std.fmt.bufPrint(&buf, prefix ++ format, args) catch buf[0..];
    platform.log(@backingInt(level), msg);
}

export fn init() void {
    editor = .init(gpa);
    editor.loadBlueprints();
    editor.loadName();
    editor.syncCursor();
}

export fn resize(w: f32, h: f32, dpr: f32) void {
    editor.resize(w, h, dpr);
}

/// Returns `Editor.FrameResult` bits: 1 = draw, 2 = upload, 4 = cursors only,
/// 8 = recache the scene, then one bit per instance range.
export fn frame(now_ms: f64) u32 {
    return @bitCast(editor.frame(now_ms));
}

export fn rangePtr(i: u32) [*]const gpu.Instance {
    const items = editor.batch.ranges[@min(i, 3)].items;
    if (items.len == 0) return @ptrFromInt(4);
    return items.ptr;
}

export fn rangeCount(i: u32) usize {
    if (i > 3) return 0;
    return editor.batch.ranges[i].items.len;
}

// ---- GPU data (layout described here so the shim stays generic) ----

export fn shaderPtr(id: u32) [*]const u8 {
    return gpu.shaders[id].ptr;
}

export fn shaderLen(id: u32) usize {
    return gpu.shaders[id].len;
}

export fn uniformsPtr() *const gpu.Frame {
    return &editor.frame_uniforms;
}

export fn uniformsSize() usize {
    return @sizeOf(gpu.Frame);
}

export fn instanceStride() usize {
    return @sizeOf(gpu.Instance);
}

export fn attribsPtr() [*]const gpu.Attrib {
    return &gpu.attribs;
}

export fn attribsCount() usize {
    return gpu.attribs.len;
}

// ---- network ----

export fn alloc(len: usize) ?[*]u8 {
    const s = gpa.alloc(u8, len) catch return null;
    return s.ptr;
}

/// Takes ownership of `ptr` (allocated via `alloc`).
export fn onMessage(ptr: [*]u8, len: usize, now_ms: f64) void {
    defer gpa.free(ptr[0..len]);
    editor.onMessage(ptr[0..len], now_ms);
}

export fn onConnected() void {
    editor.onConnected();
}

export fn onDisconnected() void {
    editor.onDisconnected();
}

// ---- input ----

export fn pointerDown(sx: f32, sy: f32, button: u8, mods: u8, t: f64) void {
    editor.pointerDown(sx, sy, @fromBackingInt(button), @bitCast(mods), t);
}

export fn pointerMove(sx: f32, sy: f32, mods: u8, t: f64) void {
    editor.pointerMove(sx, sy, @bitCast(mods), t);
}

export fn pointerUp(sx: f32, sy: f32, button: u8, mods: u8, t: f64) void {
    editor.pointerUp(sx, sy, @fromBackingInt(button), @bitCast(mods), t);
}

export fn pointerLeave() void {
    editor.pointerLeave();
}

export fn wheel(sx: f32, sy: f32, dx: f32, dy: f32, mods: u8) void {
    editor.wheel(sx, sy, dx, dy, @bitCast(mods));
}

/// JS writes `KeyboardEvent.key` (UTF-8) here before calling keyDown/keyUp.
export fn keyBuffer() [*]u8 {
    return &key_buf;
}

export fn keyBufferLen() usize {
    return key_buf.len;
}

export fn keyDown(len: usize, mods: u8, repeat: bool) u32 {
    const k: input.Key = .{ .key = key_buf[0..@min(len, key_buf.len)], .mods = @bitCast(mods), .repeat = repeat };
    return @intFromBool(editor.keyDown(k));
}

export fn keyUp(len: usize, mods: u8) u32 {
    const k: input.Key = .{ .key = key_buf[0..@min(len, key_buf.len)], .mods = @bitCast(mods), .repeat = false };
    return @intFromBool(editor.keyUp(k));
}
