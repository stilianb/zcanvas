//! NAND gate tool. Places a 3x3 gate centered on the hovered cell. Facing
//! east, inputs are on the west edge (top and bottom rows) and the output on
//! the east edge (middle row). Wire the pins with the wire tool.
//! - R / Shift+R: rotate the gate to place clockwise / counter-clockwise.
//! - Left click: place (only if all 9 cells are free).
//! - Right click: remove the gate under the pointer (any of its cells).
//! - Not inside a pasted module (not-allowed cursor there).
const Tool = @import("../Tool.zig");
const Editor = @import("../Editor.zig");
const gpu = @import("../gpu.zig");
const grid = @import("../grid.zig");
const gate = @import("../gate.zig");
const input = @import("../input.zig");
const theme = @import("../theme.zig");

pub const tool: Tool = .{
    .name = "nand",
    .hint = "N",
    .help = "R: ROTATE  SHIFT+R: BACK  RIGHT: ERASE",
    .css_cursor = "crosshair",
    .drawIcon = drawIcon,
    .pointerDown = pointerDown,
    .pointerMove = pointerMove,
    .drawOverlay = drawOverlay,
    .rotate = rotate,
};

fn rotate(ed: *Editor, dir: i8) void {
    ed.gate_rot = if (dir < 0) ed.gate_rot -% 1 else ed.gate_rot +% 1;
}

fn pointerDown(ed: *Editor, p: input.Pointer) void {
    const cell = grid.cellAt(p.wx, p.wy);
    switch (p.button) {
        .left => _ = ed.placeGate(gate.anchorForCenter(cell), ed.gate_rot),
        .right => if (ed.tileAt(cell)) |t| if (t.kind == .nand) ed.clearCell(cell),
        else => {},
    }
}

fn pointerMove(ed: *Editor, p: input.Pointer) void {
    ed.setCursor(if (ed.locked(grid.cellAt(p.wx, p.wy))) "not-allowed" else "crosshair");
}

/// Ghost of the gate a click would place; red outline when it doesn't fit.
/// The output is shown on, as a fresh NAND (inputs off) outputs 1.
fn drawOverlay(ed: *Editor, b: *gpu.Batch) void {
    const cell = ed.hoveredCell() orelse return;
    const anchor = gate.anchorForCenter(cell);
    const outline = if (ed.gateFits(anchor)) theme.gate else theme.red;
    Editor.drawGate(b, anchor, 4, ed.gate_rot, outline, theme.preview_alpha);
}

fn drawIcon(b: *gpu.Batch, pos: [2]f32, size: f32, color: u32, _: f32) void {
    const side = @round(size * 0.84);
    const inset = @round((size - side) / 2);
    b.gateIcon(.{ .screen = pos }, .{ inset, inset }, side, 1 | 2 | 4, color);
}
