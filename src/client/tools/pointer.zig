//! Default tool: you're a cursor others can see.
//! - Click a toggle (or a challenge input): flip it.
//! - Click a component: select it (a gate is selected whole; anything inside
//!   a pasted component selects the component).
//! - Drag a component: move it, or the whole selection if it's selected.
//! - Drag from an empty cell: select everything the box touches
//!   (hold Shift to add to the selection).
//! - Click an empty cell: clear the selection. Delete / Backspace deletes it.
//! - Ctrl/Cmd+C copies the selection, Ctrl/Cmd+X cuts it, Ctrl/Cmd+D
//!   duplicates it next to itself. Ctrl/Cmd+V shows the copy under the
//!   pointer (red where it doesn't fit); click to place it (the copy is then
//!   selected), Escape or right click to cancel. See clipboard.zig.
//! - Drag a challenge pin: move it to another cell on its board's border.
//! - Drag a board's corner handle: resize the board (pins on the right and
//!   bottom edges follow those edges).
//!   A moved pin's wires follow it (new wire is laid from its old cell);
//!   where they can't, the ghost warns "WILL DISCONNECT n WIRES".
//! - Escape during any drag (marquee, move, pin, resize) cancels it.
//! - R / Shift+R: turn the selection a quarter turn clockwise / counter-
//!   clockwise about its center (refused if a cell it lands on is taken).
//! - Right click a challenge pin: remove the board (on a custom board,
//!   remove just that pin). Right click a pasted component: delete it.
//! Moves snap to cells and keep connections inside the moved group; links to
//! anything left behind are dropped. See selection.zig.
const std = @import("std");
const Tool = @import("../Tool.zig");
const Editor = @import("../Editor.zig");
const gpu = @import("../gpu.zig");
const grid = @import("../grid.zig");
const gate = @import("../gate.zig");
const input = @import("../input.zig");
const theme = @import("../theme.zig");
const selection = @import("../selection.zig");
const challenge = @import("../challenge.zig");
const frame_mod = @import("../frame.zig");
const pinwire = @import("../pinwire.zig");

pub const tool: Tool = .{
    .name = "cursor",
    .hint = "V",
    .help = "DRAG: SELECT/MOVE  SHIFT: ADD  CTRL+C/V: COPY/PASTE  DEL: DELETE",
    .css_cursor = "default",
    .drawIcon = drawIcon,
    .pointerDown = pointerDown,
    .pointerMove = pointerMove,
    .pointerUp = pointerUp,
    .deactivate = deactivate,
    .cancel = cancel,
    .rotate = rotate,
    .drawOverlay = drawOverlay,
};

/// R / Shift+R: turn the selection a quarter turn about its center (not
/// while dragging).
fn rotate(ed: *Editor, dir: i8) void {
    if (drag != null or ed.pasting) return;
    _ = ed.rotateSelection(dir);
}

/// Pointer travel (CSS px) before a press becomes a drag.
const drag_threshold: f32 = 4;

const Mode = union(enum) {
    marquee,
    move,
    /// Moving the challenge pin that was at this cell.
    pin: grid.Cell,
    /// Resizing the board with this frame uid.
    resize: u32,
};

const Drag = struct {
    mode: Mode,
    /// Press position, screen (device px) and world.
    start_s: [2]f32,
    start_w: [2]f32,
    cur_w: [2]f32,
    /// Became a drag (moved past the threshold).
    dragging: bool = false,
    /// Shift held at the press (marquee adds to the selection).
    additive: bool,
    /// Pressed on an unselected component: on drag, it becomes the selection.
    item: ?grid.Cell = null,
};

var drag: ?Drag = null;

fn cellDelta(d: Drag) grid.Cell {
    const a = grid.cellAt(d.start_w[0], d.start_w[1]);
    const b = grid.cellAt(d.cur_w[0], d.cur_w[1]);
    return .{ .x = b.x - a.x, .y = b.y - a.y };
}

fn curCell(d: Drag) grid.Cell {
    return grid.cellAt(d.cur_w[0], d.cur_w[1]);
}

/// The board whose resize handle is under world point `w`. The handle
/// overlaps the board's corner cell; a pin there wins unless the point is
/// outside the board or right on the corner.
fn handleAt(ed: *const Editor, w: [2]f32) ?frame_mod.Frame {
    // A little slack so the small handle is easy to grab when zoomed out.
    const slack = Editor.handle_size / 2 + 3 * ed.dpr() / ed.camera.scale();
    const cell = grid.cellAt(w[0], w[1]);
    for (ed.frames.values()) |f| {
        if (f.kind != .board) continue;
        const c = Editor.resizeCorner(f);
        const dx = @abs(w[0] - c[0]);
        const dy = @abs(w[1] - c[1]);
        if (dx > slack or dy > slack) continue;
        const outside = w[0] >= c[0] or w[1] >= c[1];
        const on_corner = dx <= Editor.handle_size / 4 and dy <= Editor.handle_size / 4;
        if (outside or on_corner or !isPin(ed, cell)) return f;
    }
    return null;
}

