//! Copy and paste of the cursor tool's selection.
//!
//! A copy is a `blueprint.Blueprint` without pins: every tile in the
//! selected cells (both layers), the links between copied nodes, and the
//! selected module frames, all relative to the top-left of the copy's
//! bounding box (`size` is that box). Challenge pins are never copied; they
//! belong to their board. Pasting places it with the editor's usual ops
//! (`Editor.pasteCircuit`), giving each module a new uid, and only where
//! nothing is in the way (see `fits`).
const std = @import("std");
const protocol = @import("shared").protocol;
const circuit = @import("circuit.zig");
const gate = @import("gate.zig");
const challenge = @import("challenge.zig");
const selection = @import("selection.zig");
const blueprint = @import("blueprint.zig");
const frame_mod = @import("frame.zig");

const Cell = protocol.Cell;
const Node = protocol.Node;
const Link = protocol.Link;
const Blueprint = blueprint.Blueprint;

pub const Copy = struct {
    /// Cells relative to `origin`.
    bp: Blueprint,
    /// Where the copy's top-left was on the canvas.
    origin: Cell,
};

/// Copy the selection. Returns null if there's nothing to copy.
pub fn capture(gpa: std.mem.Allocator, w: selection.World, sel: *const selection.Selection) !?Copy {
    var p = try selection.plan(gpa, w, sel);
    defer p.deinit(gpa);

    var copied: std.AutoArrayHashMapUnmanaged(Node, void) = .empty;
    defer copied.deinit(gpa);
    var lo: Cell = .{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32) };
    var hi: Cell = .{ .x = std.math.minInt(i32), .y = std.math.minInt(i32) };
    for (p.nodes.items) |op| {
        if (challenge.pinOf(op.tile) != null) continue;
        try copied.put(gpa, op.node, {});
        grow(&lo, &hi, op.node.cell, .{ .x = 1, .y = 1 });
    }
    for (p.frames.items) |f| {
        if (f.kind == .module) grow(&lo, &hi, f.anchor, f.size);
    }
    if (lo.x > hi.x) return null;

    const back: Cell = .{ .x = -lo.x, .y = -lo.y };
    var bp: Blueprint = .{ .size = .{ .x = hi.x - lo.x, .y = hi.y - lo.y } };
    errdefer bp.deinit(gpa);
    for (p.nodes.items) |op| {
        if (!copied.contains(op.node)) continue;
        try bp.tiles.append(gpa, .{ .node = blueprint.shiftNode(op.node, back), .tile = op.tile });
    }
    for (p.links.items) |l| {
        const e = l.ends();
        if (!copied.contains(e[0]) or !copied.contains(e[1])) continue;
        try bp.links.append(gpa, blueprint.shiftLink(l, back));
    }
    for (p.frames.items) |f| {
        if (f.kind != .module) continue;
        try bp.frames.append(gpa, .{ .anchor = blueprint.shift(f.anchor, back), .size = f.size, .challenge = f.challenge });
    }
    return .{ .bp = bp, .origin = lo };
}

/// Extend [lo, hi) to cover the `size` cells at `at`.
fn grow(lo: *Cell, hi: *Cell, at: Cell, size: Cell) void {
    lo.x = @min(lo.x, at.x);
    lo.y = @min(lo.y, at.y);
    hi.x = @max(hi.x, at.x + size.x);
    hi.y = @max(hi.y, at.y + size.y);
}

fn overlaps(a: frame_mod.Frame, anchor: Cell, size: Cell) bool {
    return a.anchor.x < anchor.x + size.x and anchor.x < a.anchor.x + a.size.x and
        a.anchor.y < anchor.y + size.y and anchor.y < a.anchor.y + a.size.y;
}

/// Whether the copy can be pasted with its top-left at `origin`: every
/// copied tile lands on an empty cell (both layers) outside existing modules
/// (their interiors are locked), and every copied module lands on cells with
/// no tiles and no other module (so it doesn't swallow what's already
/// there).
pub fn fits(w: selection.World, bp: *const Blueprint, origin: Cell) bool {
    if (!bp.fits(w.tiles, origin, false)) return false;
    for (bp.tiles.items) |op| if (frame_mod.moduleAt(w.frames, blueprint.shift(op.node.cell, origin)) != null) return false;
    for (bp.frames.items) |sf| if (!moduleFits(w, blueprint.shift(sf.anchor, origin), sf.size)) return false;
    return true;
}

/// Whether a module can go at `anchor`: no tiles in its area, and no other
/// module overlapping it.
pub fn moduleFits(w: selection.World, anchor: Cell, size: Cell) bool {
    for (w.frames.values()) |f| {
        if (f.kind == .module and overlaps(f, anchor, size)) return false;
    }
    const box: frame_mod.Frame = .{ .uid = 0, .kind = .module, .challenge = 0, .anchor = anchor, .size = size };
    for (w.tiles.keys()) |n| if (frame_mod.contains(box, n.cell)) return false;
    return true;
}

