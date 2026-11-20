//! Toggle tool: places on/off switches.
//! - Left click an empty cell (or a wire): place a toggle, initially off.
//!   Replacing a wire keeps its connections.
//! - Left click a toggle: flip it.
//! - Right click: clear the cell (both layers).
//! - Nothing is placed or erased inside a pasted module (not-allowed
//!   cursor); its toggles still flip.
//! Connect toggles with the wire tool by dragging from or into them.
const Tool = @import("../Tool.zig");
const Editor = @import("../Editor.zig");
const gpu = @import("../gpu.zig");
const grid = @import("../grid.zig");
const input = @import("../input.zig");
const theme = @import("../theme.zig");

pub const tool: Tool = .{
    .name = "toggle",
    .hint = "T",
    .help = "CLICK: PLACE/FLIP  RIGHT: ERASE",
    .css_cursor = "crosshair",
    .drawIcon = drawIcon,
    .pointerDown = pointerDown,
    .pointerMove = pointerMove,
    .drawOverlay = drawOverlay,
};

fn pointerDown(ed: *Editor, p: input.Pointer) void {
    const cell = grid.cellAt(p.wx, p.wy);
    switch (p.button) {
        .left => {
            if (ed.flipToggle(cell)) return;
            if (ed.locked(cell)) return;
            // Place on empty cells, or replace a wire (keeping its links).
            if (ed.tileAt(cell)) |t| if (t.kind != .wire) return;
            ed.setTile(.top(cell), .{ .kind = .toggle });
        },
        .right => ed.clearCell(cell),
        else => {},
    }
}

fn pointerMove(ed: *Editor, p: input.Pointer) void {
    // A hand over existing toggles: clicking flips rather than places.
    const cell = grid.cellAt(p.wx, p.wy);
    ed.setCursor(if (ed.isFlippable(cell)) "pointer" else if (ed.locked(cell)) "not-allowed" else "crosshair");
}

/// Preview the toggle a click would place: on empty cells and wires (none
/// over a toggle, where a click flips it, or over other components).
fn drawOverlay(ed: *Editor, b: *gpu.Batch) void {
    const cell = ed.hoveredCell() orelse return;
    if (ed.locked(cell)) return;
    if (ed.tileAt(cell)) |t| if (t.kind != .wire) return;
    Editor.drawTile(b, grid.origin(cell), grid.size, .{ .kind = .toggle }, .top, 0, false, theme.preview_alpha);
}

fn drawIcon(b: *gpu.Batch, pos: [2]f32, size: f32, color: u32, _: f32) void {
    _ = color;
    const side = @round(size * 0.8);
    const inset = @round((size - side) / 2);
    b.toggleIcon(.{ .screen = pos }, .{ inset, inset }, side, true, theme.toggle_on);
}
