//! Blueprints: copies of circuits you built, to paste again elsewhere.
//!
//! When the user saves a board (a passing challenge board, or a custom board
//! with its own pins), its circuit is captured: every node
//! connected to the board's pins through links (a gate counts as one piece:
//! reaching any of its cells takes all nine), plus the board's size and where
//! each pin sits on its border. Everything is stored relative to the board's
//! top-left cell.
//!
//! A blueprint is used two ways:
//! - Opened (EDIT): the board comes back at its saved size with the pins
//!   where they were and the circuit wired to them.
//! - Pasted (as a component): a module frame of the board's size, with a
//!   port where each pin was, wired to a plain copy of the circuit. Modules
//!   inside the circuit (components it was built from) come along too.
//!
//! Blueprints are stored as bytes (see `encode`), so the client can keep them
//! between sessions. Nested modules keep their custom component's name, so a
//! paste shows it on every client.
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
const TileOp = protocol.TileOp;

pub const Pin = extern struct {
    cell: Cell,
    /// 0 = input, 1 = output (as `Tile.color` of a port).
    kind: u8,
    index: u8,
    _pad: [2]u8 = .{ 0, 0 },

    pub fn pinKind(p: Pin) challenge.PinKind {
        return if (p.kind == 0) .input else .output;
    }
};

/// A module frame inside the circuit, relative to the board's top-left.
pub const SubFrame = extern struct {
    anchor: Cell,
    size: Cell,
    challenge: u8,
    /// Custom components: the name (as `protocol.Frame.name`).
    name: protocol.Name = @splat(0),
    _pad: u8 = 0,

    /// The module frame this describes, with the board's top-left at `origin`.
    pub fn frame(sf: SubFrame, uid: u32, origin: Cell) protocol.Frame {
        return .{ .uid = uid, .kind = .module, .challenge = sf.challenge, .anchor = shift(sf.anchor, origin), .size = sf.size, .name = sf.name };
    }
};

