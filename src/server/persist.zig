//! Room persistence: a versioned binary snapshot of tiles, links and frames.
//!
//! File layout (little-endian, like the wire protocol):
//!
//!     magic        [4]u8  "CNVS"
//!     version      u32    `version`
//!     crc32        u32    CRC-32 of every byte after the header
//!     tile_count   u32
//!     link_count   u32
//!     frame_count  u32
//!     tile_count  * protocol.TileOp
//!     link_count  * protocol.Link
//!     frame_count * protocol.Frame
//!
//! The file length must match the counts exactly. Saves write `<path>.tmp`,
//! fsync it and rename it over `<path>`, so a crash never leaves a torn file.
const std = @import("std");
const Io = std.Io;
const protocol = @import("shared").protocol;
const Room = @import("Room.zig");

const log = std.log.scoped(.persist);

pub const magic = "CNVS";
pub const version: u32 = 1;

const Header = extern struct {
    magic: [4]u8,
    version: u32,
    crc: u32,
    tile_count: u32,
    link_count: u32,
    frame_count: u32,
};

/// Each link joins two occupied nodes and a node has 8 possible links, so
/// there are at most 4 links per tile.
const max_links = 4 * Room.max_tiles;
const max_file_size = @sizeOf(Header) + Room.max_tiles * @sizeOf(protocol.TileOp) +
    max_links * @sizeOf(protocol.Link) + Room.max_frames * @sizeOf(protocol.Frame);

/// How long after a change the state is written out.
pub const save_interval: Io.Duration = .fromSeconds(2);
/// fsync is slower than the rename. A crash can drop writes since the last
/// sync; the rename still never leaves a torn file.
pub const sync_interval: Io.Duration = .fromSeconds(30);
const poll_interval: Io.Duration = .fromMilliseconds(100);

pub const Snapshot = struct {
    tiles: []protocol.TileOp,
    links: []protocol.Link,
    frames: []protocol.Frame,

    pub fn deinit(s: Snapshot, gpa: std.mem.Allocator) void {
        gpa.free(s.tiles);
        gpa.free(s.links);
        gpa.free(s.frames);
    }
};

pub fn encode(gpa: std.mem.Allocator, snap: Snapshot) ![]u8 {
    const tile_bytes = std.mem.sliceAsBytes(snap.tiles);
    const link_bytes = std.mem.sliceAsBytes(snap.links);
    const frame_bytes = std.mem.sliceAsBytes(snap.frames);
    const out = try gpa.alloc(u8, @sizeOf(Header) + tile_bytes.len + link_bytes.len + frame_bytes.len);
    var body = out[@sizeOf(Header)..];
    @memcpy(body[0..tile_bytes.len], tile_bytes);
    @memcpy(body[tile_bytes.len..][0..link_bytes.len], link_bytes);
    @memcpy(body[tile_bytes.len + link_bytes.len ..], frame_bytes);
    const header: Header = .{
        .magic = magic.*,
        .version = version,
        .crc = std.hash.Crc32.hash(body),
        .tile_count = @intCast(snap.tiles.len),
        .link_count = @intCast(snap.links.len),
        .frame_count = @intCast(snap.frames.len),
    };
    @memcpy(out[0..@sizeOf(Header)], std.mem.asBytes(&header));
    return out;
}

pub const DecodeError = error{ BadMagic, UnsupportedVersion, BadLength, BadChecksum, TooLarge } || std.mem.Allocator.Error;

/// Parse the file structure. Entries are not validated; `Room.restore` does
/// that with the same rules as live ops.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) DecodeError!Snapshot {
    const header = protocol.read(Header, bytes) orelse return error.BadLength;
    if (!std.mem.eql(u8, &header.magic, magic)) return error.BadMagic;
    if (header.version != version) return error.UnsupportedVersion;
    if (header.tile_count > Room.max_tiles or header.link_count > max_links or header.frame_count > Room.max_frames)
        return error.TooLarge;
    const tile_len = @as(usize, header.tile_count) * @sizeOf(protocol.TileOp);
    const link_len = @as(usize, header.link_count) * @sizeOf(protocol.Link);
    const frame_len = @as(usize, header.frame_count) * @sizeOf(protocol.Frame);
    const body = bytes[@sizeOf(Header)..];
    if (body.len != tile_len + link_len + frame_len) return error.BadLength;
    if (std.hash.Crc32.hash(body) != header.crc) return error.BadChecksum;

    const tiles = try gpa.alloc(protocol.TileOp, header.tile_count);
    errdefer gpa.free(tiles);
    const links = try gpa.alloc(protocol.Link, header.link_count);
    errdefer gpa.free(links);
    const frames = try gpa.alloc(protocol.Frame, header.frame_count);
    @memcpy(std.mem.sliceAsBytes(tiles), body[0..tile_len]);
    @memcpy(std.mem.sliceAsBytes(links), body[tile_len..][0..link_len]);
    @memcpy(std.mem.sliceAsBytes(frames), body[tile_len + link_len ..]);
    return .{ .tiles = tiles, .links = links, .frames = frames };
}

