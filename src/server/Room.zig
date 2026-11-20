//! A shared canvas session: the connected clients, everyone's live cursor
//! position, and the authoritative tiles (wires, toggles) and links.
//!
//! Concurrency model:
//! - Each connection runs a reader task and a writer task (see main.zig).
//! - Room state is guarded by `mutex`.
//! - Cursor updates are coalesced: readers only store the latest position,
//!   and a separate ticker task broadcasts one batched presence frame per
//!   tick. Traffic is bounded by the tick rate, not by how fast mice move.
//! - Outgoing messages are refcounted and pushed into each client's bounded
//!   `Io.Queue`. A client whose queue fills up is too slow and gets dropped,
//!   so one bad connection can never stall the room.
const std = @import("std");
const Io = std.Io;
const protocol = @import("shared").protocol;
const persist = @import("persist.zig");

const Room = @This();

const log = std.log.scoped(.room);

pub const tick_interval: Io.Duration = .fromMilliseconds(protocol.presence_tick_ms);

gpa: std.mem.Allocator,
io: Io,
mutex: Io.Mutex = .init,
clients: std.ArrayList(*Client) = .empty,
/// Visible cursors, keyed by user id.
cursors: std.AutoArrayHashMapUnmanaged(u32, protocol.CursorEntry) = .empty,
cursors_dirty: bool = false,
/// Occupied cells. Tile ops are applied and broadcast under `mutex`, so
/// every client sees them in the same order as the server.
tiles: std.AutoArrayHashMapUnmanaged(protocol.Node, protocol.Tile) = .empty,
/// Explicit connections. Invariant: both ends of every link are occupied.
links: std.AutoArrayHashMapUnmanaged(protocol.Link, void) = .empty,
/// Frames (challenge and custom boards, pasted components) by uid. Custom
/// component frames carry their name, so the welcome snapshot is enough to
/// draw them.
frames: std.AutoArrayHashMapUnmanaged(u32, protocol.Frame) = .empty,
next_user: u32 = 1,
/// Tiles, links or frames changed since the last snapshot (see persist.zig).
dirty: bool = false,

/// Upper bound on stored tiles, so one client can't exhaust server memory.
pub const max_tiles = 1 << 20;
pub const max_frames = 1 << 14;

pub fn deinit(room: *Room) void {
    room.clients.deinit(room.gpa);
    room.cursors.deinit(room.gpa);
    room.tiles.deinit(room.gpa);
    room.links.deinit(room.gpa);
    room.frames.deinit(room.gpa);
}