/// `SubFrame` in format 3 (no names).
const SubFrame3 = extern struct {
    anchor: Cell,
    size: Cell,
    challenge: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const Blueprint = struct {
    /// The board's size (the pasted module's size).
    size: Cell = .{ .x = challenge.width, .y = challenge.height },
    /// Circuit tiles; cells relative to the board's top-left.
    tiles: std.ArrayList(TileOp) = .empty,
    /// Links between circuit tiles.
    links: std.ArrayList(Link) = .empty,
    /// Where each pin was.
    pins: std.ArrayList(Pin) = .empty,
    /// Links from the circuit to the pins.
    pin_links: std.ArrayList(Link) = .empty,
    /// Modules the circuit contains.
    frames: std.ArrayList(SubFrame) = .empty,

    pub fn deinit(bp: *Blueprint, gpa: std.mem.Allocator) void {
        bp.tiles.deinit(gpa);
        bp.links.deinit(gpa);
        bp.pins.deinit(gpa);
        bp.pin_links.deinit(gpa);
        bp.frames.deinit(gpa);
    }

    pub fn gates(bp: *const Blueprint) usize {
        var n: usize = 0;
        for (bp.tiles.items) |op| n += @intFromBool(op.tile.kind == .nand and op.tile.part == 0);
        return n;
    }

    pub fn hasLink(bp: *const Blueprint, l: Link) bool {
        for (bp.links.items) |x| if (std.meta.eql(x, l)) return true;
        for (bp.pin_links.items) |x| if (std.meta.eql(x, l)) return true;
        return false;
    }

    /// Top-left cell for a paste centered on `center`.
    pub fn originForCenter(bp: *const Blueprint, center: Cell) Cell {
        return .{ .x = center.x - @divTrunc(bp.size.x, 2), .y = center.y - @divTrunc(bp.size.y, 2) };
    }

    /// Whether the circuit and the pins land on empty cells at `origin`.
    /// With `ignore_pins`, challenge pins count as free (they're about to be
    /// replaced).
    pub fn fits(bp: *const Blueprint, tiles: *const circuit.Tiles, origin: Cell, ignore_pins: bool) bool {
        for (bp.tiles.items) |op| if (!free(tiles, shift(op.node.cell, origin), ignore_pins)) return false;
        for (bp.pins.items) |p| if (!free(tiles, shift(p.cell, origin), ignore_pins)) return false;
        return true;
    }

    const magic = "BP4\x00";
    const magic3 = "BP3\x00";

    const Header = extern struct {
        size: Cell,
        tiles: u32,
        links: u32,
        pins: u32,
        pin_links: u32,
        frames: u32,
    };

    /// Bytes: "BP4\0", a `Header`, then the tiles, links, pins, pin links
    /// and frames. Format 4 is format 3 with names in the frames (modules of
    /// custom components). Older formats are still read; see `decode`.
    pub fn encode(bp: *const Blueprint, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const h: Header = .{
            .size = bp.size,
            .tiles = @intCast(bp.tiles.items.len),
            .links = @intCast(bp.links.items.len),
            .pins = @intCast(bp.pins.items.len),
            .pin_links = @intCast(bp.pin_links.items.len),
            .frames = @intCast(bp.frames.items.len),
        };
        try out.appendSlice(gpa, magic);
        try out.appendSlice(gpa, std.mem.asBytes(&h));
        try out.appendSlice(gpa, std.mem.sliceAsBytes(bp.tiles.items));
        try out.appendSlice(gpa, std.mem.sliceAsBytes(bp.links.items));
        try out.appendSlice(gpa, std.mem.sliceAsBytes(bp.pins.items));
        try out.appendSlice(gpa, std.mem.sliceAsBytes(bp.pin_links.items));
        try out.appendSlice(gpa, std.mem.sliceAsBytes(bp.frames.items));
        return out.toOwnedSlice(gpa);
    }

    /// Read a blueprint for challenge `id`. Blueprints saved before boards
    /// could be resized (formats 1 and 2) are converted: they get the default
    /// board size and pin positions, and the circuit is placed where it was
    /// on its board (format 2) or in the middle (format 1).
    pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, id: u8) !Blueprint {
        var bp: Blueprint = .{};
        errdefer bp.deinit(gpa);
        var r: Reader = .{ .bytes = bytes };
        const v4 = std.mem.startsWith(u8, bytes, magic);
        if (v4 or std.mem.startsWith(u8, bytes, magic3)) {
            r.bytes = bytes[magic.len..];
            const h = try r.one(Header);
            if (h.size.x < 1 or h.size.y < 1 or h.size.x > protocol.max_frame_size or h.size.y > protocol.max_frame_size) return error.BadBlueprint;
            bp.size = h.size;
            try r.many(gpa, TileOp, h.tiles, &bp.tiles);
            try r.many(gpa, Link, h.links, &bp.links);
            try r.many(gpa, Pin, h.pins, &bp.pins);
            try r.many(gpa, Link, h.pin_links, &bp.pin_links);
            if (v4) {
                try r.many(gpa, SubFrame, h.frames, &bp.frames);
                for (bp.frames.items) |*sf| {
                    sf._pad = 0;
                    const f = sf.frame(0, .{ .x = 0, .y = 0 });
                    if (!f.nameOk()) return error.BadBlueprint;
                }
            } else {
                var old: std.ArrayList(SubFrame3) = .empty;
                defer old.deinit(gpa);
                try r.many(gpa, SubFrame3, h.frames, &old);
                for (old.items) |sf| try bp.frames.append(gpa, .{ .anchor = sf.anchor, .size = sf.size, .challenge = sf.challenge });
            }
            return bp;
        }

        // Formats 1 and 2: cells relative to the circuit's bounding box.
        var offset: ?Cell = null;
        if (std.mem.startsWith(u8, bytes, "BP2\x00")) {
            r.bytes = bytes[4..];
            const H2 = extern struct { offset: Cell, has_offset: u32, tiles: u32, links: u32, pin_links: u32 };
            const h = try r.one(H2);
            if (h.has_offset != 0) offset = h.offset;
            try r.many(gpa, TileOp, h.tiles, &bp.tiles);
            try r.many(gpa, Link, h.links, &bp.links);
            try r.many(gpa, Link, h.pin_links, &bp.pin_links);
        } else {
            const count = try r.one(u32);
            try r.many(gpa, TileOp, count, &bp.tiles);
            try r.many(gpa, Link, @intCast(r.bytes.len / @sizeOf(Link)), &bp.links);
        }
        var extent: Cell = .{ .x = 0, .y = 0 };
        for (bp.tiles.items) |op| {
            extent.x = @max(extent.x, op.node.cell.x + 1);
            extent.y = @max(extent.y, op.node.cell.y + 1);
        }
        const board_size = if (challenge.get(id)) |c| challenge.boardSize(c) else Cell{ .x = challenge.width, .y = challenge.height };
        bp.size = board_size;
        const off = offset orelse Cell{ .x = @divTrunc(board_size.x - extent.x, 2), .y = @divTrunc(board_size.y - extent.y, 2) };
        for (bp.tiles.items) |*op| op.node = shiftNode(op.node, off);
        for (bp.links.items) |*l| l.* = shiftLink(l.*, off);
        for (bp.pin_links.items) |*l| l.* = shiftLink(l.*, off);
        if (challenge.get(id) != null) {
            var it = challenge.defaultPins(.{ .x = 0, .y = 0 }, id);
            while (it.next()) |p| {
                const pin = challenge.pinOf(p.tile).?;
                try bp.pins.append(gpa, .{ .cell = p.cell, .kind = @intFromBool(pin.kind == .output), .index = pin.index });
            }
        }
        return bp;
    }
};