/// Select what pasting `bp` at `origin` placed.
pub fn selectPasted(gpa: std.mem.Allocator, w: selection.World, bp: *const Blueprint, origin: Cell, out: *selection.Selection) !void {
    out.clear();
    for (bp.frames.items) |sf| _ = try selection.addItem(gpa, w, blueprint.shift(sf.anchor, origin), out);
    for (bp.tiles.items) |op| {
        const c = blueprint.shift(op.node.cell, origin);
        if (!out.cells.contains(c)) _ = try selection.addItem(gpa, w, c, out);
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    tiles: circuit.Tiles = .empty,
    links: circuit.Links = .empty,
    frames: frame_mod.Frames = .empty,
    sel: selection.Selection = .{},

    fn deinit(f: *Fixture) void {
        f.tiles.deinit(testing.allocator);
        f.links.deinit(testing.allocator);
        f.frames.deinit(testing.allocator);
        f.sel.deinit(testing.allocator);
    }

    fn world(f: *const Fixture) selection.World {
        return .{ .tiles = &f.tiles, .links = &f.links, .frames = &f.frames };
    }

    fn put(f: *Fixture, n: Node, t: protocol.Tile) !void {
        try f.tiles.put(testing.allocator, n, t);
    }

    fn link(f: *Fixture, a: Node, b: Node) !void {
        try f.links.put(testing.allocator, Link.between(a, b).?, {});
    }
};

fn cell(x: i32, y: i32) Cell {
    return .{ .x = x, .y = y };
}

test "capture: tiles on both layers, relative to the bounding box, with state and rotation" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    // A toggle (on) at (10,5), a wire on top and one under at (11,5), and a
    // gate turned south anchored at (12,4).
    try f.put(.top(cell(10, 5)), .{ .kind = .toggle, .on = 1 });
    try f.put(.top(cell(11, 5)), .{ .kind = .wire, .color = 3 });
    try f.put(.under(cell(11, 5)), .{ .kind = .wire });
    for (0..gate.parts) |p| {
        const part: u8 = @intCast(p);
        try f.put(.top(gate.partCell(cell(12, 4), part, 1)), .{ .kind = .nand, .part = part, .rot = 1 });
    }
    try selection.addRect(gpa, f.world(), cell(10, 4), cell(14, 6), &f.sel);
    var copy = (try capture(gpa, f.world(), &f.sel)).?;
    defer copy.bp.deinit(gpa);

    try testing.expectEqual(cell(10, 4), copy.origin);
    try testing.expectEqual(cell(5, 3), copy.bp.size);
    try testing.expectEqual(@as(usize, 3 + 9), copy.bp.tiles.items.len);
    try testing.expectEqual(@as(usize, 1), copy.bp.gates());
    var toggle_on = false;
    var under = false;
    for (copy.bp.tiles.items) |op| {
        if (op.tile.kind == .toggle) {
            try testing.expectEqual(cell(0, 1), op.node.cell);
            toggle_on = op.tile.on == 1;
        }
        if (op.node.layer == .under) {
            try testing.expectEqual(cell(1, 1), op.node.cell);
            under = true;
        }
        if (op.tile.kind == .nand) try testing.expectEqual(@as(u8, 1), op.tile.rot);
        if (op.tile.kind == .wire and op.node.layer == .top) try testing.expectEqual(@as(u8, 3), op.tile.color);
    }
    try testing.expect(toggle_on and under);
}

test "capture: links between copied nodes are kept, links leaving the copy are dropped" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    for (0..4) |x| try f.put(.top(cell(@intCast(x), 0)), .{ .kind = .wire });
    try f.link(.top(cell(0, 0)), .top(cell(1, 0)));
    try f.link(.top(cell(1, 0)), .top(cell(2, 0)));
    try f.link(.top(cell(2, 0)), .top(cell(3, 0)));
    for (0..3) |x| try f.sel.cells.put(gpa, cell(@intCast(x), 0), {});
    var copy = (try capture(gpa, f.world(), &f.sel)).?;
    defer copy.bp.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), copy.bp.tiles.items.len);
    try testing.expectEqual(@as(usize, 2), copy.bp.links.items.len);
    for (copy.bp.links.items) |l| {
        for (l.ends()) |e| try testing.expect(e.cell.x >= 0 and e.cell.x < 3);
    }
}

