//! Binary wire protocol shared by the server and the WASM client.
//!
//! Every WebSocket message is a single binary frame: one tag byte followed by
//! a tag-specific payload. All multi-byte values are little-endian (both
//! x86_64 and wasm32 are little-endian, so extern structs go over the wire
//! as-is).
const std = @import("std");
const builtin = @import("builtin");

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

/// How often the server broadcasts batched presence. Clients interpolate
/// remote cursors over `interp_ms` so motion stays smooth between ticks
/// (a little longer than one tick absorbs network jitter).
pub const presence_tick_ms = 16;
pub const interp_ms: f32 = 2 * presence_tick_ms;

/// Side length of one canvas cell in world units. Wires snap to cells.
pub const cell_size: f32 = 20;

/// Client -> server.
pub const ClientTag = enum(u8) {
    /// payload: CursorPayload (world coords)
    cursor = 0x01,
    /// payload: none. Pointer left the canvas; hide our cursor for others.
    cursor_hide = 0x02,
    /// payload: TileOp. Setting a node to `.none` also removes its links.
    tile = 0x03,
    /// payload: LinkOp. Only valid between two occupied nodes.
    link = 0x04,
    /// payload: FrameOp
    frame = 0x05,
    _,
};

/// Server -> client.
pub const ServerTag = enum(u8) {
    /// payload: u32 your_user_id, u32 tile_count, tile_count * TileOp,
    /// u32 frame_count, frame_count * Frame, then N * Link (rest of the
    /// message)
    welcome = 0x81,
    /// payload: N * CursorEntry. Batched presence, sent on a server tick.
    /// Contains every visible cursor; users missing from it are hidden.
    cursors = 0x82,
    /// payload: u32 user id
    user_left = 0x83,
    /// payload: TileOp (someone else changed a cell)
    tile = 0x84,
    /// payload: LinkOp (someone else changed a link)
    link = 0x85,
    /// payload: FrameOp (someone else changed a frame)
    frame = 0x86,
    _,
};

pub const CursorPayload = extern struct {
    x: f32,
    y: f32,
};

/// Integer cell coordinates: cell (x, y) covers world
/// [x * cell_size, (x + 1) * cell_size) horizontally, same for y.
pub const Cell = extern struct {
    x: i32,
    y: i32,
};

/// What occupies a cell.
pub const TileKind = enum(u8) {
    none = 0,
    wire = 1,
    /// A switch with an on/off state.
    toggle = 2,
    /// One cell of a 3x3 NAND gate (see `Tile.part`).
    nand = 3,
    /// A challenge input pin: a power source the challenge test drives
    /// (`on` = current state, `part` = input index, `color` = challenge id).
    input = 4,
    /// A challenge output pin: a probe that receives power
    /// (`part` = output index, `color` = challenge id).
    output = 5,
    /// A connection point on a pasted component: conducts like a wire, and
    /// marks where the original challenge's pin was (`color` = challenge id,
    /// `part` = pin index, `rot`: 0 = input, 1 = output).
    port = 6,
    _,
};

/// Number of selectable wire colors (palette lives in the client theme).
pub const wire_color_count = 8;