const Reader = struct {
    bytes: []const u8,

    fn one(r: *Reader, comptime T: type) !T {
        const v = protocol.read(T, r.bytes) orelse return error.BadBlueprint;
        r.bytes = r.bytes[@sizeOf(T)..];
        return v;
    }

    fn many(r: *Reader, gpa: std.mem.Allocator, comptime T: type, n: u32, out: *std.ArrayList(T)) !void {
        const len = @as(usize, n) * @sizeOf(T);
        if (r.bytes.len < len) return error.BadBlueprint;
        var it = protocol.readSlice(T, r.bytes[0..len]);
        while (it.next()) |v| try out.append(gpa, v);
        r.bytes = r.bytes[len..];
    }
};

fn free(tiles: *const circuit.Tiles, c: Cell, ignore_pins: bool) bool {
    if (tiles.contains(.under(c))) return false;
    const t = tiles.get(.top(c)) orelse return true;
    return ignore_pins and challenge.pinOf(t) != null;
}

pub fn shift(c: Cell, by: Cell) Cell {
    return .{ .x = c.x + by.x, .y = c.y + by.y };
}

pub fn shiftNode(n: Node, by: Cell) Node {
    return .{ .cell = shift(n.cell, by), .layer = n.layer };
}

pub fn shiftLink(l: Link, by: Cell) Link {
    const e = l.ends();
    return Link.between(shiftNode(e[0], by), shiftNode(e[1], by)).?;
}

fn isPin(t: Tile) bool {
    return t.kind == .input or t.kind == .output;
}

