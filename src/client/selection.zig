//! Selecting and moving components.
//!
//! A selection is a set of cells plus a set of module frames. Selecting a
//! cell takes everything in it (both layers); selecting any cell of a gate
//! takes the whole gate, and selecting anything inside a pasted module takes
//! the whole module (its frame, every tile inside it, and modules nested in
//! it). Challenge pins are moved separately (along their board's border), so
//! they can't be selected.
//!
//! Moving shifts every selected node and frame by a whole number of cells.
//! Links between two moved nodes move with them; links from a moved node to
//! something left behind are dropped (the cells are no longer adjacent).
//! A move is only allowed if every destination cell is empty or is itself
//! part of the selection (and therefore vacated).
const std = @import("std");
const protocol = @import("shared").protocol;
const circuit = @import("circuit.zig");
const gate = @import("gate.zig");
const challenge = @import("challenge.zig");
const frame_mod = @import("frame.zig");

const Cell = protocol.Cell;
const Node = protocol.Node;
const Tile = protocol.Tile;
const Link = protocol.Link;

pub const Cells = std.AutoArrayHashMapUnmanaged(Cell, void);
pub const FrameSet = std.AutoArrayHashMapUnmanaged(u32, void);

pub const Selection = struct {
    cells: Cells = .empty,
    frames: FrameSet = .empty,

    pub fn deinit(s: *Selection, gpa: std.mem.Allocator) void {
        s.cells.deinit(gpa);
        s.frames.deinit(gpa);
    }

    pub fn clear(s: *Selection) void {
        s.cells.clearRetainingCapacity();
        s.frames.clearRetainingCapacity();
    }

    pub fn isEmpty(s: *const Selection) bool {
        return s.cells.count() == 0 and s.frames.count() == 0;
    }
};

/// What the selection functions look at.
pub const World = struct {
    tiles: *const circuit.Tiles,
    links: *const circuit.Links,
    frames: *const frame_mod.Frames,
};

pub fn shifted(c: Cell, d: Cell) Cell {
    return .{ .x = c.x + d.x, .y = c.y + d.y };
}

pub fn shiftedNode(n: Node, d: Cell) Node {
    return .{ .cell = shifted(n.cell, d), .layer = n.layer };
}

fn occupied(tiles: *const circuit.Tiles, c: Cell) bool {
    return tiles.contains(.top(c)) or tiles.contains(.under(c));
}

/// Whether the cell holds something that can be selected and moved: a tile
/// (other than a challenge pin), or any cell of a module.
pub fn movable(w: World, c: Cell) bool {
    if (frame_mod.moduleAt(w.frames, c) != null) return true;
    if (w.tiles.get(.top(c))) |t| return challenge.pinOf(t) == null;
    return w.tiles.contains(.under(c));
}

/// Add a module (and every tile and module inside it) to `out`.
fn addModule(gpa: std.mem.Allocator, w: World, m: frame_mod.Frame, out: *Selection) !void {
    for (w.frames.values()) |f| {
        if (f.kind == .module and frame_mod.within(f, m)) try out.frames.put(gpa, f.uid, {});
    }
    for (w.tiles.keys()) |n| if (frame_mod.contains(m, n.cell)) try out.cells.put(gpa, n.cell, {});
}

/// Add the item at `c` to `out`: the module it's in, the whole gate it
/// belongs to, or the cell itself. Returns false if there's nothing movable.
pub fn addItem(gpa: std.mem.Allocator, w: World, c: Cell, out: *Selection) !bool {
    if (!movable(w, c)) return false;
    if (frame_mod.moduleAt(w.frames, c)) |m| {
        try addModule(gpa, w, m, out);
        return true;
    }
    const t = w.tiles.get(.top(c)) orelse {
        try out.cells.put(gpa, c, {});
        return true;
    };
    if (t.kind != .nand) {
        try out.cells.put(gpa, c, {});
        return true;
    }
    const rot = gate.rotOf(t);
    const anchor = gate.anchorOf(c, t.part, rot);
    for (0..gate.parts) |p| try out.cells.put(gpa, gate.partCell(anchor, @intCast(p), rot), {});
    return true;
}