/// An immutable, refcounted outgoing message shared by every recipient.
pub const Message = struct {
    refs: std.atomic.Value(u32),
    bytes: []u8,

    pub fn create(gpa: std.mem.Allocator, bytes: []const u8) !*Message {
        const owned = try gpa.dupe(u8, bytes);
        errdefer gpa.free(owned);
        return createOwned(gpa, owned);
    }

    /// `bytes` is adopted and freed with the message.
    pub fn createOwned(gpa: std.mem.Allocator, bytes: []u8) !*Message {
        const m = gpa.create(Message) catch |err| {
            gpa.free(bytes);
            return err;
        };
        m.* = .{ .refs = .init(1), .bytes = bytes };
        return m;
    }

    pub fn retain(m: *Message) void {
        _ = m.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(m: *Message, gpa: std.mem.Allocator) void {
        if (m.refs.fetchSub(1, .acq_rel) == 1) {
            gpa.free(m.bytes);
            gpa.destroy(m);
        }
    }
};

pub const Client = struct {
    id: u32 = 0,
    /// Display name (see `protocol.UserName`); all zeros = none.
    name: protocol.UserName = @splat(0),
    outbox: Io.Queue(*Message),
    outbox_buf: [256]*Message = undefined,

    /// Must be called on the final memory location (the queue points into
    /// `outbox_buf`).
    pub fn init(c: *Client) void {
        c.* = .{ .outbox = undefined };
        c.outbox = .init(&c.outbox_buf);
    }
};

/// Register a client, assign it a user id, and queue its welcome (which
/// carries a snapshot of every tile and link).
pub fn join(room: *Room, client: *Client) !void {
    try room.mutex.lock(room.io);
    defer room.mutex.unlock(room.io);

    client.id = room.next_user;
    room.next_user += 1;

    const links = room.links.keys();
    const tile_count: u32 = @intCast(room.tiles.count());
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(room.gpa);
    const frame_count: u32 = @intCast(room.frames.count());
    try bytes.ensureTotalCapacity(room.gpa, 13 + tile_count * @sizeOf(protocol.TileOp) + frame_count * @sizeOf(protocol.Frame) + links.len * @sizeOf(protocol.Link));
    bytes.appendAssumeCapacity(@backingInt(protocol.ServerTag.welcome));
    bytes.appendSliceAssumeCapacity(std.mem.asBytes(&client.id));
    bytes.appendSliceAssumeCapacity(std.mem.asBytes(&tile_count));
    for (room.tiles.keys(), room.tiles.values()) |node, tile| {
        const op: protocol.TileOp = .{ .node = node, .tile = tile };
        bytes.appendSliceAssumeCapacity(std.mem.asBytes(&op));
    }
    bytes.appendSliceAssumeCapacity(std.mem.asBytes(&frame_count));
    bytes.appendSliceAssumeCapacity(std.mem.sliceAsBytes(room.frames.values()));
    bytes.appendSliceAssumeCapacity(std.mem.sliceAsBytes(links));
    const msg = try Message.createOwned(room.gpa, try bytes.toOwnedSlice(room.gpa));
    bytes = .empty;
    // The queue is empty at this point, so this never blocks.
    _ = client.outbox.put(room.io, &.{msg}, 1) catch {
        msg.release(room.gpa);
        return error.Closed;
    };

    try room.clients.append(room.gpa, client);
    room.cursors_dirty = true; // newcomer should see existing cursors
    room.broadcastUsersLocked();
    log.info("user {d} joined ({d} online)", .{ client.id, room.clients.items.len });
}

pub fn leave(room: *Room, client: *Client) void {
    room.mutex.lockUncancelable(room.io);
    defer room.mutex.unlock(room.io);

    for (room.clients.items, 0..) |c, i| {
        if (c == client) {
            _ = room.clients.swapRemove(i);
            break;
        }
    }
    _ = room.cursors.swapRemove(client.id);
    // Their challenge boards can't be edited by anyone else, so close them.
    removeBoardsLocked(room, client.id, true);

    var buf: [5]u8 = undefined;
    room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.user_left), client.id), null);
    room.broadcastUsersLocked();
    log.info("user {d} left ({d} online)", .{ client.id, room.clients.items.len });
}