pub const Tile = extern struct {
    kind: TileKind,
    /// Component state (toggle: 1 = on). Always 0 for wires.
    on: u8 = 0,
    /// Wire color, an index < `wire_color_count`. 0 for other kinds.
    color: u8 = 0,
    /// Multi-cell components: which cell of the footprint this is, in the
    /// component's own (unrotated) frame, row-major (`dy * width + dx`).
    /// 0 for single-cell tiles.
    part: u8 = 0,
    /// Multi-cell components: quarter turns clockwise from facing east
    /// (0 = east, 1 = south, 2 = west, 3 = north). 0 for other tiles.
    rot: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

/// Footprint of a NAND gate, in cells.
pub const nand_size = 3;

/// Limits for challenge pins (`TileKind.input` / `.output`).
pub const max_challenge_inputs = 6;
pub const max_challenge_outputs = 16;

/// A rectangle of cells drawn around a group of tiles:
/// - `board`: a challenge's board (its pins are tiles on the border).
/// - `module`: a pasted component; moves and is deleted as one piece.
pub const FrameKind = enum(u8) { board = 0, module = 1, _ };

pub const Frame = extern struct {
    /// Unique id, chosen by the creating client (user id in the high bits).
    uid: u32,
    kind: FrameKind,
    /// Challenge index.
    challenge: u8,
    _pad: [2]u8 = .{ 0, 0 },
    /// Top-left cell and size in cells.
    anchor: Cell,
    size: Cell,
};

pub const max_frame_size = 64;

/// Create, change (same uid) or remove a frame.
pub const FrameOp = extern struct {
    frame: Frame,
    /// 1 = present, 0 = removed.
    on: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

/// Each cell has two layers: `top` holds any tile; `under` holds a wire that
/// passes beneath the top tile without connecting to it.
pub const Layer = enum(u8) { top = 0, under = 1, _ };

/// One layer of one cell: the unit that holds a tile and that links attach to.
pub const Node = extern struct {
    cell: Cell,
    layer: Layer = .top,
    _pad: [3]u8 = .{ 0, 0, 0 },

    pub fn top(c: Cell) Node {
        return .{ .cell = c, .layer = .top };
    }

    pub fn under(c: Cell) Node {
        return .{ .cell = c, .layer = .under };
    }
};

/// Set a node's tile. `tile.kind == .none` clears it.
pub const TileOp = extern struct {
    node: Node,
    tile: Tile,
};

pub const Side = enum(u2) { north, east, south, west };

/// A connection between nodes in two orthogonally adjacent cells, stored
/// once from the left/top cell: `east` joins `cell` with (x + 1, y), `south`
/// joins it with (x, y + 1). `layers` says which layer each end attaches to:
/// bit 0 = layer at `cell`, bit 1 = layer at the other cell.
pub const Link = extern struct {
    cell: Cell,
    dir: Dir,
    layers: u8 = 0,
    _pad: [2]u8 = .{ 0, 0 },

    pub const Dir = enum(u8) { east = 0, south = 1, _ };

    /// The cell on the other end.
    pub fn other(l: Link) Cell {
        return switch (l.dir) {
            .south => .{ .x = l.cell.x, .y = l.cell.y + 1 },
            else => .{ .x = l.cell.x + 1, .y = l.cell.y },
        };
    }

    /// Both endpoints: [node at `cell`, node at `other()`].
    pub fn ends(l: Link) [2]Node {
        return .{
            .{ .cell = l.cell, .layer = @fromBackingInt(l.layers & 1) },
            .{ .cell = l.other(), .layer = @fromBackingInt((l.layers >> 1) & 1) },
        };
    }

    fn make(first: Node, dir: Dir, second: Node) Link {
        return .{
            .cell = first.cell,
            .dir = dir,
            .layers = (@backingInt(first.layer) & 1) | ((@backingInt(second.layer) & 1) << 1),
        };
    }

    /// The link joining `a` and `b`, or null if their cells aren't adjacent.
    pub fn between(a: Node, b: Node) ?Link {
        const ac = a.cell;
        const bc = b.cell;
        if (ac.y == bc.y and bc.x == ac.x + 1) return make(a, .east, b);
        if (ac.y == bc.y and ac.x == bc.x + 1) return make(b, .east, a);
        if (ac.x == bc.x and bc.y == ac.y + 1) return make(a, .south, b);
        if (ac.x == bc.x and ac.y == bc.y + 1) return make(b, .south, a);
        return null;
    }

    /// The cell across `side` of `c`.
    pub fn neighbour(c: Cell, side: Side) Cell {
        return switch (side) {
            .north => .{ .x = c.x, .y = c.y - 1 },
            .east => .{ .x = c.x + 1, .y = c.y },
            .south => .{ .x = c.x, .y = c.y + 1 },
            .west => .{ .x = c.x - 1, .y = c.y },
        };
    }

    /// The link from `n` across `side` to layer `other_layer` of the neighbour.
    pub fn across(n: Node, side: Side, other_layer: Layer) Link {
        return between(n, .{ .cell = neighbour(n.cell, side), .layer = other_layer }).?;
    }

    /// Every possible link touching node `n` (4 sides x 2 layers).
    pub fn aroundNode(n: Node) [8]Link {
        var out: [8]Link = undefined;
        for (0..4) |s| {
            out[s * 2] = across(n, @fromBackingInt(@intCast(s)), .top);
            out[s * 2 + 1] = across(n, @fromBackingInt(@intCast(s)), .under);
        }
        return out;
    }
};

pub const LinkOp = extern struct {
    link: Link,
    /// 1 = connected, 0 = disconnected.
    on: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const CursorEntry = extern struct {
    user: u32,
    x: f32,
    y: f32,
};

/// Reinterpret the start of `bytes` as a `T`, or null if too short.
pub fn read(comptime T: type, bytes: []const u8) ?T {
    if (bytes.len < @sizeOf(T)) return null;
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), bytes[0..@sizeOf(T)]);
    return out;
}

/// Iterate a packed array of `T` in `bytes` (trailing partial element ignored).
pub fn readSlice(comptime T: type, bytes: []const u8) ReadIter(T) {
    return .{ .bytes = bytes };
}

pub fn ReadIter(comptime T: type) type {
    return struct {
        bytes: []const u8,

        pub fn next(it: *@This()) ?T {
            const v = read(T, it.bytes) orelse return null;
            it.bytes = it.bytes[@sizeOf(T)..];
            return v;
        }
    };
}

/// Encode tag + payload struct into `buf`. Returns the written slice.
pub fn encode(buf: []u8, tag: u8, payload: anytype) []u8 {
    const bytes = std.mem.asBytes(&payload);
    buf[0] = tag;
    @memcpy(buf[1..][0..bytes.len], bytes);
    return buf[0 .. 1 + bytes.len];
}

test "cursor roundtrip" {
    const c: CursorPayload = .{ .x = 1.5, .y = -2 };
    var buf: [16]u8 = undefined;
    const msg = encode(&buf, @backingInt(ClientTag.cursor), c);
    try std.testing.expectEqual(@as(usize, 1 + @sizeOf(CursorPayload)), msg.len);
    const back = read(CursorPayload, msg[1..]).?;
    try std.testing.expectEqual(c.x, back.x);
    try std.testing.expectEqual(c.y, back.y);
}

test "link between adjacent nodes is canonical" {
    const a: Node = .top(.{ .x = 3, .y = 4 });
    const right: Node = .under(.{ .x = 4, .y = 4 });
    const below: Node = .top(.{ .x = 3, .y = 5 });
    const l = Link.between(a, right).?;
    try std.testing.expectEqual(l, Link.between(right, a).?);
    try std.testing.expectEqual(a, l.ends()[0]);
    try std.testing.expectEqual(right, l.ends()[1]);
    try std.testing.expectEqual(Link.Dir.south, Link.between(below, a).?.dir);
    try std.testing.expectEqual(@as(?Link, null), Link.between(a, .top(.{ .x = 4, .y = 5 })));
    // A link reached from either side is the same key.
    try std.testing.expectEqual(l, Link.across(right, .west, .top));
}

test "readSlice iterates entries" {
    const entries = [_]CursorEntry{ .{ .user = 1, .x = 0, .y = 0 }, .{ .user = 2, .x = 3, .y = 4 } };
    var it = readSlice(CursorEntry, std.mem.sliceAsBytes(&entries));
    try std.testing.expectEqual(@as(u32, 1), it.next().?.user);
    try std.testing.expectEqual(@as(u32, 2), it.next().?.user);
    try std.testing.expectEqual(@as(?CursorEntry, null), it.next());
}
