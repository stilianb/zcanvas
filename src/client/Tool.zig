//! The interface every canvas tool implements.
//!
//! A tool decides what pointer input *does* on the canvas. Your cursor
//! position is shared with everyone no matter which tool is active; tools
//! layer behavior on top (panning today, drawing/selecting/etc. later).
//!
//! To add a tool:
//!   1. Create `tools/my_tool.zig` exposing `pub const tool: Tool = .{ ... }`.
//!   2. Add it to `Id` and `registry` in `tools.zig`.
//!   3. Bind a key to it in `bindings.zig` and/or add it to
//!      `bindings.toolbar`.
const gpu = @import("gpu.zig");
const Editor = @import("Editor.zig");
const input = @import("input.zig");

const Tool = @This();

/// Shown in the status bar.
name: []const u8,
/// Shortcut label drawn on the toolbar button.
hint: []const u8 = "",
/// Context hint shown in the status bar while this tool is active (the
/// modifiers and buttons it reacts to), e.g. "R: ROTATE".
help: []const u8 = "",
/// Draw the toolbar icon into the square at `pos` (screen px) of side `size`.
drawIcon: *const fn (b: *gpu.Batch, pos: [2]f32, size: f32, color: u32, dpr: f32) void = noIcon,
/// CSS cursor while this tool is active (tools may override dynamically
/// via `Editor.setCursor`).
css_cursor: []const u8 = "default",

pointerDown: *const fn (ed: *Editor, p: input.Pointer) void = ignorePointer,
pointerMove: *const fn (ed: *Editor, p: input.Pointer) void = ignorePointer,
pointerUp: *const fn (ed: *Editor, p: input.Pointer) void = ignorePointer,

/// Add GPU sprites drawn on top of the canvas: placement previews, guides...
/// Called whenever the sprite batch is rebuilt, which includes every time the
/// hovered cell (`Editor.hoveredCell`) changes. Call `Editor.rebuild()` if
/// your overlay depends on anything else.
drawOverlay: *const fn (ed: *Editor, batch: *gpu.Batch) void = ignoreDraw,

/// Optional row of choices shown under the toolbar while this tool is
/// active (e.g. wire colors). Number keys 1-9 pick items too.
options: ?Options = null,

/// Optional handler for the rotate action (R / Shift+R): `dir` is +1 for
/// clockwise, -1 for counter-clockwise.
rotate: ?*const fn (ed: *Editor, dir: i8) void = null,

/// The tool is being switched away from: drop any in-progress interaction.
deactivate: *const fn (ed: *Editor) void = ignoreEditor,

/// Escape: abandon a drag in progress, if any. Returns whether there was one.
cancel: *const fn (ed: *Editor) bool = ignoreCancel,

pub const Options = struct {
    count: usize,
    /// Draw item `i` into the square at `pos` (screen px) of side `size`.
    drawItem: *const fn (ed: *const Editor, b: *gpu.Batch, i: usize, pos: [2]f32, size: f32) void,
    isSelected: *const fn (ed: *const Editor, i: usize) bool,
    select: *const fn (ed: *Editor, i: usize) void,
};

fn noIcon(_: *gpu.Batch, _: [2]f32, _: f32, _: u32, _: f32) void {}
fn ignorePointer(_: *Editor, _: input.Pointer) void {}
fn ignoreDraw(_: *Editor, _: *gpu.Batch) void {}
fn ignoreEditor(_: *Editor) void {}
fn ignoreCancel(_: *Editor) bool {
    return false;
}