/// Handle one message received from `client`.
pub fn handle(room: *Room, client: *Client, data: []const u8) !void {
    if (data.len < 1) return;
    const tag: protocol.ClientTag = @fromBackingInt(data[0]);

    try room.mutex.lock(room.io);
    defer room.mutex.unlock(room.io);

    switch (tag) {
        .cursor => {
            const p = protocol.read(protocol.CursorPayload, data[1..]) orelse return error.BadMessage;
            if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return error.BadMessage;
            try room.cursors.put(room.gpa, client.id, .{ .user = client.id, .x = p.x, .y = p.y });
            room.cursors_dirty = true;
        },
        .cursor_hide => {
            if (room.cursors.swapRemove(client.id)) room.cursors_dirty = true;
        },
        .tile => {
            const op = protocol.read(protocol.TileOp, data[1..]) orelse return error.BadMessage;
            const valid = validTileOp(op) orelse return error.BadMessage;
            const node = valid.node;
            const tile = valid.tile;
            if (!tileAllowed(node, room.tiles.get(node), tile, room.frames.values(), client.id)) return error.BadMessage;
            const changed = if (tile.kind == .none) blk: {
                if (!room.tiles.swapRemove(node)) break :blk false;
                // Every replica drops the touching links itself on removal.
                for (protocol.Link.aroundNode(node)) |l| _ = room.links.swapRemove(l);
                break :blk true;
            } else blk: {
                const gop = try room.tiles.getOrPut(room.gpa, node);
                if (!gop.found_existing and room.tiles.count() > max_tiles) {
                    _ = room.tiles.swapRemove(node);
                    return error.TooManyTiles;
                }
                const same = gop.found_existing and std.meta.eql(gop.value_ptr.*, tile);
                gop.value_ptr.* = tile;
                break :blk !same;
            };
            if (changed) {
                room.dirty = true;
                var buf: [1 + @sizeOf(protocol.TileOp)]u8 = undefined;
                const out: protocol.TileOp = .{ .node = node, .tile = tile };
                // The sender already applied it locally.
                room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.tile), out), client);
            }
        },
        .link => {
            const op = protocol.read(protocol.LinkOp, data[1..]) orelse return error.BadMessage;
            const l = validLink(op.link) orelse return error.BadMessage;
            const changed = if (op.on != 0) blk: {
                // A link needs a tile on both ends. If one was removed
                // concurrently, drop the op; the sender's replica drops the
                // link too when it receives that removal.
                const ends = l.ends();
                if (!room.tiles.contains(ends[0]) or !room.tiles.contains(ends[1])) break :blk false;
                const gop = try room.links.getOrPut(room.gpa, l);
                break :blk !gop.found_existing;
            } else room.links.swapRemove(l);
            if (changed) {
                room.dirty = true;
                var buf: [1 + @sizeOf(protocol.LinkOp)]u8 = undefined;
                const out: protocol.LinkOp = .{ .link = l, .on = @intFromBool(op.on != 0) };
                room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.link), out), client);
            }
        },
        .frame => {
            const op = protocol.read(protocol.FrameOp, data[1..]) orelse return error.BadMessage;
            const f = validFrame(op.frame) orelse return error.BadMessage;
            if (!frameAllowed(room.frames.get(f.uid), f, client.id)) return error.BadMessage;
            const changed = if (op.on != 0) blk: {
                const gop = try room.frames.getOrPut(room.gpa, f.uid);
                if (!gop.found_existing and room.frames.count() > max_frames) {
                    _ = room.frames.swapRemove(f.uid);
                    return error.TooManyFrames;
                }
                const same = gop.found_existing and std.meta.eql(gop.value_ptr.*, f);
                gop.value_ptr.* = f;
                break :blk !same;
            } else room.frames.swapRemove(f.uid);
            if (changed) {
                room.dirty = true;
                var buf: [1 + @sizeOf(protocol.FrameOp)]u8 = undefined;
                const out: protocol.FrameOp = .{ .frame = f, .on = @intFromBool(op.on != 0) };
                room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.frame), out), client);
            }
        },
        .set_name => {
            // Exactly one well-formed name: only characters the font draws.
            if (data.len != 1 + @sizeOf(protocol.UserName)) return error.BadMessage;
            const name: protocol.UserName = data[1..][0..@sizeOf(protocol.UserName)].*;
            if (!protocol.validUserName(&name)) return error.BadMessage;
            if (std.mem.eql(u8, &name, &client.name)) return;
            client.name = name;
            room.broadcastUsersLocked();
        },
        _ => return error.BadMessage,
    }
}

/// A tile op with its node and tile normalized (padding zeroed, unused
/// fields cleared), or null if a client may not send it. `.none` (clear) is
/// valid here; stored tiles never have it.
pub fn validTileOp(op: protocol.TileOp) ?protocol.TileOp {
    const node: protocol.Node = .{ .cell = op.node.cell, .layer = op.node.layer };
    switch (node.layer) {
        .top => {},
        // Only wires can pass under another tile.
        .under => if (op.tile.kind != .wire and op.tile.kind != .none) return null,
        _ => return null,
    }
    const tile: protocol.Tile = switch (op.tile.kind) {
        .none => .{ .kind = .none },
        .wire => blk: {
            if (op.tile.color >= protocol.wire_color_count) return null;
            break :blk .{ .kind = .wire, .color = op.tile.color };
        },
        .toggle => .{ .kind = .toggle, .on = @intFromBool(op.tile.on != 0) },
        .nand => blk: {
            if (op.tile.part >= protocol.nand_size * protocol.nand_size) return null;
            if (op.tile.rot >= 4) return null;
            break :blk .{ .kind = .nand, .part = op.tile.part, .rot = op.tile.rot };
        },
        .input => blk: {
            if (op.tile.part >= protocol.max_challenge_inputs) return null;
            break :blk .{ .kind = .input, .on = @intFromBool(op.tile.on != 0), .part = op.tile.part, .color = op.tile.color };
        },
        .port => blk: {
            if (op.tile.part >= @max(protocol.max_challenge_inputs, protocol.max_challenge_outputs) or op.tile.rot > 1) return null;
            break :blk .{ .kind = .port, .color = op.tile.color, .part = op.tile.part, .rot = op.tile.rot };
        },
        .output => blk: {
            if (op.tile.part >= protocol.max_challenge_outputs) return null;
            break :blk .{ .kind = .output, .part = op.tile.part, .color = op.tile.color };
        },
        _ => return null,
    };
    return .{ .node = node, .tile = tile };
}

