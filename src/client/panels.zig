//! Side panels, separate from the toolbar:
//! - Challenges (top right): every challenge, with a check mark once solved.
//!   Only one is up at a time. Drag one onto the canvas to place its board
//!   (replacing the current one); click to place it in view, or to jump to
//!   it if it's the one already up. The active row has a close button that
//!   removes the board.
//!   Once a challenge has a saved component, its active row also has a SAVE
//!   button, live only when the board's last PLAY run passed, the circuit
//!   is unchanged since, and it differs from what's saved (see
//!   `Editor.passedLastRun`). The row's score is from that last run too.
//! - Components (top left): a copy of your passing circuit for each solved
//!   challenge. Drag one onto the canvas (or click) to paste it. EDIT opens
//!   it on its challenge board to change it (then SAVE).
//! Input handling lives in Editor (see `ui_drag`); this file does layout,
//! hit testing and drawing.
const std = @import("std");
const Editor = @import("Editor.zig");
const gpu = @import("gpu.zig");
const font = @import("font.zig");
const theme = @import("theme.zig");
const challenge = @import("challenge.zig");

pub const Item = union(enum) {
    /// Index into `challenge.list`.
    challenge: u8,
    /// A solved challenge's blueprint (same index).
    component: u8,
};

const Side = enum { left, right };

const Layout = struct {
    x: f32,
    y: f32,
    w: f32,
    pad: f32,
    title_h: f32,
    row: f32,
    rows: usize,
    cell: f32,

    fn height(l: Layout) f32 {
        return l.title_h + @as(f32, @floatFromInt(l.rows)) * l.row + l.pad;
    }

    fn rowY(l: Layout, i: usize) f32 {
        return l.y + l.title_h + @as(f32, @floatFromInt(i)) * l.row;
    }
};

fn layout(ed: *const Editor, side: Side, rows: usize) Layout {
    const d = ed.dpr();
    const w = @round(180 * d);
    const margin = @round(12 * d);
    return .{
        .x = if (side == .left) margin else ed.width - margin - w,
        .y = margin,
        .w = w,
        .pad = @round(6 * d),
        .title_h = @round(26 * d),
        .row = @round(24 * d),
        .rows = rows,
        .cell = @max(1, @round(2 * d)),
    };
}

fn challenges(ed: *const Editor) Layout {
    return layout(ed, .right, challenge.list.len);
}

fn unlockedCount(ed: *const Editor) usize {
    var n: usize = 0;
    for (ed.blueprints) |bp| n += @intFromBool(bp != null);
    return n;
}

/// The challenge id of the `row`-th unlocked component.
fn unlocked(ed: *const Editor, row: usize) ?u8 {
    var n: usize = 0;
    for (ed.blueprints, 0..) |bp, id| if (bp != null) {
        if (n == row) return @intCast(id);
        n += 1;
    };
    return null;
}

fn components(ed: *const Editor) Layout {
    // With nothing unlocked yet, two rows of hint text.
    const n = unlockedCount(ed);
    return layout(ed, .left, if (n == 0) 2 else n);
}

/// A button at the right end of row `i`: x, y, w, h (screen px).
/// `right` = gap between the panel's right edge and the button.
fn rowButton(l: Layout, i: usize, right: f32, w: f32, d: f32) [4]f32 {
    return .{ l.x + l.w - right - w, l.rowY(i) + @round(3 * d), w, l.row - @round(6 * d) };
}

fn textButtonWidth(l: Layout, label: []const u8, d: f32) f32 {
    return font.width(label, l.cell) + @round(10 * d);
}

fn closeButton(l: Layout, i: usize, d: f32) [4]f32 {
    return rowButton(l, i, @round(6 * d), l.row - @round(6 * d), d);
}

fn saveButton(l: Layout, i: usize, d: f32) [4]f32 {
    const close = closeButton(l, i, d);
    return rowButton(l, i, @round(10 * d) + close[2], textButtonWidth(l, "SAVED", d), d);
}

