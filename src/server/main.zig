//! Canvas server: serves the web client (embedded in the binary) over HTTP
//! and runs the realtime session over WebSocket at /ws.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const Room = @import("Room.zig");
const persist = @import("persist.zig");

const log = std.log.scoped(.server);

const assets = [_]struct { path: []const u8, body: []const u8, mime: []const u8 }{
    .{ .path = "/", .body = @embedFile("index.html"), .mime = "text/html; charset=utf-8" },
    .{ .path = "/main.js", .body = @embedFile("main.js"), .mime = "text/javascript" },
};

const wasm_bytes = @embedFile("client.wasm");
var wasm_url_buf: [48]u8 = undefined;
var wasm_url: []const u8 = "/client.wasm";

fn initWasmUrl() void {
    wasm_url = std.fmt.bufPrint(&wasm_url_buf, "/c/{x}.wasm", .{std.hash.Wyhash.hash(0, wasm_bytes)}) catch "/client.wasm";
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var port: u16 = 8080;
    var host: []const u8 = "127.0.0.1";
    var data_path: ?[]const u8 = "canvas.dat";
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--host") and i + 1 < args.len) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--no-persist")) {
            data_path = null;
        } else {
            std.debug.print("usage: canvas-server [--host 127.0.0.1] [--port 8080] [--data canvas.dat | --no-persist]\n", .{});
            return;
        }
    }

    var room: Room = .{ .gpa = gpa, .io = io };
    defer room.deinit();
    initWasmUrl();

    var group: Io.Group = .init;
    defer group.cancel(io);

    if (data_path) |path| {
        try persist.load(&room, path);
        room.dropAllBoards();
    }

    try group.concurrent(io, Room.tick, .{&room});
    if (data_path) |path| {
        persist.installSignalHandlers();
        try group.concurrent(io, persist.run, .{ &room, path });
    } else log.info("persistence disabled", .{});

    const address = try Io.net.IpAddress.parse(host, port);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    log.info("listening on http://{s}:{d}/", .{ host, port });

    while (true) {
        const stream = try server.accept(io);
        group.concurrent(io, handleConnection, .{ &room, stream }) catch |err| {
            log.err("cannot spawn connection task: {t}", .{err});
            stream.close(io);
        };
    }
}

test {
    _ = persist;
}

fn handleConnection(room: *Room, stream: Io.net.Stream) void {
    const io = room.io;
    defer stream.close(io);

    var recv_buffer: [64 * 1024]u8 = undefined;
    var send_buffer: [16 * 1024]u8 = undefined;
    var conn_reader = stream.reader(io, &recv_buffer);
    var conn_writer = stream.writer(io, &send_buffer);
    var server: http.Server = .init(&conn_reader.interface, &conn_writer.interface);

    while (true) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => return log.debug("receive head: {t}", .{err}),
        };
        switch (request.upgradeRequested()) {
            .websocket => |opt_key| {
                if (!std.mem.eql(u8, request.head.target, "/ws")) return;
                const key = opt_key orelse return;
                var ws = request.respondWebSocket(.{ .key = key }) catch return;
                ws.flush() catch return;
                serveSocket(room, &ws, stream);
                return;
            },
            .other => return,
            .none => serveStatic(&request) catch return,
        }
    }
}

fn serveStatic(request: *http.Server.Request) !void {
    const target = request.head.target;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    if (std.mem.eql(u8, path, wasm_url)) {
        return request.respond(wasm_bytes, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "application/wasm" },
            .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
        } });
    }
    // The unhashed path stays revalidated. It is not the URL the page loads.
    if (std.mem.eql(u8, path, "/client.wasm")) {
        return request.respond(wasm_bytes, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "application/wasm" },
            .{ .name = "cache-control", .value = "no-cache" },
        } });
    }
    if (std.mem.eql(u8, path, "/main.js")) return serveJs(request);
    for (assets) |a| {
        if (std.mem.eql(u8, path, a.path)) {
            return request.respond(a.body, .{ .extra_headers = &.{
                .{ .name = "content-type", .value = a.mime },
                .{ .name = "cache-control", .value = "no-cache" },
            } });
        }
    }
    try request.respond("not found\n", .{ .status = .not_found });
}

fn serveJs(request: *http.Server.Request) !void {
    const js = @embedFile("main.js");
    const needle = "fetch(\"client.wasm\")";
    const headers: http.Server.Request.RespondOptions = .{ .extra_headers = &.{
        .{ .name = "content-type", .value = "text/javascript" },
        .{ .name = "cache-control", .value = "no-cache" },
    } };
    const at = std.mem.indexOf(u8, js, needle) orelse return request.respond(js, headers);
    var repl: [80]u8 = undefined;
    const rel = if (wasm_url.len > 0 and wasm_url[0] == '/') wasm_url[1..] else wasm_url;
    const repl_s = std.fmt.bufPrint(&repl, "fetch(\"{s}\")", .{rel}) catch return request.respond(js, headers);
    var buf: [32 * 1024]u8 = undefined;
    const n = at + repl_s.len + (js.len - at - needle.len);
    if (n > buf.len) return request.respond(js, headers);
    @memcpy(buf[0..at], js[0..at]);
    @memcpy(buf[at..][0..repl_s.len], repl_s);
    const tail = js[at + needle.len ..];
    @memcpy(buf[at + repl_s.len ..][0..tail.len], tail);
    return request.respond(buf[0..n], headers);
}

fn serveSocket(room: *Room, ws: *http.Server.WebSocket, stream: Io.net.Stream) void {
    const io = room.io;

    var client: Room.Client = undefined;
    client.init();

    room.join(&client) catch |err| return log.err("join failed: {t}", .{err});

    // Writer runs concurrently, draining the outbox onto the socket.
    var writer = io.concurrent(writeLoop, .{ room, &client, ws, stream }) catch |err| {
        log.err("cannot spawn writer: {t}", .{err});
        room.leave(&client);
        drainOutbox(room, &client);
        return;
    };

    // Reader runs on this task.
    while (true) {
        const msg = ws.readSmallMessage() catch |err| switch (err) {
            error.ConnectionClose, error.EndOfStream, error.ReadFailed => break,
            else => {
                log.warn("user {d}: bad frame: {t}", .{ client.id, err });
                break;
            },
        };
        switch (msg.opcode) {
            .binary => room.handle(&client, msg.data) catch |err| switch (err) {
                error.Canceled => break,
                else => log.warn("user {d}: {t}", .{ client.id, err }),
            },
            else => {},
        }
    }

    room.leave(&client); // no new messages can be queued after this
    client.outbox.close(io);
    writer.await(io);
    drainOutbox(room, &client);
}

fn writeLoop(room: *Room, client: *Room.Client, ws: *http.Server.WebSocket, stream: Io.net.Stream) void {
    const io = room.io;
    var batch: [64]*Room.Message = undefined;
    defer stream.shutdown(io, .both) catch {}; // unblock the reader if we exit first
    while (true) {
        const n = client.outbox.get(io, &batch, 1) catch return; // closed or canceled
        var failed = false;
        for (batch[0..n]) |m| {
            if (!failed) ws.writeMessageUnflushed(m.bytes, .binary) catch {
                failed = true;
            };
            m.release(room.gpa);
        }
        if (failed) return;
        ws.flush() catch return;
    }
}

fn drainOutbox(room: *Room, client: *Room.Client) void {
    var batch: [64]*Room.Message = undefined;
    while (true) {
        const n = client.outbox.get(room.io, &batch, 0) catch return;
        if (n == 0) return;
        for (batch[0..n]) |m| m.release(room.gpa);
    }
}