/// The link normalized, or null if malformed. Does not check its ends.
pub fn validLink(link: protocol.Link) ?protocol.Link {
    const l: protocol.Link = .{ .cell = link.cell, .dir = link.dir, .layers = link.layers & 0b11 };
    return switch (l.dir) {
        .east, .south => l,
        _ => null,
    };
}

/// The frame with padding zeroed, or null if malformed.
pub fn validFrame(frame: protocol.Frame) ?protocol.Frame {
    var f = frame;
    f._pad = .{ 0, 0 };
    f._pad2 = .{ 0, 0 };
    switch (f.kind) {
        .board, .module => {},
        _ => return null,
    }
    // Only custom components carry a name, and only characters the
    // client font can draw.
    if (!f.nameOk()) return null;
    if (f.size.x < 1 or f.size.y < 1 or f.size.x > protocol.max_frame_size or f.size.y > protocol.max_frame_size) return null;
    return f;
}

/// Whether user `user` owns the frame with this uid (`user_id << 16 | counter`).
pub fn ownsBoard(uid: u32, user: u32) bool {
    return uid >> 16 == user;
}

/// Whether `cell` lies on the border of `board`'s rectangle. Computed in i64
/// so an anchor near the i32 limit cannot overflow.
pub fn onBorder(board: protocol.Frame, cell: protocol.Cell) bool {
    const x0: i64 = board.anchor.x;
    const y0: i64 = board.anchor.y;
    const x1 = x0 + board.size.x - 1;
    const y1 = y0 + board.size.y - 1;
    const x: i64 = cell.x;
    const y: i64 = cell.y;
    if (x < x0 or x > x1 or y < y0 or y > y1) return false;
    return x == x0 or y == y0 or x == x1 or y == y1;
}

/// Whether a pin at `cell` may be placed by `user`: the cell must be on the
/// border of a board that `user` owns.
pub fn pinAllowed(boards: []const protocol.Frame, cell: protocol.Cell, user: u32) bool {
    for (boards) |b| {
        if (b.kind == .board and ownsBoard(b.uid, user) and onBorder(b, cell)) return true;
    }
    return false;
}

fn isPin(kind: protocol.TileKind) bool {
    return kind == .input or kind == .output;
}

/// The flip exception: an existing input pin changed only in `on`.
pub fn isFlip(old: protocol.Tile, new: protocol.Tile) bool {
    return old.kind == .input and new.kind == .input and old.part == new.part and old.color == new.color;
}

/// Whether `user` may change the node at `node` from `old` (null = empty)
/// to `new`. Pins need a board of the user's around them; wires and other
/// tiles are shared, except that they may not replace a pin.
pub fn tileAllowed(node: protocol.Node, old: ?protocol.Tile, new: protocol.Tile, frames: []const protocol.Frame, user: u32) bool {
    const old_pin = if (old) |t| isPin(t.kind) else false;
    if (!isPin(new.kind) and !old_pin) return true;
    if (old) |t| if (isFlip(t, new)) return true;
    return pinAllowed(frames, node.cell, user);
}

/// Whether `user` may apply a frame op. `stored` is the existing frame with
/// the same uid, if any. Boards are owned by their creator: creating,
/// changing or removing one needs `ownsBoard` on the stored uid, and an
/// existing frame may not change kind or owner. Modules are shared.
pub fn frameAllowed(stored: ?protocol.Frame, incoming: protocol.Frame, user: u32) bool {
    if (stored) |s| {
        if (s.kind != incoming.kind or s.uid >> 16 != incoming.uid >> 16) return false;
        return s.kind != .board or ownsBoard(s.uid, user);
    }
    return incoming.kind != .board or ownsBoard(incoming.uid, user);
}

/// A copy of the persistent state (tiles, links, frames), owned by the
/// caller. Clears `dirty`; on a failed save, call `markDirty`.
pub fn snapshot(room: *Room, gpa: std.mem.Allocator) !persist.Snapshot {
    try room.mutex.lock(room.io);
    defer room.mutex.unlock(room.io);

    const tiles = try gpa.alloc(protocol.TileOp, room.tiles.count());
    errdefer gpa.free(tiles);
    for (tiles, room.tiles.keys(), room.tiles.values()) |*op, node, tile| op.* = .{ .node = node, .tile = tile };
    const links = try gpa.dupe(protocol.Link, room.links.keys());
    errdefer gpa.free(links);
    const frames = try gpa.dupe(protocol.Frame, room.frames.values());
    room.dirty = false;
    return .{ .tiles = tiles, .links = links, .frames = frames };
}