/// Write `snap` to `path` atomically (temp file, optional fsync, rename).
pub fn save(io: Io, gpa: std.mem.Allocator, path: []const u8, snap: Snapshot) !void {
    const bytes = try encode(gpa, snap);
    defer gpa.free(bytes);
    try saveBytes(io, gpa, path, bytes, true);
}

pub fn saveBytes(io: Io, gpa: std.mem.Allocator, path: []const u8, bytes: []const u8, sync_file: bool) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    const cwd = Io.Dir.cwd();
    {
        const file = try cwd.createFile(io, tmp, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        if (sync_file) try file.sync(io);
    }
    try cwd.rename(tmp, cwd, path, io);
}

/// fsync an already-renamed snapshot. Missing files are ignored.
pub fn syncFile(io: Io, path: []const u8) void {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    file.sync(io) catch {};
}

/// Encode the room straight into `buf` (one buffer, no second copy of the
/// maps). Clears `dirty`. Caller does not hold `mutex`.
pub fn encodeRoom(room: *Room, buf: *std.ArrayList(u8)) !void {
    try room.mutex.lock(room.io);
    defer room.mutex.unlock(room.io);

    const tile_n = room.tiles.count();
    const link_n = room.links.count();
    const frame_n = room.frames.count();
    const total = @sizeOf(Header) + tile_n * @sizeOf(protocol.TileOp) + link_n * @sizeOf(protocol.Link) + frame_n * @sizeOf(protocol.Frame);
    try buf.resize(room.gpa, total);
    var i: usize = @sizeOf(Header);
    for (room.tiles.keys(), room.tiles.values()) |node, tile| {
        const op: protocol.TileOp = .{ .node = node, .tile = tile };
        @memcpy(buf.items[i..][0..@sizeOf(protocol.TileOp)], std.mem.asBytes(&op));
        i += @sizeOf(protocol.TileOp);
    }
    const link_bytes = std.mem.sliceAsBytes(room.links.keys());
    @memcpy(buf.items[i..][0..link_bytes.len], link_bytes);
    i += link_bytes.len;
    const frame_bytes = std.mem.sliceAsBytes(room.frames.values());
    @memcpy(buf.items[i..][0..frame_bytes.len], frame_bytes);

    const body = buf.items[@sizeOf(Header)..];
    const header: Header = .{
        .magic = magic.*,
        .version = version,
        .crc = std.hash.Crc32.hash(body),
        .tile_count = @intCast(tile_n),
        .link_count = @intCast(link_n),
        .frame_count = @intCast(frame_n),
    };
    @memcpy(buf.items[0..@sizeOf(Header)], std.mem.asBytes(&header));
    room.dirty = false;
}

/// Load `path` into the (empty) room. A missing file starts empty; an
/// unreadable or corrupt one is logged, renamed to `<path>.bad`, and the room
/// starts empty.
pub fn load(room: *Room, path: []const u8) !void {
    const io = room.io;
    const gpa = room.gpa;
    const cwd = Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(io, path, gpa, .limited(max_file_size + 1)) catch |err| switch (err) {
        error.FileNotFound => return log.info("no snapshot at {s}; starting empty", .{path}),
        error.StreamTooLong => return quarantine(io, gpa, path, error.TooLarge),
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return log.err("cannot read {s}: {t}; starting empty", .{ path, err }),
    };
    defer gpa.free(bytes);
    const snap = decode(gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return quarantine(io, gpa, path, err),
    };
    defer snap.deinit(gpa);
    const stats = try room.restore(snap);
    log.info("loaded {s}: {d} tiles, {d} links, {d} frames ({d} invalid entries dropped); next user id {d}", .{
        path, stats.tiles, stats.links, stats.frames, stats.dropped, room.next_user,
    });
}

fn quarantine(io: Io, gpa: std.mem.Allocator, path: []const u8, reason: anyerror) !void {
    const bad = try std.fmt.allocPrint(gpa, "{s}.bad", .{path});
    defer gpa.free(bad);
    const cwd = Io.Dir.cwd();
    cwd.rename(path, cwd, bad, io) catch |err| {
        return log.warn("corrupt snapshot {s} ({t}); cannot rename to {s}: {t}; starting empty", .{ path, reason, bad, err });
    };
    log.warn("corrupt snapshot {s} ({t}); moved to {s}; starting empty", .{ path, reason, bad });
}

var shutdown_requested: std.atomic.Value(bool) = .init(false);

fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
}

/// Route SIGINT and SIGTERM to `run`, which saves and exits.
pub fn installSignalHandlers() void {
    if (std.posix.Sigaction == void) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

/// Saver task: writes the room `save_interval` after it becomes dirty, and
/// once more on SIGINT/SIGTERM before exiting the process. The file is
/// renamed on every save; it is fsynced on shutdown and on `sync_interval`.
pub fn run(room: *Room, path: []const u8) Io.Cancelable!void {
    const io = room.io;
    const polls_per_save = @divTrunc(save_interval.toNanoseconds(), poll_interval.toNanoseconds());
    const polls_per_sync = @divTrunc(sync_interval.toNanoseconds(), poll_interval.toNanoseconds());
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(room.gpa);
    var dirty_polls: i96 = 0;
    var polls_since_sync: i96 = polls_per_sync;
    var pending_sync = false;
    while (true) {
        try io.sleep(poll_interval, .awake);
        polls_since_sync += 1;
        if (shutdown_requested.load(.acquire)) {
            if (room.isDirty()) saveRoom(room, path, &buf, true) else if (pending_sync) syncFile(io, path);
            log.info("shutting down", .{});
            std.process.exit(0);
        }
        if (!room.isDirty()) {
            dirty_polls = 0;
            if (pending_sync and polls_since_sync >= polls_per_sync) {
                syncFile(io, path);
                pending_sync = false;
                polls_since_sync = 0;
            }
            continue;
        }
        dirty_polls += 1;
        if (dirty_polls < polls_per_save) continue;
        dirty_polls = 0;
        const do_sync = polls_since_sync >= polls_per_sync;
        saveRoom(room, path, &buf, do_sync);
        if (do_sync) {
            pending_sync = false;
            polls_since_sync = 0;
        } else pending_sync = true;
    }
}

fn saveRoom(room: *Room, path: []const u8, buf: *std.ArrayList(u8), sync_file: bool) void {
    encodeRoom(room, buf) catch |err| return log.err("cannot snapshot room: {t}", .{err});
    saveBytes(room.io, room.gpa, path, buf.items, sync_file) catch |err| {
        room.markDirty(); // retry on the next interval
        return log.err("cannot save {s}: {t}", .{ path, err });
    };
    log.debug("saved {s}", .{path});
}

// ---- tests ----

const testing = std.testing;

fn sampleSnapshot() Snapshot {
    const S = struct {
        var tiles = [_]protocol.TileOp{
            .{ .node = .top(.{ .x = 0, .y = 0 }), .tile = .{ .kind = .toggle, .on = 1 } },
            .{ .node = .top(.{ .x = 1, .y = 0 }), .tile = .{ .kind = .wire, .color = 3 } },
            .{ .node = .under(.{ .x = 1, .y = 1 }), .tile = .{ .kind = .wire } },
        };
        var links = [_]protocol.Link{
            protocol.Link.between(.top(.{ .x = 0, .y = 0 }), .top(.{ .x = 1, .y = 0 })).?,
            protocol.Link.between(.top(.{ .x = 1, .y = 0 }), .under(.{ .x = 1, .y = 1 })).?,
        };
        var frames = [_]protocol.Frame{
            .{ .uid = (7 << 16) | 2, .kind = .module, .challenge = protocol.custom_challenge, .anchor = .{ .x = -4, .y = 5 }, .size = .{ .x = 3, .y = 3 }, .name = protocol.makeName("ADD").? },
        };
    };
    return .{ .tiles = &S.tiles, .links = &S.links, .frames = &S.frames };
}

test "snapshot round trip" {
    const snap = sampleSnapshot();
    const bytes = try encode(testing.allocator, snap);
    defer testing.allocator.free(bytes);
    const back = try decode(testing.allocator, bytes);
    defer back.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(snap.tiles), std.mem.sliceAsBytes(back.tiles));
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(snap.links), std.mem.sliceAsBytes(back.links));
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(snap.frames), std.mem.sliceAsBytes(back.frames));

    const empty = try encode(testing.allocator, .{ .tiles = &.{}, .links = &.{}, .frames = &.{} });
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, @sizeOf(Header)), empty.len);
    (try decode(testing.allocator, empty)).deinit(testing.allocator);
}