/// Capture the board: its size, pin positions, and the circuit wired to its
/// pins (with any modules that circuit contains).
pub fn capture(gpa: std.mem.Allocator, tiles: *const circuit.Tiles, links: *const circuit.Links, frames: *const frame_mod.Frames, board: *const challenge.Board) !Blueprint {
    const n_in = board.inputCount();
    const n_out = board.outputCount();
    var seen: std.AutoArrayHashMapUnmanaged(Node, void) = .empty;
    defer seen.deinit(gpa);
    var queue: std.ArrayList(Node) = .empty;
    defer queue.deinit(gpa);

    // Start from what's linked to the pins; never step onto any pin.
    for (0..n_in) |i| try queue.append(gpa, .top(board.pinCell(.input, i)));
    for (0..n_out) |j| try queue.append(gpa, .top(board.pinCell(.output, j)));
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const n = queue.items[head];
        var next: [8 + gate.parts]Node = undefined;
        var count: usize = 0;
        for (circuit.linkedNeighbours(n, links).slice()) |m| {
            next[count] = m;
            count += 1;
        }
        // A gate is one piece: reaching a cell takes the whole gate.
        if (tiles.get(n)) |t| if (t.kind == .nand and n.layer == .top) {
            const rot = gate.rotOf(t);
            const anchor = gate.anchorOf(n.cell, t.part, rot);
            for (0..gate.parts) |p| {
                next[count] = .top(gate.partCell(anchor, @intCast(p), rot));
                count += 1;
            }
        };
        for (next[0..count]) |m| {
            const t = tiles.get(m) orelse continue;
            if (isPin(t)) continue;
            const gop = try seen.getOrPut(gpa, m);
            if (!gop.found_existing) try queue.append(gpa, m);
        }
    }

    const to_board: Cell = .{ .x = -board.anchor.x, .y = -board.anchor.y };
    var bp: Blueprint = .{ .size = board.size };
    errdefer bp.deinit(gpa);
    for (0..n_in) |i| try bp.pins.append(gpa, .{ .cell = shift(board.pinCell(.input, i), to_board), .kind = 0, .index = @intCast(i) });
    for (0..n_out) |j| try bp.pins.append(gpa, .{ .cell = shift(board.pinCell(.output, j), to_board), .kind = 1, .index = @intCast(j) });
    for (bp.pins.items) |p| {
        const cell = shift(p.cell, board.anchor);
        for (Link.aroundNode(.top(cell))) |l| {
            if (!links.contains(l)) continue;
            const e = l.ends();
            const other = if (std.meta.eql(e[0].cell, cell)) e[1] else e[0];
            if (seen.contains(other)) try bp.pin_links.append(gpa, shiftLink(l, to_board));
        }
    }
    for (seen.keys()) |n| {
        try bp.tiles.append(gpa, .{ .node = shiftNode(n, to_board), .tile = tiles.get(n).? });
        for (Link.aroundNode(n)) |l| {
            if (!links.contains(l)) continue;
            const e = l.ends();
            // Each link once (from its first end), and only inside the copy.
            if (!std.meta.eql(e[0], n) or !seen.contains(e[1])) continue;
            try bp.links.append(gpa, shiftLink(l, to_board));
        }
    }
    // Modules the circuit was built from.
    for (frames.values()) |f| {
        if (f.kind != .module) continue;
        const holds = for (seen.keys()) |n| {
            if (frame_mod.contains(f, n.cell)) break true;
        } else false;
        if (holds) try bp.frames.append(gpa, .{ .anchor = shift(f.anchor, to_board), .size = f.size, .challenge = f.challenge, .name = f.name });
    }
    return bp;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "capture takes the circuit between the pins, the pins and the board size" {
    var tiles: circuit.Tiles = .empty;
    defer tiles.deinit(testing.allocator);
    var links: circuit.Links = .empty;
    defer links.deinit(testing.allocator);
    var frames: frame_mod.Frames = .empty;
    defer frames.deinit(testing.allocator);
    const gpa = testing.allocator;

    // NOT board at (10,20): A at (10,26), Y at (27,26). One gate at (15,25).
    const anchor: Cell = .{ .x = 10, .y = 20 };
    var it = challenge.defaultPins(anchor, 0);
    while (it.next()) |p| try tiles.put(gpa, .top(p.cell), p.tile);
    for (0..gate.parts) |p| {
        const part: u8 = @intCast(p);
        try tiles.put(gpa, .top(gate.partCell(.{ .x = 15, .y = 25 }, part, 0)), .{ .kind = .nand, .part = part });
    }
    const path = [_]Cell{ .{ .x = 10, .y = 26 }, .{ .x = 11, .y = 26 }, .{ .x = 12, .y = 26 }, .{ .x = 13, .y = 26 }, .{ .x = 14, .y = 26 }, .{ .x = 14, .y = 25 }, .{ .x = 15, .y = 25 } };
    for (path[1..6]) |c| try tiles.put(gpa, .top(c), .{ .kind = .wire });
    for (path[1..], 1..) |c, i| try links.put(gpa, Link.between(.top(path[i - 1]), .top(c)).?, {});
    try tiles.put(gpa, .top(.{ .x = 14, .y = 27 }), .{ .kind = .wire });
    try links.put(gpa, Link.between(.top(.{ .x = 14, .y = 26 }), .top(.{ .x = 14, .y = 27 })).?, {});
    try links.put(gpa, Link.between(.top(.{ .x = 14, .y = 27 }), .top(.{ .x = 15, .y = 27 })).?, {});
    var prev: Cell = .{ .x = 17, .y = 26 };
    for (18..27) |x| {
        const c: Cell = .{ .x = @intCast(x), .y = 26 };
        try tiles.put(gpa, .top(c), .{ .kind = .wire });
        try links.put(gpa, Link.between(.top(prev), .top(c)).?, {});
        prev = c;
    }
    try links.put(gpa, Link.between(.top(prev), .top(.{ .x = 27, .y = 26 })).?, {});
    try tiles.put(gpa, .top(.{ .x = 30, .y = 30 }), .{ .kind = .wire }); // stray
    // A module the circuit runs through, and one it doesn't touch.
    try frames.put(gpa, 7, .{ .uid = 7, .kind = .module, .challenge = 1, .anchor = .{ .x = 14, .y = 24 }, .size = .{ .x = 5, .y = 5 } });
    try frames.put(gpa, 8, .{ .uid = 8, .kind = .module, .challenge = 1, .anchor = .{ .x = 40, .y = 40 }, .size = .{ .x = 3, .y = 3 } });

    var board: challenge.Board = .{ .uid = 1, .anchor = anchor, .size = .{ .x = challenge.width, .y = challenge.height }, .id = 0 };
    board.inputs[0] = .{ .x = 10, .y = 26 };
    board.outputs[0] = .{ .x = 27, .y = 26 };
    var bp = try capture(gpa, &tiles, &links, &frames, &board);
    defer bp.deinit(gpa);
    try testing.expectEqual(@as(usize, 6 + 9 + 9), bp.tiles.items.len);
    try testing.expectEqual(@as(usize, 1), bp.gates());
    try testing.expectEqual(@as(usize, 16), bp.links.items.len);
    try testing.expectEqual(@as(usize, 2), bp.pin_links.items.len);
    try testing.expectEqual(@as(usize, 2), bp.pins.items.len);
    try testing.expectEqual(Cell{ .x = 0, .y = 6 }, bp.pins.items[0].cell);
    try testing.expectEqual(Cell{ .x = 17, .y = 6 }, bp.pins.items[1].cell);
    try testing.expectEqual(@as(usize, 1), bp.frames.items.len);
    try testing.expectEqual(Cell{ .x = 4, .y = 4 }, bp.frames.items[0].anchor);

    // Round trip through bytes.
    const bytes = try bp.encode(gpa);
    defer gpa.free(bytes);
    var back = try Blueprint.decode(gpa, bytes, 0);
    defer back.deinit(gpa);
    try testing.expectEqual(bp.size, back.size);
    try testing.expectEqualSlices(TileOp, bp.tiles.items, back.tiles.items);
    try testing.expectEqualSlices(Link, bp.links.items, back.links.items);
    try testing.expectEqualSlices(Pin, bp.pins.items, back.pins.items);
    try testing.expectEqualSlices(Link, bp.pin_links.items, back.pin_links.items);
    try testing.expectEqualSlices(SubFrame, bp.frames.items, back.frames.items);
}