pub fn markDirty(room: *Room) void {
    room.mutex.lockUncancelable(room.io);
    defer room.mutex.unlock(room.io);
    room.dirty = true;
}

pub fn isDirty(room: *Room) bool {
    room.mutex.lockUncancelable(room.io);
    defer room.mutex.unlock(room.io);
    return room.dirty;
}

pub const RestoreStats = struct {
    tiles: usize = 0,
    links: usize = 0,
    frames: usize = 0,
    dropped: usize = 0,
};

/// Load a snapshot into an empty room, before any client joins. Entries
/// `handle` would reject, duplicates, entries past the limits, and links
/// with a missing end are dropped.
pub fn restore(room: *Room, snap: persist.Snapshot) !RestoreStats {
    std.debug.assert(room.tiles.count() == 0 and room.links.count() == 0 and room.frames.count() == 0);
    var stats: RestoreStats = .{};
    for (snap.tiles) |op| {
        const v = validTileOp(op) orelse {
            stats.dropped += 1;
            continue;
        };
        if (v.tile.kind == .none or room.tiles.count() >= max_tiles) {
            stats.dropped += 1;
            continue;
        }
        const gop = try room.tiles.getOrPut(room.gpa, v.node);
        if (gop.found_existing) stats.dropped += 1;
        gop.value_ptr.* = v.tile;
    }
    for (snap.links) |link| {
        const l = validLink(link) orelse {
            stats.dropped += 1;
            continue;
        };
        const ends = l.ends();
        if (!room.tiles.contains(ends[0]) or !room.tiles.contains(ends[1])) {
            stats.dropped += 1;
            continue;
        }
        if ((try room.links.getOrPut(room.gpa, l)).found_existing) stats.dropped += 1;
    }
    var max_owner: u32 = 0;
    for (snap.frames) |frame| {
        const f = validFrame(frame) orelse {
            stats.dropped += 1;
            continue;
        };
        if (room.frames.count() >= max_frames) {
            stats.dropped += 1;
            continue;
        }
        const gop = try room.frames.getOrPut(room.gpa, f.uid);
        if (gop.found_existing) stats.dropped += 1;
        gop.value_ptr.* = f;
        max_owner = @max(max_owner, f.uid >> 16);
    }
    // Clients pick frame uids as `user_id << 16 | counter`. Start user ids
    // above every owner in the loaded frames, so new uids can't collide.
    room.next_user = @max(room.next_user, max_owner + 1);
    stats.tiles = room.tiles.count();
    stats.links = room.links.count();
    stats.frames = room.frames.count();
    return stats;
}

/// Startup only, before any client joins: drop every challenge board and
/// its pins. Modules stay. The room is marked dirty so the removal is saved.
pub fn dropAllBoards(room: *Room) void {
    room.mutex.lockUncancelable(room.io);
    defer room.mutex.unlock(room.io);
    removeBoardsLocked(room, null, false);
}

/// Remove every board created by `owner` (null = every board). Caller holds
/// `mutex`.
fn removeBoardsLocked(room: *Room, owner: ?u32, broadcast: bool) void {
    while (true) {
        var next: ?protocol.Frame = null;
        for (room.frames.values()) |f| {
            if (f.kind != .board) continue;
            if (owner) |id| if (f.uid >> 16 != id) continue;
            next = f;
            break;
        }
        removeBoardLocked(room, next orelse return, broadcast);
    }
}