test "corrupt and truncated input is rejected" {
    const gpa = testing.allocator;
    const bytes = try encode(gpa, sampleSnapshot());
    defer gpa.free(bytes);

    // Every truncation, including inside the header.
    for (0..bytes.len) |n| try testing.expect(std.meta.isError(decode(gpa, bytes[0..n])));
    // Trailing garbage.
    const longer = try std.mem.concat(gpa, u8, &.{ bytes, "x" });
    defer gpa.free(longer);
    try testing.expectError(error.BadLength, decode(gpa, longer));

    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    copy[0] = 'X';
    try testing.expectError(error.BadMagic, decode(gpa, copy));
    @memcpy(copy, bytes);
    copy[4] = 99;
    try testing.expectError(error.UnsupportedVersion, decode(gpa, copy));
    @memcpy(copy, bytes);
    copy[copy.len - 3] ^= 0x40; // a flipped bit in a frame
    try testing.expectError(error.BadChecksum, decode(gpa, copy));
    @memcpy(copy, bytes);
    std.mem.writeInt(u32, copy[12..16], 0xffff_ffff, .little); // huge tile count
    try testing.expectError(error.TooLarge, decode(gpa, copy));
    try testing.expectError(error.BadLength, decode(gpa, ""));
}

test "restore drops invalid entries and dangling links, seeds user ids" {
    const gpa = testing.allocator;
    var room: Room = .{ .gpa = gpa, .io = testing.io };
    defer room.deinit();

    const good = sampleSnapshot();
    var bad_tile_kind = good.tiles[0];
    bad_tile_kind.tile.kind = @fromBackingInt(@intCast(42));
    var under_toggle = good.tiles[0];
    under_toggle.node = .under(.{ .x = 9, .y = 9 });
    var bad_color = good.tiles[1];
    bad_color.node = .top(.{ .x = 5, .y = 5 });
    bad_color.tile.color = protocol.wire_color_count;
    var cleared = good.tiles[1];
    cleared.node = .top(.{ .x = 6, .y = 6 });
    cleared.tile = .{ .kind = .none };
    var padded = good.tiles[1]; // garbage padding is normalized, not rejected
    padded.node = .top(.{ .x = 2, .y = 0 });
    padded.tile._pad = .{ 1, 2, 3 };
    var tiles = [_]protocol.TileOp{ good.tiles[0], good.tiles[1], good.tiles[2], bad_tile_kind, under_toggle, bad_color, cleared, padded };

    const dangling = protocol.Link.between(.top(.{ .x = 1, .y = 0 }), .top(.{ .x = 1, .y = 1 })).?; // (1,1) top is empty
    var bad_dir = good.links[0];
    bad_dir.dir = @fromBackingInt(@intCast(7));
    var links = [_]protocol.Link{ good.links[0], good.links[1], dangling, bad_dir, good.links[0] };

    var too_big = good.frames[0];
    too_big.uid = 1;
    too_big.size.x = protocol.max_frame_size + 1;
    var bad_name = good.frames[0];
    bad_name.uid = (900 << 16) | 1; // dropped, so it must not seed user ids
    bad_name.name[0] = 'a';
    var board = good.frames[0];
    board.uid = (3 << 16) | 1;
    board.kind = .board;
    board.challenge = 0;
    board.name = @splat(0);
    var frames = [_]protocol.Frame{ good.frames[0], too_big, bad_name, board };

    const stats = try room.restore(.{ .tiles = &tiles, .links = &links, .frames = &frames });
    try testing.expectEqual(@as(usize, 4), stats.tiles);
    try testing.expectEqual(@as(usize, 2), stats.links);
    try testing.expectEqual(@as(usize, 2), stats.frames);
    try testing.expectEqual(@as(usize, 4 + 3 + 2), stats.dropped);
    try testing.expect(room.links.contains(good.links[1]));
    try testing.expect(!room.links.contains(dangling));
    try testing.expectEqual([3]u8{ 0, 0, 0 }, room.tiles.get(padded.node).?._pad);
    // Highest surviving frame owner is user 7.
    try testing.expectEqual(@as(u32, 8), room.next_user);
}

test "save and load through the file system" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const path = try std.fs.path.join(gpa, &.{ dir_path, "canvas.dat" });
    defer gpa.free(path);

    try save(io, gpa, path, sampleSnapshot());
    var room: Room = .{ .gpa = gpa, .io = io };
    defer room.deinit();
    try load(&room, path);
    try testing.expectEqual(@as(usize, 3), room.tiles.count());
    try testing.expectEqual(@as(usize, 2), room.links.count());
    try testing.expectEqual(@as(usize, 1), room.frames.count());

    // A corrupt file is moved aside and the room starts empty.
    try tmp.dir.writeFile(io, .{ .sub_path = "canvas.dat", .data = "CNVS garbage" });
    var room2: Room = .{ .gpa = gpa, .io = io };
    defer room2.deinit();
    try load(&room2, path);
    try testing.expectEqual(@as(usize, 0), room2.tiles.count());
    const bad = try tmp.dir.readFileAlloc(io, "canvas.dat.bad", gpa, .limited(100));
    defer gpa.free(bad);
    try testing.expectEqualStrings("CNVS garbage", bad);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "canvas.dat", .{}));
}
