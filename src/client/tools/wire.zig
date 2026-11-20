//! Wire tool.
//! - Left click: place a wire.
//! - Left drag: place wires along the stroke and connect each cell to the
//!   next. Cells that already hold something (a wire, a toggle) are kept and
//!   connected into, so drag from or into a component to wire it up. Nothing
//!   is ever connected just because it's adjacent.
//! - Hold Shift while dragging: occupied cells are crossed on their `under`
//!   layer instead, so the new wire passes beneath without connecting. Shift
//!   is read at every step, so it can be held just for the crossing.
//! - Right click / drag: clear cells (both layers, and their connections).
//! - Inside a pasted module nothing is placed or erased (not-allowed
//!   cursor); only its ports take wires, from outside the module.
//! - Options row / keys 1-8: color for newly placed wires.
const Tool = @import("../Tool.zig");
const Editor = @import("../Editor.zig");
const gpu = @import("../gpu.zig");
const grid = @import("../grid.zig");
const input = @import("../input.zig");
const theme = @import("../theme.zig");
const gate = @import("../gate.zig");
const Tile = @import("shared").protocol.Tile;

pub const tool: Tool = .{
    .name = "wire",
    .hint = "W",
    .help = "SHIFT: PASS UNDER  1-8: COLOR  RIGHT: ERASE",
    .css_cursor = "crosshair",
    .drawIcon = drawIcon,
    .pointerDown = pointerDown,
    .pointerMove = pointerMove,
    .pointerUp = pointerUp,
    .deactivate = deactivate,
    .drawOverlay = drawOverlay,
    .options = .{
        .count = theme.wire_palette.len,
        .drawItem = drawColor,
        .isSelected = isColor,
        .select = selectColor,
    },
};

fn drawColor(_: *const Editor, b: *gpu.Batch, i: usize, pos: [2]f32, size: f32) void {
    b.rect(.{ .screen = pos }, .{ 0, 0 }, .{ size, size }, @round(size * 0.25), theme.wire_palette[i]);
}

fn isColor(ed: *const Editor, i: usize) bool {
    return ed.wire_color == i;
}

fn selectColor(ed: *Editor, i: usize) void {
    ed.wire_color = @intCast(i);
}

const Mode = enum { draw, erase };

const Stroke = struct {
    mode: Mode,
    last_cell: grid.Cell,
    /// Node the stroke is currently on (null = nothing to connect from,
    /// e.g. the previous cell was blocked).
    last: ?grid.Node,
};

var stroke: ?Stroke = null;

/// Where a wire placed on `cell` would go, or null if it can't be placed.
/// - empty cell: a new wire on top
/// - occupied, no Shift: the existing top tile (we connect into it); gate
///   cells only at their pins (the link itself checks the pin's side)
/// - occupied, Shift: the `under` layer (null if something's already there,
///   since a cell holds at most one under-wire)
fn target(ed: *const Editor, cell: grid.Cell, shift: bool) ?grid.Node {
    if (ed.locked(cell)) {
        const t = ed.tileAt(cell) orelse return null;
        return if (!shift and t.kind == .port) .top(cell) else null;
    }
    const top = ed.tileAt(cell) orelse return .top(cell);
    if (!shift) {
        if (top.kind == .nand and gate.pinOf(top.part) == null) return null;
        return .top(cell);
    }
    if (ed.hasNode(.under(cell))) return null;
    return .under(cell);
}

fn place(ed: *Editor, cell: grid.Cell, shift: bool) ?grid.Node {
    const n = target(ed, cell, shift) orelse return null;
    if (!ed.hasNode(n)) ed.setTile(n, .{ .kind = .wire, .color = ed.wire_color });
    return n;
}

fn pointerDown(ed: *Editor, p: input.Pointer) void {
    const cell = grid.cellAt(p.wx, p.wy);
    switch (p.button) {
        .left => stroke = .{ .mode = .draw, .last_cell = cell, .last = place(ed, cell, p.mods.shift) },
        .right => {
            ed.clearCell(cell);
            stroke = .{ .mode = .erase, .last_cell = cell, .last = null };
        },
        else => {},
    }
}

fn pointerMove(ed: *Editor, p: input.Pointer) void {
    const cell = grid.cellAt(p.wx, p.wy);
    const erasing = if (stroke) |st| st.mode == .erase else false;
    const blocked = ed.locked(cell) and (erasing or target(ed, cell, p.mods.shift) == null);
    ed.setCursor(if (blocked) "not-allowed" else "crosshair");
    // Pointer into the global (not a copy) so the stroke advances.
    const s: *Stroke = if (stroke) |*st| st else return;
    if (grid.eql(cell, s.last_cell)) return;
    // Visit every cell between samples (orthogonal steps only) so a fast
    // stroke stays continuous and every step is a connectable edge.
    const Ctx = struct { ed: *Editor, s: *Stroke, shift: bool };
    grid.walk(s.last_cell, cell, Ctx{ .ed = ed, .s = s, .shift = p.mods.shift }, struct {
        fn visit(ctx: Ctx, c: grid.Cell) void {
            switch (ctx.s.mode) {
                .draw => {
                    const n = place(ctx.ed, c, ctx.shift);
                    if (ctx.s.last) |prev| if (n) |cur| {
                        // Never between two cells of one module (its interior).
                        if (!ctx.ed.sameModule(prev.cell, cur.cell)) ctx.ed.setLink(prev, cur, true);
                    };
                    ctx.s.last = n;
                },
                .erase => ctx.ed.clearCell(c),
            }
            ctx.s.last_cell = c;
        }
    }.visit);
}

fn pointerUp(ed: *Editor, _: input.Pointer) void {
    stroke = null;
    ed.rebuild(); // bring the preview back
}

fn deactivate(ed: *Editor) void {
    stroke = null;
    ed.rebuild();
}

/// Preview what a left click would place: a wire on an empty cell, or with
/// Shift held over an occupied cell, a wire passing under it. Nothing while a
/// stroke is in progress, since strokes place live.
fn drawOverlay(ed: *Editor, b: *gpu.Batch) void {
    if (stroke != null) return;
    const cell = ed.hoveredCell() orelse return;
    const n = target(ed, cell, ed.mods.shift) orelse return;
    if (ed.hasNode(n)) return; // a click would just connect into what's there
    const tile: Tile = .{ .kind = .wire, .color = ed.wire_color };
    // Drawn powered so the preview shows the selected color at full strength.
    Editor.drawTile(b, grid.origin(cell), grid.size, tile, n.layer, 0, true, theme.preview_alpha);
}

fn drawIcon(b: *gpu.Batch, pos: [2]f32, size: f32, color: u32, _: f32) void {
    // A T-junction: wires branch where you connect them.
    const side = @round(size * 0.6);
    const inset = @round((size - side) / 2);
    b.wireIcon(.{ .screen = pos }, .{ inset, inset }, side, grid.east | grid.west | grid.south | gpu.wire_powered, color);
}