/// Add every item touching the inclusive cell rect [lo, hi].
pub fn addRect(gpa: std.mem.Allocator, w: World, lo: Cell, hi: Cell, out: *Selection) !void {
    const box: frame_mod.Frame = .{ .uid = 0, .kind = .module, .challenge = 0, .anchor = lo, .size = .{ .x = hi.x - lo.x + 1, .y = hi.y - lo.y + 1 } };
    for (w.frames.values()) |f| {
        if (f.kind != .module or out.frames.contains(f.uid)) continue;
        const overlaps = f.anchor.x <= hi.x and f.anchor.x + f.size.x > lo.x and f.anchor.y <= hi.y and f.anchor.y + f.size.y > lo.y;
        if (overlaps) _ = try addItem(gpa, w, f.anchor, out);
    }
    for (w.tiles.keys()) |n| {
        if (!frame_mod.contains(box, n.cell) or out.cells.contains(n.cell)) continue;
        _ = try addItem(gpa, w, n.cell, out);
    }
}

/// Drop cells and frames that no longer exist (e.g. erased by someone else).
pub fn prune(w: World, sel: *Selection) void {
    var i: usize = sel.cells.count();
    while (i > 0) {
        i -= 1;
        const c = sel.cells.keys()[i];
        if (!occupied(w.tiles, c) or !movable(w, c)) sel.cells.swapRemoveAt(i);
    }
    i = sel.frames.count();
    while (i > 0) {
        i -= 1;
        if (!w.frames.contains(sel.frames.keys()[i])) sel.frames.swapRemoveAt(i);
    }
}

/// Whether moving the selection by `d` lands only on free (or vacated) cells.
pub fn canMove(w: World, sel: *const Selection, d: Cell) bool {
    for (sel.cells.keys()) |c| {
        if (!occupied(w.tiles, c)) continue;
        const to = shifted(c, d);
        if (sel.cells.contains(to)) continue;
        if (occupied(w.tiles, to)) return false;
    }
    return true;
}

/// Whether the link joins two selected cells (and so moves along).
pub fn internal(sel: *const Selection, l: Link) bool {
    const e = l.ends();
    return sel.cells.contains(e[0].cell) and sel.cells.contains(e[1].cell);
}

/// What a move does, as replicated ops: remove `nodes` (which drops every
/// link touching them), place each tile again at `node + d`, restore the
/// internal `links` shifted by `d`, and move `frames`.
pub const Plan = struct {
    nodes: std.ArrayList(protocol.TileOp) = .empty,
    links: std.ArrayList(Link) = .empty,
    frames: std.ArrayList(frame_mod.Frame) = .empty,

    pub fn deinit(p: *Plan, gpa: std.mem.Allocator) void {
        p.nodes.deinit(gpa);
        p.links.deinit(gpa);
        p.frames.deinit(gpa);
    }
};

pub fn plan(gpa: std.mem.Allocator, w: World, sel: *const Selection) !Plan {
    var p: Plan = .{};
    errdefer p.deinit(gpa);
    for (sel.cells.keys()) |c| {
        inline for (.{ Node.top(c), Node.under(c) }) |n| {
            if (w.tiles.get(n)) |t| {
                try p.nodes.append(gpa, .{ .node = n, .tile = t });
                for (Link.aroundNode(n)) |l| {
                    if (!w.links.contains(l) or !internal(sel, l)) continue;
                    // Each internal link is seen from both ends; keep it once.
                    if (std.meta.eql(l.ends()[0], n)) try p.links.append(gpa, l);
                }
            }
        }
    }
    for (sel.frames.keys()) |uid| if (w.frames.get(uid)) |f| try p.frames.append(gpa, f);
    return p;
}