test "custom boards capture their own pins and named modules; format 3 still loads" {
    const gpa = testing.allocator;
    var tiles: circuit.Tiles = .empty;
    defer tiles.deinit(gpa);
    var links: circuit.Links = .empty;
    defer links.deinit(gpa);
    var frames: frame_mod.Frames = .empty;
    defer frames.deinit(gpa);
    const id = protocol.custom_challenge;
    // Board at (0,0) 6x4: input A (0,1) -> wire (1,1) -> port of a nested
    // custom module "HA" at (2,0) -> output Y (5,1).
    try tiles.put(gpa, .top(.{ .x = 0, .y = 1 }), challenge.pinTile(id, .input, 0));
    try tiles.put(gpa, .top(.{ .x = 5, .y = 1 }), challenge.pinTile(id, .output, 0));
    try tiles.put(gpa, .top(.{ .x = 1, .y = 1 }), .{ .kind = .wire });
    try tiles.put(gpa, .top(.{ .x = 2, .y = 1 }), .{ .kind = .port, .color = id });
    try tiles.put(gpa, .top(.{ .x = 3, .y = 1 }), .{ .kind = .port, .color = id, .rot = 1 });
    try tiles.put(gpa, .top(.{ .x = 4, .y = 1 }), .{ .kind = .wire });
    var prev: Cell = .{ .x = 0, .y = 1 };
    for (1..6) |x| {
        const c: Cell = .{ .x = @intCast(x), .y = 1 };
        try links.put(gpa, Link.between(.top(prev), .top(c)).?, {});
        prev = c;
    }
    try frames.put(gpa, 2, .{ .uid = 2, .kind = .module, .challenge = id, .anchor = .{ .x = 2, .y = 0 }, .size = .{ .x = 2, .y = 3 }, .name = protocol.makeName("HA").? });
    try frames.put(gpa, 1, .{ .uid = 1, .kind = .board, .challenge = id, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 6, .y = 4 }, .name = protocol.makeName("WRAP").? });
    var boards: std.ArrayList(challenge.Board) = .empty;
    defer boards.deinit(gpa);
    try challenge.findBoards(gpa, &tiles, &frames, &boards);
    try testing.expectEqual(@as(usize, 1), boards.items.len);
    var bp = try capture(gpa, &tiles, &links, &frames, &boards.items[0]);
    defer bp.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), bp.pins.items.len);
    try testing.expectEqual(@as(usize, 4), bp.tiles.items.len);
    try testing.expectEqual(@as(usize, 2), bp.pin_links.items.len);
    try testing.expectEqual(@as(usize, 1), bp.frames.items.len);
    const nested = bp.frames.items[0].frame(9, .{ .x = 10, .y = 10 });
    try testing.expectEqualStrings("HA", nested.nameText());
    try testing.expectEqual(Cell{ .x = 12, .y = 10 }, nested.anchor);

    const bytes = try bp.encode(gpa);
    defer gpa.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "BP4\x00"));
    var back = try Blueprint.decode(gpa, bytes, id);
    defer back.deinit(gpa);
    try testing.expectEqualSlices(SubFrame, bp.frames.items, back.frames.items);

    // A bad name in a stored frame is rejected.
    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    const name_at = bytes.len - @sizeOf(SubFrame) + @offsetOf(SubFrame, "name");
    bad[name_at] = 'a';
    try testing.expectError(error.BadBlueprint, Blueprint.decode(gpa, bad, id));

    // The same blueprint in format 3: frames without names.
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    try old.appendSlice(gpa, "BP3\x00");
    try old.appendSlice(gpa, bytes[4 .. bytes.len - @sizeOf(SubFrame)]);
    const sf3: SubFrame3 = .{ .anchor = .{ .x = 2, .y = 0 }, .size = .{ .x = 2, .y = 3 }, .challenge = 1 };
    try old.appendSlice(gpa, std.mem.asBytes(&sf3));
    var v3 = try Blueprint.decode(gpa, old.items, 1);
    defer v3.deinit(gpa);
    try testing.expectEqualSlices(TileOp, bp.tiles.items, v3.tiles.items);
    try testing.expectEqual(@as(u8, 1), v3.frames.items[0].challenge);
    const v3f = v3.frames.items[0].frame(0, .{ .x = 0, .y = 0 });
    try testing.expectEqualStrings("", v3f.nameText());
}

test "blueprints in the first format load onto a default board" {
    const gpa = testing.allocator;
    // Two linked wires at bounding-box cells (0,0) and (1,0).
    const ops = [_]TileOp{ .{ .node = .top(.{ .x = 0, .y = 0 }), .tile = .{ .kind = .wire } }, .{ .node = .top(.{ .x = 1, .y = 0 }), .tile = .{ .kind = .wire } } };
    const l = Link.between(ops[0].node, ops[1].node).?;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    const count: u32 = 2;
    try old.appendSlice(gpa, std.mem.asBytes(&count));
    try old.appendSlice(gpa, std.mem.sliceAsBytes(&ops));
    try old.appendSlice(gpa, std.mem.asBytes(&l));
    var bp = try Blueprint.decode(gpa, old.items, 1);
    defer bp.deinit(gpa);
    try testing.expectEqual(Cell{ .x = challenge.width, .y = challenge.height }, bp.size);
    try testing.expectEqual(Cell{ .x = 8, .y = 6 }, bp.tiles.items[0].node.cell); // centered
    try testing.expectEqual(@as(usize, 3), bp.pins.items.len); // AND: A, B, Y
    try testing.expectEqual(@as(usize, 1), bp.links.items.len);
}