fn editButton(l: Layout, i: usize, d: f32) [4]f32 {
    return rowButton(l, i, @round(6 * d), textButtonWidth(l, "EDIT", d), d);
}

/// The challenge that's up, if any.
fn activeChallenge(ed: *const Editor) ?u8 {
    return if (ed.boards.items.len > 0) ed.boards.items[0].id else null;
}

fn inRect(sx: f32, sy: f32, x: f32, y: f32, w: f32, h: f32) bool {
    return sx >= x and sx < x + w and sy >= y and sy < y + h;
}

fn inButton(sx: f32, sy: f32, r: [4]f32) bool {
    return inRect(sx, sy, r[0], r[1], r[2], r[3]);
}

pub fn hit(ed: *const Editor, sx: f32, sy: f32) ?Editor.UiHit {
    const d = ed.dpr();
    const c = challenges(ed);
    if (inRect(sx, sy, c.x, c.y, c.w, c.height())) {
        for (0..c.rows) |i| {
            if (!inRect(sx, sy, c.x, c.rowY(i), c.w, c.row)) continue;
            const id: u8 = @intCast(i);
            if (activeChallenge(ed) == id) {
                if (inButton(sx, sy, closeButton(c, i, d))) return .close_challenge;
                if (ed.blueprints[id] != null and inButton(sx, sy, saveButton(c, i, d))) return .save_challenge;
            }
            return .{ .item = .{ .challenge = id } };
        }
        return .panel;
    }
    const p = components(ed);
    if (inRect(sx, sy, p.x, p.y, p.w, p.height())) {
        for (0..p.rows) |i| {
            const id = unlocked(ed, i) orelse break;
            if (!inRect(sx, sy, p.x, p.rowY(i), p.w, p.row)) continue;
            if (inButton(sx, sy, editButton(p, i, d))) return .{ .edit_component = id };
            return .{ .item = .{ .component = id } };
        }
        return .panel;
    }
    return null;
}

fn drawPanel(b: *gpu.Batch, l: Layout, title: []const u8, d: f32) void {
    const border = @max(1, @round(d));
    const at: gpu.Anchor = .{ .screen = .{ l.x, l.y } };
    b.rect(at, .{ -border, -border }, .{ l.w + 2 * border, l.height() + 2 * border }, @round(9 * d), theme.surface0);
    b.rect(at, .{ 0, 0 }, .{ l.w, l.height() }, @round(8 * d), theme.mantle);
    b.text(at, .{ l.pad + @round(4 * d), @round((l.title_h - font.height(l.cell)) / 2) }, l.cell, title, theme.overlay0);
}

/// Row background, name on the left, `right` text ending `right_inset`
/// before the row's right padding.
fn drawRow(ed: *const Editor, b: *gpu.Batch, l: Layout, i: usize, item: ?Item, name: []const u8, name_color: u32, right: []const u8, right_color: u32, right_inset: f32) void {
    const d = ed.dpr();
    const at: gpu.Anchor = .{ .screen = .{ l.x, l.rowY(i) } };
    if (item) |it| {
        const dragged = if (ed.ui_drag) |drag| std.meta.eql(drag.item, it) else false;
        const hovered = if (ed.toolbar_hover) |h| h == .item and std.meta.eql(h.item, it) else false;
        if (dragged or hovered) b.rect(at, .{ @round(4 * d), 0 }, .{ l.w - @round(8 * d), l.row }, @round(5 * d), theme.surface0);
    }
    const ty = @round((l.row - font.height(l.cell)) / 2);
    b.text(at, .{ l.pad + @round(4 * d), ty }, l.cell, name, name_color);
    if (right.len > 0) {
        b.text(at, .{ l.w - l.pad - @round(4 * d) - right_inset - font.width(right, l.cell), ty }, l.cell, right, right_color);
    }
}