/// The link `l` moved by `d`.
pub fn shiftLink(l: Link, d: Cell) Link {
    const e = l.ends();
    return Link.between(shiftedNode(e[0], d), shiftedNode(e[1], d)).?;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    tiles: circuit.Tiles = .empty,
    links: circuit.Links = .empty,
    frames: frame_mod.Frames = .empty,
    sel: Selection = .{},

    fn deinit(f: *Fixture) void {
        f.tiles.deinit(testing.allocator);
        f.links.deinit(testing.allocator);
        f.frames.deinit(testing.allocator);
        f.sel.deinit(testing.allocator);
    }

    fn world(f: *const Fixture) World {
        return .{ .tiles = &f.tiles, .links = &f.links, .frames = &f.frames };
    }

    fn wire(f: *Fixture, x: i32, y: i32) !void {
        try f.tiles.put(testing.allocator, .top(.{ .x = x, .y = y }), .{ .kind = .wire });
    }

    fn link(f: *Fixture, ax: i32, ay: i32, bx: i32, by: i32) !void {
        try f.links.put(testing.allocator, Link.between(.top(.{ .x = ax, .y = ay }), .top(.{ .x = bx, .y = by })).?, {});
    }

    fn gateAt(f: *Fixture, x: i32, y: i32, rot: gate.Rot) !void {
        for (0..gate.parts) |p| {
            const part: u8 = @intCast(p);
            try f.tiles.put(testing.allocator, .top(gate.partCell(.{ .x = x, .y = y }, part, rot)), .{ .kind = .nand, .part = part, .rot = rot });
        }
    }

    fn select(f: *Fixture, x: i32, y: i32) !void {
        try f.sel.cells.put(testing.allocator, .{ .x = x, .y = y }, {});
    }
};

test "clicking any gate cell selects the whole gate" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.gateAt(4, 4, 1);
    try testing.expect(try addItem(testing.allocator, f.world(), .{ .x = 6, .y = 6 }, &f.sel));
    try testing.expectEqual(@as(usize, 9), f.sel.cells.count());
    try testing.expect(!try addItem(testing.allocator, f.world(), .{ .x = 0, .y = 0 }, &f.sel));
}

test "a rect touching one gate cell takes the whole gate; pins are skipped" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.gateAt(0, 0, 0);
    try f.wire(5, 5);
    try f.tiles.put(testing.allocator, .top(.{ .x = 3, .y = 0 }), challenge.pinTile(0, .input, 0));
    try addRect(testing.allocator, f.world(), .{ .x = 2, .y = 2 }, .{ .x = 5, .y = 5 }, &f.sel);
    try testing.expectEqual(@as(usize, 10), f.sel.cells.count());
    try testing.expect(f.sel.cells.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(!f.sel.cells.contains(.{ .x = 3, .y = 0 }));
}

test "clicking inside a module (even an empty cell) takes the module, nested ones included" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.frames.put(testing.allocator, 1, .{ .uid = 1, .kind = .module, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 10, .y = 6 } });
    try f.frames.put(testing.allocator, 2, .{ .uid = 2, .kind = .module, .challenge = 0, .anchor = .{ .x = 2, .y = 1 }, .size = .{ .x = 3, .y = 3 } });
    try f.wire(0, 2);
    try f.wire(3, 2);
    try f.wire(12, 2); // outside
    try testing.expect(try addItem(testing.allocator, f.world(), .{ .x = 8, .y = 4 }, &f.sel));
    try testing.expectEqual(@as(usize, 2), f.sel.frames.count());
    try testing.expectEqual(@as(usize, 2), f.sel.cells.count());
    var p = try plan(testing.allocator, f.world(), &f.sel);
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), p.frames.items.len);
}

test "internal links move, external ones are dropped" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.wire(0, 0);
    try f.wire(1, 0);
    try f.wire(2, 0);
    try f.link(0, 0, 1, 0);
    try f.link(1, 0, 2, 0);
    try f.select(0, 0);
    try f.select(1, 0);
    var p = try plan(testing.allocator, f.world(), &f.sel);
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), p.nodes.items.len);
    try testing.expectEqual(@as(usize, 1), p.links.items.len);
    const moved = shiftLink(p.links.items[0], .{ .x = 0, .y = 3 });
    try testing.expectEqual(Link.between(.top(.{ .x = 0, .y = 3 }), .top(.{ .x = 1, .y = 3 })).?, moved);
}

test "moves are blocked by other tiles but not by the selection itself" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.wire(0, 0);
    try f.wire(1, 0);
    try f.wire(3, 0);
    try f.select(0, 0);
    try f.select(1, 0);
    try testing.expect(canMove(f.world(), &f.sel, .{ .x = 1, .y = 0 }));
    try testing.expect(!canMove(f.world(), &f.sel, .{ .x = 2, .y = 0 }));
    try testing.expect(canMove(f.world(), &f.sel, .{ .x = 0, .y = 1 }));
    try f.tiles.put(testing.allocator, .under(.{ .x = 0, .y = 1 }), .{ .kind = .wire });
    try testing.expect(!canMove(f.world(), &f.sel, .{ .x = 0, .y = 1 }));
}