test "capture: challenge pins are never copied, nor their links" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    try f.put(.top(cell(0, 0)), challenge.pinTile(0, .input, 0));
    try f.put(.top(cell(1, 0)), .{ .kind = .wire });
    try f.link(.top(cell(0, 0)), .top(cell(1, 0)));
    // Even if a pin cell ends up in the selection, it's left out.
    try f.sel.cells.put(gpa, cell(0, 0), {});
    try f.sel.cells.put(gpa, cell(1, 0), {});
    var copy = (try capture(gpa, f.world(), &f.sel)).?;
    defer copy.bp.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), copy.bp.tiles.items.len);
    try testing.expectEqual(protocol.TileKind.wire, copy.bp.tiles.items[0].tile.kind);
    try testing.expectEqual(cell(0, 0), copy.bp.tiles.items[0].node.cell);
    try testing.expectEqual(@as(usize, 0), copy.bp.links.items.len);

    // Only a pin: nothing to copy.
    f.sel.clear();
    try f.sel.cells.put(gpa, cell(0, 0), {});
    try testing.expect(try capture(gpa, f.world(), &f.sel) == null);
}

test "capture: modules come with their contents and nested modules" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    try f.frames.put(gpa, 1, .{ .uid = 1, .kind = .module, .challenge = 2, .anchor = cell(20, 10), .size = cell(8, 6) });
    try f.frames.put(gpa, 2, .{ .uid = 2, .kind = .module, .challenge = 0, .anchor = cell(22, 11), .size = cell(3, 3) });
    try f.put(.top(cell(20, 12)), .{ .kind = .port, .color = 2, .part = 0, .rot = 0 });
    try f.put(.top(cell(21, 12)), .{ .kind = .wire });
    try f.link(.top(cell(20, 12)), .top(cell(21, 12)));
    try f.put(.top(cell(30, 12)), .{ .kind = .wire }); // outside
    _ = try selection.addItem(gpa, f.world(), cell(26, 14), &f.sel);
    var copy = (try capture(gpa, f.world(), &f.sel)).?;
    defer copy.bp.deinit(gpa);
    try testing.expectEqual(cell(20, 10), copy.origin);
    try testing.expectEqual(cell(8, 6), copy.bp.size);
    try testing.expectEqual(@as(usize, 2), copy.bp.frames.items.len);
    try testing.expectEqual(@as(usize, 2), copy.bp.tiles.items.len);
    try testing.expectEqual(@as(usize, 1), copy.bp.links.items.len);
    var nested = false;
    for (copy.bp.frames.items) |sf| {
        if (sf.challenge == 0) {
            try testing.expectEqual(cell(2, 1), sf.anchor);
            nested = true;
        } else try testing.expectEqual(cell(0, 0), sf.anchor);
    }
    try testing.expect(nested);
}

test "fits: refuses occupied cells and modules over tiles or other modules" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    var bp: Blueprint = .{ .size = cell(4, 3) };
    defer bp.deinit(gpa);
    try bp.tiles.append(gpa, .{ .node = .top(cell(0, 0)), .tile = .{ .kind = .wire } });
    try bp.frames.append(gpa, .{ .anchor = cell(1, 0), .size = cell(3, 3), .challenge = 0 });

    try testing.expect(fits(f.world(), &bp, cell(0, 0)));
    try f.put(.under(cell(5, 5)), .{ .kind = .wire });
    try testing.expect(!fits(f.world(), &bp, cell(5, 5))); // the wire's cell
    try testing.expect(!fits(f.world(), &bp, cell(3, 4))); // inside the module
    try testing.expect(fits(f.world(), &bp, cell(5, 6)));
    try f.frames.put(gpa, 9, .{ .uid = 9, .kind = .module, .challenge = 0, .anchor = cell(20, 20), .size = cell(2, 2) });
    try testing.expect(!fits(f.world(), &bp, cell(18, 19)));
    try testing.expect(fits(f.world(), &bp, cell(22, 20)));
}

test "selectPasted selects the copy: modules whole, gates whole" {
    var f: Fixture = .{};
    defer f.deinit();
    const gpa = testing.allocator;
    var bp: Blueprint = .{ .size = cell(5, 3) };
    defer bp.deinit(gpa);
    try bp.tiles.append(gpa, .{ .node = .top(cell(0, 0)), .tile = .{ .kind = .wire } });
    try bp.frames.append(gpa, .{ .anchor = cell(2, 0), .size = cell(3, 3), .challenge = 0 });
    try f.put(.top(cell(10, 10)), .{ .kind = .wire });
    try f.frames.put(gpa, 5, .{ .uid = 5, .kind = .module, .challenge = 0, .anchor = cell(12, 10), .size = cell(3, 3) });
    try f.put(.top(cell(40, 40)), .{ .kind = .wire }); // not pasted
    try selectPasted(gpa, f.world(), &bp, cell(10, 10), &f.sel);
    try testing.expectEqual(@as(usize, 1), f.sel.frames.count());
    try testing.expectEqual(@as(usize, 1), f.sel.cells.count());
    try testing.expect(f.sel.cells.contains(cell(10, 10)));
}