fn isPin(ed: *const Editor, cell: grid.Cell) bool {
    const t = ed.tileAt(cell) orelse return false;
    return challenge.pinOf(t) != null;
}

fn isSelected(ed: *const Editor, cell: grid.Cell) bool {
    if (ed.selected.cells.contains(cell)) return true;
    for (ed.selected.frames.keys()) |uid| {
        if (ed.frames.get(uid)) |f| if (frame_mod.contains(f, cell)) return true;
    }
    return false;
}

/// The board as found by the last check (null if incomplete).
fn boardByUid(ed: *const Editor, uid: u32) ?challenge.Board {
    for (ed.boards.items) |b| if (b.uid == uid) return b;
    return null;
}

/// New board size from the dragged corner position.
fn resizeTarget(f: frame_mod.Frame, w: [2]f32) grid.Cell {
    const o = grid.origin(f.anchor);
    return .{
        .x = @intFromFloat(@round((w[0] - o[0]) / grid.size)),
        .y = @intFromFloat(@round((w[1] - o[1]) / grid.size)),
    };
}

fn pointerDown(ed: *Editor, p: input.Pointer) void {
    const cell = grid.cellAt(p.wx, p.wy);
    if (ed.pasting) {
        switch (p.button) {
            .left => if (!ed.pasteAt(cell)) ed.flash("NO ROOM"),
            .right => ed.cancelPaste(),
            else => {},
        }
        return;
    }
    if (p.button == .right) {
        if (!ed.removePinAt(cell)) _ = ed.removeModuleAt(cell);
        return;
    }
    if (p.button != .left) return;
    selection.prune(ed.world(), &ed.selected);
    var d: Drag = .{ .mode = .marquee, .start_s = .{ p.sx, p.sy }, .start_w = .{ p.wx, p.wy }, .cur_w = .{ p.wx, p.wy }, .additive = p.mods.shift };
    if (handleAt(ed, .{ p.wx, p.wy })) |f| {
        d.mode = .{ .resize = f.uid };
    } else if (isPin(ed, cell)) {
        d.mode = .{ .pin = cell };
    } else if (isSelected(ed, cell)) {
        d.mode = .move;
    } else if (selection.movable(ed.world(), cell)) {
        d.mode = .move;
        d.item = cell;
    }
    drag = d;
}

fn pointerMove(ed: *Editor, p: input.Pointer) void {
    const d: *Drag = if (drag) |*dr| dr else {
        const cell = grid.cellAt(p.wx, p.wy);
        const css = if (ed.pasting)
            "copy"
        else if (handleAt(ed, .{ p.wx, p.wy }) != null)
            "nwse-resize"
        else if (isPin(ed, cell))
            "grab"
        else if (ed.isFlippable(cell))
            "pointer"
        else if (selection.movable(ed.world(), cell))
            "grab"
        else
            "default";
        ed.setCursor(css);
        return;
    };
    const old = d.cur_w;
    d.cur_w = .{ p.wx, p.wy };
    if (!d.dragging) {
        const limit = drag_threshold * ed.dpr();
        if (@abs(p.sx - d.start_s[0]) < limit and @abs(p.sy - d.start_s[1]) < limit) return;
        d.dragging = true;
        switch (d.mode) {
            .move => {
                if (d.item) |c| {
                    ed.selected.clear();
                    _ = selection.addItem(ed.gpa, ed.world(), c, &ed.selected) catch {};
                }
                ed.setCursor("grabbing");
            },
            .pin => ed.setCursor("grabbing"),
            .resize => ed.setCursor("nwse-resize"),
            .marquee => {},
        }
        ed.rebuild();
    }
    const moved_cell = !grid.eql(grid.cellAt(old[0], old[1]), curCell(d.*));
    switch (d.mode) {
        .marquee => ed.rebuild(),
        .move, .pin => if (moved_cell) ed.rebuild(),
        .resize => |uid| if (ed.frames.get(uid)) |f| {
            if (!std.meta.eql(resizeTarget(f, old), resizeTarget(f, d.cur_w))) ed.rebuild();
        },
    }
}