/// Remove a board frame and its pins (input/output tiles on its border),
/// along with every link touching a pin. Wires and other frames stay. With
/// `broadcast`, every client gets each removal, as `handle` sends them.
/// Caller holds `mutex`.
fn removeBoardLocked(room: *Room, frame: protocol.Frame, broadcast: bool) void {
    std.debug.assert(frame.kind == .board);
    const x0 = frame.anchor.x;
    const y0 = frame.anchor.y;
    const x1 = x0 + frame.size.x - 1;
    const y1 = y0 + frame.size.y - 1;
    var y = y0;
    while (y <= y1) : (y += 1) {
        var x = x0;
        while (x <= x1) : (x += 1) {
            if (x != x0 and x != x1 and y != y0 and y != y1) continue;
            const node: protocol.Node = .top(.{ .x = x, .y = y });
            const tile = room.tiles.get(node) orelse continue;
            if (tile.kind != .input and tile.kind != .output) continue;
            _ = room.tiles.swapRemove(node);
            for (protocol.Link.aroundNode(node)) |l| _ = room.links.swapRemove(l);
            room.dirty = true;
            if (broadcast) {
                var buf: [1 + @sizeOf(protocol.TileOp)]u8 = undefined;
                const out: protocol.TileOp = .{ .node = node, .tile = .{ .kind = .none } };
                room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.tile), out), null);
            }
        }
    }
    _ = room.frames.swapRemove(frame.uid);
    room.dirty = true;
    if (broadcast) {
        var buf: [1 + @sizeOf(protocol.FrameOp)]u8 = undefined;
        const out: protocol.FrameOp = .{ .frame = frame, .on = 0 };
        room.broadcastLocked(protocol.encode(&buf, @backingInt(protocol.ServerTag.frame), out), null);
    }
}

test "removing a board drops its pins and their links, keeps wires and modules" {
    const gpa = std.testing.allocator;
    var room: Room = .{ .gpa = gpa, .io = std.testing.io };
    defer room.deinit();

    // Board of user 5: 4x3 at (0,0), input pin (0,1), output pin (3,1).
    const board: protocol.Frame = .{ .uid = (5 << 16) | 1, .kind = .board, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 4, .y = 3 } };
    // Board of user 7, no pins: must survive a removal for user 5.
    const other: protocol.Frame = .{ .uid = (7 << 16) | 1, .kind = .board, .challenge = 0, .anchor = .{ .x = 20, .y = 0 }, .size = .{ .x = 2, .y = 2 } };
    // Module of user 6 with an input-kind tile on its border: not a pin.
    const module: protocol.Frame = .{ .uid = (6 << 16) | 1, .kind = .module, .challenge = 2, .anchor = .{ .x = 10, .y = 10 }, .size = .{ .x = 2, .y = 2 } };
    try room.frames.put(gpa, board.uid, board);
    try room.frames.put(gpa, other.uid, other);
    try room.frames.put(gpa, module.uid, module);

    const wire: protocol.Tile = .{ .kind = .wire };
    const input: protocol.Tile = .{ .kind = .input };
    const output: protocol.Tile = .{ .kind = .output };
    try room.tiles.put(gpa, .top(.{ .x = 0, .y = 1 }), input);
    try room.tiles.put(gpa, .top(.{ .x = 3, .y = 1 }), output);
    try room.tiles.put(gpa, .top(.{ .x = -1, .y = 1 }), wire);
    try room.tiles.put(gpa, .top(.{ .x = 4, .y = 1 }), wire);
    try room.tiles.put(gpa, .top(.{ .x = 5, .y = 1 }), wire);
    try room.tiles.put(gpa, .top(.{ .x = 10, .y = 10 }), input);
    try room.links.put(gpa, protocol.Link.between(.top(.{ .x = -1, .y = 1 }), .top(.{ .x = 0, .y = 1 })).?, {});
    try room.links.put(gpa, protocol.Link.between(.top(.{ .x = 3, .y = 1 }), .top(.{ .x = 4, .y = 1 })).?, {});
    try room.links.put(gpa, protocol.Link.between(.top(.{ .x = 4, .y = 1 }), .top(.{ .x = 5, .y = 1 })).?, {});

    room.dirty = false;
    removeBoardsLocked(&room, 5, false);
    try std.testing.expect(room.dirty);
    try std.testing.expect(!room.frames.contains(board.uid));
    try std.testing.expect(room.frames.contains(other.uid));
    try std.testing.expect(room.frames.contains(module.uid));
    try std.testing.expect(!room.tiles.contains(.top(.{ .x = 0, .y = 1 })));
    try std.testing.expect(!room.tiles.contains(.top(.{ .x = 3, .y = 1 })));
    try std.testing.expect(room.tiles.contains(.top(.{ .x = -1, .y = 1 })));
    try std.testing.expect(room.tiles.contains(.top(.{ .x = 4, .y = 1 })));
    try std.testing.expect(room.tiles.contains(.top(.{ .x = 10, .y = 10 })));
    try std.testing.expectEqual(@as(usize, 1), room.links.count());
    try std.testing.expect(room.links.contains(protocol.Link.between(.top(.{ .x = 4, .y = 1 }), .top(.{ .x = 5, .y = 1 })).?));

    // Startup drops every remaining board; the module stays.
    removeBoardsLocked(&room, null, false);
    try std.testing.expect(!room.frames.contains(other.uid));
    try std.testing.expect(room.frames.contains(module.uid));
    try std.testing.expectEqual(@as(usize, 1), room.frames.count());
}

