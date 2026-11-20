//! Frames: rectangles of cells around a challenge board or a pasted
//! component (see `protocol.Frame`). Frames are synced separately from
//! tiles; the tiles inside them are ordinary tiles.
const std = @import("std");
const protocol = @import("shared").protocol;

const Cell = protocol.Cell;
pub const Frame = protocol.Frame;
pub const Frames = std.AutoArrayHashMapUnmanaged(u32, Frame);

pub fn contains(f: Frame, c: Cell) bool {
    return c.x >= f.anchor.x and c.x < f.anchor.x + f.size.x and c.y >= f.anchor.y and c.y < f.anchor.y + f.size.y;
}

/// Whether `c` is one of the cells along the frame's border.
pub fn onBorder(f: Frame, c: Cell) bool {
    if (!contains(f, c)) return false;
    return c.x == f.anchor.x or c.y == f.anchor.y or c.x == f.anchor.x + f.size.x - 1 or c.y == f.anchor.y + f.size.y - 1;
}

/// Whether `inner` lies entirely within `outer`.
pub fn within(inner: Frame, outer: Frame) bool {
    return inner.anchor.x >= outer.anchor.x and inner.anchor.y >= outer.anchor.y and
        inner.anchor.x + inner.size.x <= outer.anchor.x + outer.size.x and
        inner.anchor.y + inner.size.y <= outer.anchor.y + outer.size.y;
}

/// The outermost module frame containing `c`.
pub fn moduleAt(frames: *const Frames, c: Cell) ?Frame {
    var best: ?Frame = null;
    for (frames.values()) |f| {
        if (f.kind != .module or !contains(f, c)) continue;
        if (best == null or within(best.?, f)) best = f;
    }
    return best;
}

/// The user who created a frame: uids are `user_id << 16 | counter` (see
/// `protocol.Frame.uid`), so the high bits name the creator.
pub fn owner(uid: u32) u32 {
    return uid >> 16;
}

/// Whether user `me` created the frame with this uid (never for user 0,
/// i.e. not connected yet).
pub fn ownedBy(uid: u32, me: u32) bool {
    return me != 0 and owner(uid) == (me & 0xffff);
}

/// The board frame a pin at `c` (of challenge `id`) belongs to: the board
/// of that challenge whose border it's on. Pins carry no owner of their
/// own; this is how their owner is found.
pub fn pinBoard(frames: *const Frames, c: Cell, id: u8) ?Frame {
    for (frames.values()) |f| if (f.kind == .board and f.challenge == id and onBorder(f, c)) return f;
    return null;
}

/// Whether user `me` may put a board over the rectangle at `anchor`/`size`.
/// Tiles have no owner, so this goes by frames: no cell may lie in someone
/// else's frame (board or module), and a cell holding a tile (either
/// layer) must lie in one of `me`'s own frames (the board being replaced,
/// or a module `me` pasted). Loose tiles outside any frame count as
/// someone else's: a board can't be dropped onto them.
pub fn boardAreaClear(tiles: *const std.AutoArrayHashMapUnmanaged(protocol.Node, protocol.Tile), frames: *const Frames, me: u32, anchor: Cell, size: Cell) bool {
    const area: Frame = .{ .uid = 0, .kind = .board, .challenge = 0, .anchor = anchor, .size = size };
    for (frames.values()) |f| {
        if (!ownedBy(f.uid, me) and overlaps(f, area)) return false;
    }
    for (tiles.keys()) |n| {
        if (!contains(area, n.cell)) continue;
        const mine = for (frames.values()) |f| {
            if (ownedBy(f.uid, me) and contains(f, n.cell)) break true;
        } else false;
        if (!mine) return false;
    }
    return true;
}

/// Whether two frames share a cell.
pub fn overlaps(a: Frame, b: Frame) bool {
    return a.anchor.x < b.anchor.x + b.size.x and b.anchor.x < a.anchor.x + a.size.x and
        a.anchor.y < b.anchor.y + b.size.y and b.anchor.y < a.anchor.y + a.size.y;
}

/// The board frame containing `c`.
pub fn boardAt(frames: *const Frames, c: Cell) ?Frame {
    for (frames.values()) |f| if (f.kind == .board and contains(f, c)) return f;
    return null;
}