fn pointerUp(ed: *Editor, _: input.Pointer) void {
    const d = drag orelse return;
    drag = null;
    defer ed.rebuild();
    if (!d.dragging) {
        // A click.
        switch (d.mode) {
            .pin => |c| _ = ed.flipToggle(c),
            .move => if (d.item) |c| {
                _ = ed.flipToggle(c);
                ed.selected.clear();
                _ = selection.addItem(ed.gpa, ed.world(), c, &ed.selected) catch {};
            },
            .marquee => if (!d.additive) ed.selected.clear(),
            .resize => {},
        }
        return;
    }
    switch (d.mode) {
        .marquee => {
            if (!d.additive) ed.selected.clear();
            const r = marqueeCells(d);
            selection.addRect(ed.gpa, ed.world(), r[0], r[1], &ed.selected) catch {};
        },
        .move => _ = ed.moveSelection(cellDelta(d)),
        .pin => |from| _ = ed.movePin(from, curCell(d)),
        .resize => |uid| if (boardByUid(ed, uid)) |board| {
            _ = ed.resizeBoard(board, resizeTarget(board.frame(), d.cur_w));
        },
    }
}

/// Escape: drop a marquee, move, pin drag or resize (nothing changes).
fn cancel(ed: *Editor) bool {
    if (drag == null) return false;
    drag = null;
    ed.rebuild();
    return true;
}

fn deactivate(ed: *Editor) void {
    drag = null;
    ed.pasting = false;
    ed.selected.clear();
    ed.rebuild();
}

/// Cells touched by the marquee box: [lo, hi] inclusive.
fn marqueeCells(d: Drag) [2]grid.Cell {
    const a = grid.cellAt(@min(d.start_w[0], d.cur_w[0]), @min(d.start_w[1], d.cur_w[1]));
    const b = grid.cellAt(@max(d.start_w[0], d.cur_w[0]), @max(d.start_w[1], d.cur_w[1]));
    return .{ a, b };
}

fn withAlpha(argb: u32, alpha: f32) u32 {
    const a: u32 = @intFromFloat(std.math.clamp(@round(alpha * 255), 0, 255));
    return (argb & 0x00ffffff) | (a << 24);
}

/// Selection highlight, the marquee box, and ghosts of what a drag or a
/// pending paste will do (red where it doesn't fit).
fn drawOverlay(ed: *Editor, b: *gpu.Batch) void {
    const px = 1 / ed.camera.scale(); // one device pixel in world units
    const line_t = @max(1, @round(ed.dpr())) * px;
    const sel = &ed.selected;
    const w = ed.world();

    var delta: grid.Cell = .{ .x = 0, .y = 0 };
    var fits = true;
    if (drag) |d| if (d.dragging and d.mode == .move) {
        delta = cellDelta(d);
        fits = selection.canMove(w, sel, delta);
    };
    const moving = delta.x != 0 or delta.y != 0;

    // Highlight the selection (at its destination while moving).
    const hl = if (fits) theme.accent else theme.red;
    for (sel.frames.keys()) |uid| if (ed.frames.get(uid)) |f| {
        const pos = grid.origin(selection.shifted(f.anchor, delta));
        const size: [2]f32 = .{ @as(f32, @floatFromInt(f.size.x)) * grid.size, @as(f32, @floatFromInt(f.size.y)) * grid.size };
        b.rectWorld(pos, size, 0, withAlpha(hl, 0.1));
        Editor.drawOutline(b, pos, size, 2 * line_t, withAlpha(hl, 0.9));
    };
    for (sel.cells.keys()) |c| {
        if (frame_mod.moduleAt(&ed.frames, c) != null) continue; // shown by its frame
        b.rectWorld(grid.origin(selection.shifted(c, delta)), .{ grid.size, grid.size }, 0, withAlpha(hl, 0.18));
    }
    if (moving) drawGhost(ed, b, delta);
    if (ed.pasting) if (ed.hoveredCell()) |c| ed.drawPasteGhost(b, c);

    const d = drag orelse return;
    if (!d.dragging) return;
    switch (d.mode) {
        .marquee => {
            const lo: [2]f32 = .{ @min(d.start_w[0], d.cur_w[0]), @min(d.start_w[1], d.cur_w[1]) };
            const hi: [2]f32 = .{ @max(d.start_w[0], d.cur_w[0]), @max(d.start_w[1], d.cur_w[1]) };
            const size: [2]f32 = .{ hi[0] - lo[0], hi[1] - lo[1] };
            b.rectWorld(lo, size, 0, withAlpha(theme.accent, 0.1));
            Editor.drawOutline(b, lo, size, line_t, withAlpha(theme.accent, 0.9));
        },
        .move => {},
        .pin => |from| {
            const to = curCell(d);
            if (grid.eql(from, to)) return;
            const ok = ed.canMovePin(from, to);
            b.rectWorld(grid.origin(to), .{ grid.size, grid.size }, 0, withAlpha(if (ok) theme.accent else theme.red, 0.3));
            if (ed.tileAt(from)) |t| Editor.drawTile(b, grid.origin(to), grid.size, t, .top, 0, false, theme.preview_alpha);
            const o = grid.origin(to);
            if (ok) drawPinPlan(ed, b, &.{.{ .from = from, .to = to }}, .{ o[0], o[1] + grid.size + 4 });
        },
        .resize => |uid| {
            const board = boardByUid(ed, uid) orelse return;
            const size = resizeTarget(board.frame(), d.cur_w);
            var moves: [Editor.max_pins]Editor.PinMove = undefined;
            const plan = ed.resizePlan(&board, size, &moves);
            const color = if (plan != null) theme.accent else theme.red;
            const pos = grid.origin(board.anchor);
            const wsize: [2]f32 = .{ @as(f32, @floatFromInt(@max(size.x, 1))) * grid.size, @as(f32, @floatFromInt(@max(size.y, 1))) * grid.size };
            Editor.drawOutline(b, pos, wsize, 2 * line_t, withAlpha(color, 0.9));
            if (plan) |n| {
                for (moves[0..n]) |m| {
                    if (grid.eql(m.from, m.to)) continue;
                    if (ed.tileAt(m.from)) |t| Editor.drawTile(b, grid.origin(m.to), grid.size, t, .top, 0, false, theme.preview_alpha);
                }
                drawPinPlan(ed, b, moves[0..n], .{ pos[0], pos[1] + wsize[1] + 6 });
            }
        },
    }
}