/// Tell everyone who is connected (ids and names). Caller holds `mutex`.
fn broadcastUsersLocked(room: *Room) void {
    const n = room.clients.items.len;
    if (n == 0) return;
    const buf = room.gpa.alloc(u8, 1 + n * @sizeOf(protocol.UserEntry)) catch {
        log.err("out of memory broadcasting users", .{});
        return;
    };
    defer room.gpa.free(buf);
    const entries = room.gpa.alloc(protocol.UserEntry, n) catch {
        log.err("out of memory broadcasting users", .{});
        return;
    };
    defer room.gpa.free(entries);
    for (room.clients.items, entries) |c, *e| e.* = .{ .user = c.id, .name = c.name };
    room.broadcastLocked(protocol.encodeUsers(buf, entries), null);
}

/// Send `bytes` to every client except `except`. Caller holds `mutex`.
fn broadcastLocked(room: *Room, bytes: []const u8, except: ?*Client) void {
    if (room.clients.items.len == 0) return;
    const msg = Message.create(room.gpa, bytes) catch {
        log.err("out of memory broadcasting message", .{});
        return;
    };
    defer msg.release(room.gpa);

    for (room.clients.items) |c| {
        if (c == except) continue;
        msg.retain();
        // min = 0: never block the room on a slow client.
        const n = c.outbox.put(room.io, &.{msg}, 0) catch 0;
        if (n == 0) {
            msg.release(room.gpa);
            log.warn("user {d} is too slow; dropping", .{c.id});
            c.outbox.close(room.io);
        }
    }
}

/// Presence ticker: periodically broadcasts every visible cursor in one frame.
pub fn tick(room: *Room) Io.Cancelable!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(room.gpa);
    while (true) {
        try room.io.sleep(tick_interval, .awake);

        try room.mutex.lock(room.io);
        defer room.mutex.unlock(room.io);
        if (!room.cursors_dirty) continue;
        room.cursors_dirty = false;

        buf.clearRetainingCapacity();
        buf.append(room.gpa, @backingInt(protocol.ServerTag.cursors)) catch continue;
        buf.appendSlice(room.gpa, std.mem.sliceAsBytes(room.cursors.values())) catch continue;
        room.broadcastLocked(buf.items, null);
    }
}

const testing = std.testing;

fn testBoard(owner: u32, n: u32, anchor: protocol.Cell, size: protocol.Cell) protocol.Frame {
    return .{ .uid = owner << 16 | n, .kind = .board, .challenge = 0, .anchor = anchor, .size = size };
}

test "ownsBoard compares the uid's owner" {
    try testing.expect(ownsBoard(3 << 16 | 7, 3));
    try testing.expect(!ownsBoard(3 << 16 | 7, 4));
    try testing.expect(!ownsBoard(7, 3));
}

test "pinAllowed: own board border, interior, foreign and no board" {
    const own = [_]protocol.Frame{testBoard(1, 1, .{ .x = 0, .y = 0 }, .{ .x = 5, .y = 4 })};
    const at = struct {
        fn c(x: i32, y: i32) protocol.Cell {
            return .{ .x = x, .y = y };
        }
    }.c;
    try testing.expect(pinAllowed(&own, at(0, 2), 1)); // left edge
    try testing.expect(pinAllowed(&own, at(4, 3), 1)); // bottom-right corner
    try testing.expect(!pinAllowed(&own, at(2, 2), 1)); // interior
    try testing.expect(!pinAllowed(&own, at(5, 2), 1)); // just outside
    try testing.expect(!pinAllowed(&own, at(0, 2), 2)); // not the owner
    try testing.expect(!pinAllowed(&.{}, at(0, 0), 1)); // no board
    // A module frame's border is not a board border.
    var module = own[0];
    module.uid = 1 << 16 | 2;
    module.kind = .module;
    try testing.expect(!pinAllowed(&.{module}, at(0, 2), 1));
}