test "border and nesting" {
    const f: Frame = .{ .uid = 1, .kind = .module, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 4, .y = 3 } };
    try std.testing.expect(onBorder(f, .{ .x = 3, .y = 1 }));
    try std.testing.expect(!onBorder(f, .{ .x = 1, .y = 1 }));
    try std.testing.expect(!onBorder(f, .{ .x = 4, .y = 1 }));
    var inner = f;
    inner.anchor = .{ .x = 1, .y = 1 };
    inner.size = .{ .x = 2, .y = 2 };
    try std.testing.expect(within(inner, f) and !within(f, inner));
    var frames: Frames = .empty;
    defer frames.deinit(std.testing.allocator);
    try frames.put(std.testing.allocator, 1, f);
    inner.uid = 2;
    try frames.put(std.testing.allocator, 2, inner);
    try std.testing.expectEqual(@as(u32, 1), moduleAt(&frames, .{ .x = 1, .y = 1 }).?.uid);
}

test "owner from uid" {
    try std.testing.expectEqual(@as(u32, 3), owner(3 << 16 | 7));
    try std.testing.expect(ownedBy(3 << 16 | 7, 3));
    try std.testing.expect(!ownedBy(3 << 16 | 7, 4));
    try std.testing.expect(!ownedBy(7, 0)); // not connected: owns nothing
    var frames: Frames = .empty;
    defer frames.deinit(std.testing.allocator);
    const a: Frame = .{ .uid = 1 << 16 | 1, .kind = .board, .challenge = 2, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 5, .y = 5 } };
    const b: Frame = .{ .uid = 2 << 16 | 1, .kind = .board, .challenge = 3, .anchor = .{ .x = 20, .y = 0 }, .size = .{ .x = 5, .y = 5 } };
    try frames.put(std.testing.allocator, a.uid, a);
    try frames.put(std.testing.allocator, b.uid, b);
    try std.testing.expectEqual(a.uid, pinBoard(&frames, .{ .x = 0, .y = 2 }, 2).?.uid);
    try std.testing.expectEqual(b.uid, pinBoard(&frames, .{ .x = 24, .y = 2 }, 3).?.uid);
    try std.testing.expect(pinBoard(&frames, .{ .x = 0, .y = 2 }, 3) == null); // wrong challenge
    try std.testing.expect(pinBoard(&frames, .{ .x = 2, .y = 2 }, 2) == null); // not on the border
}

test "board area: no foreign frames, tiles only inside your own frames" {
    const gpa = std.testing.allocator;
    var frames: Frames = .empty;
    defer frames.deinit(gpa);
    var tiles: std.AutoArrayHashMapUnmanaged(protocol.Node, protocol.Tile) = .empty;
    defer tiles.deinit(gpa);
    const mine: Frame = .{ .uid = 1 << 16 | 1, .kind = .board, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 6, .y = 6 } };
    const theirs: Frame = .{ .uid = 2 << 16 | 1, .kind = .board, .challenge = 0, .anchor = .{ .x = 20, .y = 0 }, .size = .{ .x = 6, .y = 6 } };
    const their_mod: Frame = .{ .uid = 2 << 16 | 2, .kind = .module, .challenge = 0, .anchor = .{ .x = 0, .y = 20 }, .size = .{ .x = 3, .y = 3 } };
    try frames.put(gpa, mine.uid, mine);
    try frames.put(gpa, theirs.uid, theirs);
    try frames.put(gpa, their_mod.uid, their_mod);
    const sz: Cell = .{ .x = 5, .y = 5 };
    // Empty space is fine; so is covering your own board's circuit.
    try std.testing.expect(boardAreaClear(&tiles, &frames, 1, .{ .x = 40, .y = 0 }, sz));
    try tiles.put(gpa, .top(.{ .x = 2, .y = 2 }), .{ .kind = .wire });
    try std.testing.expect(boardAreaClear(&tiles, &frames, 1, .{ .x = 1, .y = 1 }, sz));
    // ...but not for user 2: it's inside user 1's board.
    try std.testing.expect(!boardAreaClear(&tiles, &frames, 2, .{ .x = 1, .y = 1 }, sz));
    // Someone else's board or module, even with nothing on it.
    try std.testing.expect(!boardAreaClear(&tiles, &frames, 1, .{ .x = 16, .y = 0 }, sz));
    try std.testing.expect(!boardAreaClear(&tiles, &frames, 1, .{ .x = 2, .y = 22 }, sz));
    try std.testing.expect(boardAreaClear(&tiles, &frames, 1, .{ .x = 3, .y = 23 }, sz)); // just clear of it
    // A loose tile (no frame) belongs to nobody we know: refused.
    try tiles.put(gpa, .under(.{ .x = 42, .y = 2 }), .{ .kind = .wire });
    try std.testing.expect(!boardAreaClear(&tiles, &frames, 1, .{ .x = 40, .y = 0 }, sz));
}