/// Ghost of the wire a pin move lays to keep the pins connected, and a
/// warning at `at` (world) if some links can't be kept.
fn drawPinPlan(ed: *Editor, b: *gpu.Batch, moves: []const Editor.PinMove, at: [2]f32) void {
    var p = ed.pinPlan(moves) orelse return;
    defer p.deinit(ed.gpa);
    for (p.wires.items) |w| {
        const sides = grid.linkedSides(.top(w.cell), &p, struct {
            fn has(plan: *const pinwire.Plan, l: grid.Link) bool {
                for (plan.links.items) |x| if (std.meta.eql(x, l)) return true;
                return false;
            }
        }.has);
        Editor.drawTile(b, grid.origin(w.cell), grid.size, .{ .kind = .wire, .color = w.color }, .top, sides, true, theme.preview_alpha);
    }
    if (p.dropped == 0) return;
    var buf: [40]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "WILL DISCONNECT {d} WIRE{s}", .{ p.dropped, if (p.dropped == 1) "" else "S" }) catch return;
    b.textWorld(at, 3, text, theme.red);
}

/// The selection drawn translucently, shifted by `d`, with only the links
/// that move along.
fn drawGhost(ed: *Editor, b: *gpu.Batch, d: grid.Cell) void {
    const sel = &ed.selected;
    for (sel.frames.keys()) |uid| if (ed.frames.get(uid)) |f| {
        var moved = f;
        moved.anchor = selection.shifted(f.anchor, d);
        Editor.drawModule(b, moved, theme.gate, theme.preview_alpha, ed.dpr());
    };
    for (sel.cells.keys()) |c| {
        inline for (.{ grid.Layer.under, grid.Layer.top }) |layer| {
            const n: grid.Node = .{ .cell = c, .layer = layer };
            if (ed.tiles.get(n)) |t| {
                if (t.kind == .nand) {
                    if (t.part == 0) {
                        const rot = gate.rotOf(t);
                        const anchor = gate.anchorOf(c, 0, rot);
                        Editor.drawGate(b, selection.shifted(anchor, d), 0, rot, theme.gate, theme.preview_alpha);
                    }
                } else {
                    const Ctx = struct { ed: *const Editor };
                    const sides = grid.linkedSides(n, Ctx{ .ed = ed }, struct {
                        fn has(ctx: Ctx, l: grid.Link) bool {
                            return ctx.ed.links.contains(l) and selection.internal(&ctx.ed.selected, l);
                        }
                    }.has);
                    Editor.drawTile(b, grid.origin(selection.shifted(c, d)), grid.size, t, layer, sides, ed.powered.contains(n), theme.preview_alpha);
                }
            }
        }
    }
}

fn drawIcon(b: *gpu.Batch, pos: [2]f32, size: f32, color: u32, dpr: f32) void {
    // The cursor arrow is 12x17 (CSS px); center it in the button.
    b.cursor(.{ .screen = .{ @round(pos[0] + size / 2 - 6 * dpr), @round(pos[1] + size / 2 - 8.5 * dpr) } }, color, dpr);
}