test "onBorder does not overflow near the i32 limit" {
    const b = testBoard(1, 1, .{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32) }, .{ .x = 64, .y = 64 });
    try testing.expect(onBorder(b, .{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32) }));
    try testing.expect(!onBorder(b, .{ .x = std.math.minInt(i32), .y = 0 }));
}

test "tileAllowed: pins need a border of your own board; flip is open" {
    const frames = [_]protocol.Frame{testBoard(1, 1, .{ .x = 0, .y = 0 }, .{ .x = 5, .y = 5 })};
    const edge: protocol.Node = .top(.{ .x = 0, .y = 2 });
    const inner: protocol.Node = .top(.{ .x = 2, .y = 2 });
    const pin: protocol.Tile = .{ .kind = .input, .on = 0, .part = 1, .color = 3 };
    const none: protocol.Tile = .{ .kind = .none };
    const wire: protocol.Tile = .{ .kind = .wire, .color = 2 };

    // Own board: place, delete, replace.
    try testing.expect(tileAllowed(edge, null, pin, &frames, 1));
    try testing.expect(tileAllowed(edge, pin, none, &frames, 1));
    // Foreign user: no create, delete or replacement on the border.
    try testing.expect(!tileAllowed(edge, null, pin, &frames, 2));
    try testing.expect(!tileAllowed(edge, pin, none, &frames, 2));
    try testing.expect(!tileAllowed(edge, pin, wire, &frames, 2));
    // No board at all, and interior cells of one's own board.
    try testing.expect(!tileAllowed(edge, null, pin, &.{}, 1));
    try testing.expect(!tileAllowed(inner, null, pin, &frames, 1));
    // Ordinary tiles are shared, even on a border.
    try testing.expect(tileAllowed(edge, null, wire, &frames, 2));
    try testing.expect(tileAllowed(edge, wire, none, &frames, 2));
    // Clearing an empty cell is a no-op.
    try testing.expect(tileAllowed(inner, null, none, &frames, 2));

    // Flip: anyone may toggle an existing input pin's `on`.
    const flipped: protocol.Tile = .{ .kind = .input, .on = 1, .part = 1, .color = 3 };
    try testing.expect(tileAllowed(edge, pin, flipped, &frames, 2));
    // Changing part or color is not a flip.
    try testing.expect(!tileAllowed(edge, pin, .{ .kind = .input, .on = 1, .part = 2, .color = 3 }, &frames, 2));
    try testing.expect(!tileAllowed(edge, pin, .{ .kind = .input, .on = 1, .part = 1, .color = 4 }, &frames, 2));
    // Output pins cannot be flipped.
    const out: protocol.Tile = .{ .kind = .output, .part = 1, .color = 3 };
    try testing.expect(!tileAllowed(edge, out, .{ .kind = .output, .part = 1, .color = 3 }, &frames, 2));
}

test "frameAllowed: boards are owned, kinds and owners are fixed, modules are shared" {
    const board = testBoard(1, 1, .{ .x = 0, .y = 0 }, .{ .x = 3, .y = 3 });
    var module = board;
    module.kind = .module;

    // Creating, moving and removing your own board.
    try testing.expect(frameAllowed(null, board, 1));
    try testing.expect(frameAllowed(board, board, 1));
    // Someone else's board: create, move or remove are all refused.
    try testing.expect(!frameAllowed(null, testBoard(1, 1, .{ .x = 9, .y = 9 }, .{ .x = 3, .y = 3 }), 2));
    try testing.expect(!frameAllowed(board, board, 2));
    var removed = board;
    removed.size = .{ .x = 3, .y = 3 };
    try testing.expect(!frameAllowed(board, removed, 2));
    // Changing kind: board -> module and module -> board are refused.
    try testing.expect(!frameAllowed(board, module, 1));
    try testing.expect(!frameAllowed(module, board, 1));
    // Changing the owner bits of an existing frame is refused.
    try testing.expect(!frameAllowed(board, testBoard(2, 1, .{ .x = 0, .y = 0 }, .{ .x = 3, .y = 3 }), 1));
    // Modules: anyone may create, move or delete.
    try testing.expect(frameAllowed(null, module, 2));
    try testing.expect(frameAllowed(module, module, 2));
}