fn drawButton(b: *gpu.Batch, l: Layout, r: [4]f32, label: []const u8, color: u32, hovered: bool, d: f32) void {
    const at: gpu.Anchor = .{ .screen = .{ r[0], r[1] } };
    if (hovered) b.rect(at, .{ 0, 0 }, .{ r[2], r[3] }, @round(4 * d), theme.surface1);
    b.text(at, .{ @round((r[2] - font.width(label, l.cell)) / 2), @round((r[3] - font.height(l.cell)) / 2) }, l.cell, label, color);
}

fn hovering(ed: *const Editor, h: Editor.UiHit) bool {
    return if (ed.toolbar_hover) |cur| std.meta.eql(cur, h) else false;
}

pub fn draw(ed: *const Editor, b: *gpu.Batch) void {
    const d = ed.dpr();

    const c = challenges(ed);
    drawPanel(b, c, "CHALLENGES", d);
    for (challenge.list, 0..) |ch, i| {
        const id: u8 = @intCast(i);
        var buf: [16]u8 = undefined;
        const board = ed.boardFor(id);
        var right: []const u8 = "";
        var right_color = theme.subtext;
        // Score of the last PLAY run of the circuit as it is (none until run).
        const score = if (board) |bd| ed.lastRunScore(bd) else null;
        if (score != null and score.? < challenge.combos(&ch)) {
            right = std.fmt.bufPrint(&buf, "{d}/{d}", .{ score.?, challenge.combos(&ch) }) catch "";
        } else if (ed.blueprints[i] != null or score != null) {
            right = &.{font.check};
            right_color = theme.toggle_on;
        }
        if (activeChallenge(ed) != id) {
            drawRow(ed, b, c, i, .{ .challenge = id }, ch.name, theme.text, right, right_color, 0);
            continue;
        }
        // The challenge that's up: accent name, a close button, and once it
        // has a saved component, a save button (live only when the board
        // passes and differs from what's saved).
        const close = closeButton(c, i, d);
        var inset = close[2] + @round(4 * d);
        drawButton(b, c, close, "X", if (hovering(ed, .close_challenge)) theme.red else theme.overlay0, hovering(ed, .close_challenge), d);
        if (ed.blueprints[i] != null) {
            const save = saveButton(c, i, d);
            inset += save[2] + @round(4 * d);
            switch (ed.save_state) {
                .unsaved => drawButton(b, c, save, "SAVE", theme.toggle_on, hovering(ed, .save_challenge), d),
                .saved => drawButton(b, c, save, "SAVED", theme.overlay0, false, d),
                .failing, .none => drawButton(b, c, save, "SAVE", theme.surface1, false, d),
            }
        }
        drawRow(ed, b, c, i, .{ .challenge = id }, ch.name, theme.accent, right, right_color, inset);
    }

    const p = components(ed);
    drawPanel(b, p, "COMPONENTS", d);
    if (unlockedCount(ed) == 0) {
        drawRow(ed, b, p, 0, null, "SOLVE A", theme.overlay0, "", 0, 0);
        drawRow(ed, b, p, 1, null, "CHALLENGE", theme.overlay0, "", 0, 0);
        return;
    }
    for (0..p.rows) |row| {
        const id = unlocked(ed, row) orelse break;
        var buf: [16]u8 = undefined;
        const gates = std.fmt.bufPrint(&buf, "{d}N", .{ed.blueprints[id].?.gates()}) catch "";
        const edit = editButton(p, row, d);
        const editing = activeChallenge(ed) == id;
        drawRow(ed, b, p, row, .{ .component = id }, challenge.list[id].name, if (editing) theme.accent else theme.text, gates, theme.overlay0, edit[2] + @round(4 * d));
        const h = hovering(ed, .{ .edit_component = id });
        drawButton(b, p, edit, "EDIT", if (h) theme.accent else theme.subtext, h, d);
    }
}
