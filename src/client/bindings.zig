//! How the user drives the canvas: keyboard shortcuts, mouse buttons and the
//! wheel. Edit this file to change controls; the editor reads everything
//! from here.
const std = @import("std");
const input = @import("input.zig");
const tools = @import("tools.zig");

pub const Action = union(enum) {
    /// Switch to a tool.
    tool: tools.Id,
    /// Use a tool only while the key is held (e.g. space to pan).
    hold_tool: tools.Id,
    /// Pick item `n` in the active tool's options row (e.g. wire color).
    tool_option: usize,
    /// Rotate what the active tool places (with the cursor tool: the
    /// selection): +1 clockwise, -1 counter-clockwise.
    rotate: i8,
    /// Delete the selection (cursor tool).
    delete,
    /// Copy the selection to the clipboard (cursor tool; see clipboard.zig).
    copy,
    /// Copy the selection, then delete it.
    cut,
    /// Show the clipboard under the pointer; a click places it (switches to
    /// the cursor tool).
    paste,
    /// Paste a copy of the selection right next to it.
    duplicate,
    /// Undo / redo your own last edit (see history.zig).
    undo,
    redo,
    /// Cancel a drag in progress (marquee, move, pin, resize, a panel item)
    /// or a pending paste; with none, clear the selection.
    cancel,
    /// PLAY / STOP the active board's test; true = skip to the end (run
    /// every remaining row at once).
    play: bool,
    zoom_in,
    zoom_out,
    zoom_reset,
    /// Jump the camera back to the world origin at 100%.
    home,
    /// Open / close the help overlay (lists these controls).
    help,

    /// What the action does, for the help overlay.
    pub fn describe(a: Action) []const u8 {
        return switch (a) {
            .tool => |id| switch (id) {
                .pointer => "CURSOR TOOL",
                .wire => "WIRE TOOL",
                .toggle => "TOGGLE TOOL",
                .nand => "NAND TOOL",
                .pan => "PAN TOOL",
            },
            .hold_tool => |id| switch (id) {
                .pan => "HOLD TO PAN",
                else => "HOLD FOR A TOOL",
            },
            .tool_option => "TOOL OPTION (WIRE COLOR)",
            .rotate => |dir| if (dir > 0) "ROTATE GATE" else "ROTATE GATE BACK",
            .delete => "DELETE SELECTION",
            .copy => "COPY",
            .cut => "CUT",
            .paste => "PASTE (CLICK TO PLACE)",
            .duplicate => "DUPLICATE",
            .cancel => "CANCEL PASTE, CLEAR SELECTION",
            .play => |instant| if (instant) "RUN THE WHOLE TEST" else "PLAY / STOP BOARD TEST",
            .undo => "UNDO",
            .redo => "REDO",
            .zoom_in => "ZOOM IN",
            .zoom_out => "ZOOM OUT",
            .zoom_reset => "ZOOM 100%",
            .home => "BACK TO ORIGIN",
            .help => "THIS HELP",
        };
    }
};

pub const KeyBinding = struct {
    /// DOM `KeyboardEvent.key`. Single characters match case-insensitively.
    key: []const u8,
    /// `ctrl` matches Ctrl or Cmd.
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    action: Action,
};

pub const keys = [_]KeyBinding{
    .{ .key = "v", .action = .{ .tool = .pointer } },
    .{ .key = "w", .action = .{ .tool = .wire } },
    .{ .key = "t", .action = .{ .tool = .toggle } },
    .{ .key = "n", .action = .{ .tool = .nand } },
    .{ .key = "r", .action = .{ .rotate = 1 } },
    .{ .key = "r", .shift = true, .action = .{ .rotate = -1 } },
    .{ .key = "h", .action = .{ .tool = .pan } },
    .{ .key = " ", .action = .{ .hold_tool = .pan } },
    .{ .key = "1", .action = .{ .tool_option = 0 } },
    .{ .key = "2", .action = .{ .tool_option = 1 } },
    .{ .key = "3", .action = .{ .tool_option = 2 } },
    .{ .key = "4", .action = .{ .tool_option = 3 } },
    .{ .key = "5", .action = .{ .tool_option = 4 } },
    .{ .key = "6", .action = .{ .tool_option = 5 } },
    .{ .key = "7", .action = .{ .tool_option = 6 } },
    .{ .key = "8", .action = .{ .tool_option = 7 } },
    .{ .key = "9", .action = .{ .tool_option = 8 } },
    .{ .key = "=", .ctrl = true, .action = .zoom_in },
    .{ .key = "+", .ctrl = true, .shift = true, .action = .zoom_in },
    .{ .key = "-", .ctrl = true, .action = .zoom_out },
    .{ .key = "0", .ctrl = true, .action = .zoom_reset },
    .{ .key = "p", .action = .{ .play = false } },
    .{ .key = "p", .shift = true, .action = .{ .play = true } },
    .{ .key = "Home", .action = .home },
    .{ .key = "Delete", .action = .delete },
    .{ .key = "Backspace", .action = .delete },
    .{ .key = "c", .ctrl = true, .action = .copy },
    .{ .key = "x", .ctrl = true, .action = .cut },
    .{ .key = "v", .ctrl = true, .action = .paste },
    .{ .key = "d", .ctrl = true, .action = .duplicate },
    .{ .key = "z", .ctrl = true, .action = .undo },
    .{ .key = "z", .ctrl = true, .shift = true, .action = .redo },
    .{ .key = "y", .ctrl = true, .action = .redo },
    .{ .key = "Escape", .action = .cancel },
    // "?" needs Shift on most layouts, but not all.
    .{ .key = "?", .shift = true, .action = .help },
    .{ .key = "?", .action = .help },
};

/// Mouse and modifier behaviour that isn't a key binding, for the help
/// overlay: "WHAT YOU DO\tWHAT HAPPENS" per line.
pub const mouse_help = [_][]const u8{
    "SHIFT+DRAG\tWIRE: PASS UNDER",
    "RIGHT DRAG\tERASE",
    "DRAG PIN\tMOVE A BOARD PIN",
    "DRAG CORNER\tRESIZE A BOARD",
    "MIDDLE DRAG\tPAN",
    "SPACE+DRAG\tPAN",
    "WHEEL\tPAN (SHIFT: SIDEWAYS)",
    "CTRL+WHEEL\tZOOM",
    "CLICK A CURSOR\tFOLLOW THAT USER",
    "CLICK YOUR NAME\tSET YOUR NAME",
    "ESC OR ?\tCLOSE THIS HELP",
};

/// Short label for a binding's key, e.g. "CTRL+C", "SHIFT+R", "SPACE".
/// Shift is only spelled out for letters ("?" and "+" imply it).
pub fn keyLabel(w: *std.Io.Writer, b: KeyBinding) !void {
    if (b.ctrl) try w.writeAll("CTRL+");
    if (b.alt) try w.writeAll("ALT+");
    if (b.shift and b.key.len == 1 and std.ascii.isAlphabetic(b.key[0])) try w.writeAll("SHIFT+");
    const names = [_][2][]const u8{ .{ " ", "SPACE" }, .{ "Escape", "ESC" }, .{ "Delete", "DEL" }, .{ "Backspace", "BKSP" } };
    for (names) |n| if (std.mem.eql(u8, b.key, n[0])) return w.writeAll(n[1]);
    for (b.key) |c| try w.writeByte(std.ascii.toUpper(c));
}

/// The help overlay's text, generated from `keys` then `mouse_help`: one
/// "KEYS\tWHAT IT DOES" per line. Bindings with the same description share a
/// line; a run of digit keys reads "1-9".
pub fn writeHelp(w: *std.Io.Writer) !void {
    for (keys, 0..) |b, i| {
        const what = b.action.describe();
        // Only the first binding with this description starts a line.
        const first = for (keys[0..i]) |prev| {
            if (std.mem.eql(u8, prev.action.describe(), what)) break false;
        } else true;
        if (!first) continue;
        var lo: u8 = 0;
        var hi: u8 = 0;
        var digits = true;
        var count: usize = 0;
        for (keys[i..]) |o| {
            if (!std.mem.eql(u8, o.action.describe(), what)) continue;
            count += 1;
            const d = o.key.len == 1 and std.ascii.isDigit(o.key[0]) and !o.ctrl and !o.alt;
            if (!d) digits = false else {
                if (count == 1 or o.key[0] < lo) lo = o.key[0];
                if (count == 1 or o.key[0] > hi) hi = o.key[0];
            }
        }
        if (digits and count > 1) {
            try w.print("{c}-{c}", .{ lo, hi });
        } else {
            // Distinct labels, comma separated.
            var labels: [8][16]u8 = undefined;
            var lens: [8]usize = undefined;
            var n: usize = 0;
            for (keys[i..]) |o| {
                if (!std.mem.eql(u8, o.action.describe(), what) or n == labels.len) continue;
                var lw: std.Io.Writer = .fixed(&labels[n]);
                keyLabel(&lw, o) catch continue;
                const l = lw.buffered();
                const dup = for (0..n) |j| {
                    if (std.mem.eql(u8, labels[j][0..lens[j]], l)) break true;
                } else false;
                if (dup) continue;
                if (n > 0) try w.writeAll(", ");
                try w.writeAll(l);
                lens[n] = l.len;
                n += 1;
            }
        }
        try w.print("\t{s}\n", .{what});
    }
    for (mouse_help) |line| try w.print("{s}\n", .{line});
}

test "help text lists every binding once" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHelp(&w);
    const text = w.buffered();
    const expect = [_][]const u8{
        "V\tCURSOR TOOL\n",
        "W\tWIRE TOOL\n",
        "R\tROTATE GATE\n",
        "SHIFT+R\tROTATE GATE BACK\n",
        "SPACE\tHOLD TO PAN\n",
        "1-9\tTOOL OPTION (WIRE COLOR)\n",
        "CTRL+=, CTRL++\tZOOM IN\n",
        "P\tPLAY / STOP BOARD TEST\n",
        "DEL, BKSP\tDELETE SELECTION\n",
        "CTRL+V\tPASTE (CLICK TO PLACE)\n",
        "ESC\tCANCEL PASTE, CLEAR SELECTION\n",
        "?\tTHIS HELP\n",
        "SHIFT+DRAG\tWIRE: PASS UNDER\n",
        "CTRL+WHEEL\tZOOM\n",
    };
    for (expect) |e| {
        if (std.mem.indexOf(u8, text, e) == null) {
            std.debug.print("missing \"{s}\" in:\n{s}\n", .{ e, text });
            return error.TestExpectedEqual;
        }
    }
    // One line per distinct description: "?" appears once.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\tTHIS HELP\n"));
    // Every character can be drawn (font has a glyph, or it's a separator).
    const font = @import("font.zig");
    for (text) |c| if (c != ' ' and c != '\t' and c != '\n') try std.testing.expect(font.glyph(c) != 0);
}

/// Toolbar buttons, left to right (top center of the screen).
pub const toolbar = [_]tools.Id{ .pointer, .wire, .toggle, .nand };

/// Dragging with these mouse buttons uses the given tool regardless of the
/// active tool (null = route to the active tool).
pub const button_tool = struct {
    pub const left: ?tools.Id = null;
    pub const middle: ?tools.Id = .pan;
    pub const right: ?tools.Id = null;
};

pub const WheelAction = enum { pan, zoom };

pub const wheel = struct {
    /// Plain scroll / two-finger swipe.
    pub const plain: WheelAction = .pan;
    /// With Ctrl/Cmd held (also what browsers send for trackpad pinch).
    pub const ctrl: WheelAction = .zoom;
    /// Zoom factor per wheel delta unit.
    pub const zoom_speed: f32 = 0.0015;
    /// Wheel deltas at least this large (device px) are treated as a mouse
    /// wheel notch and eased; smaller ones (trackpads) apply immediately.
    pub const notch_threshold: f32 = 40;
};

/// Camera feel. See Camera.Motion for what each rate means.
pub const camera = struct {
    pub const motion: @import("Camera.zig").Motion = .{
        .zoom_rate = 20,
        .pan_rate = 22,
        .friction = friction,
        .min_speed = 20,
    };
    /// Momentum decay after a drag-release (1/s). 0 disables momentum.
    pub const friction: f32 = 5;
    /// Release velocity is measured over this much recent motion.
    pub const fling_window_ms: f64 = 80;
    /// No fling if the pointer rested this long before release.
    pub const fling_max_rest_ms: f64 = 40;
};

pub fn match(b: KeyBinding, k: input.Key) bool {
    if (b.shift != k.mods.shift or b.ctrl != k.mods.primary() or b.alt != k.mods.alt) return false;
    if (b.key.len == 1 and k.key.len == 1) {
        return std.ascii.toLower(b.key[0]) == std.ascii.toLower(k.key[0]);
    }
    return std.mem.eql(u8, b.key, k.key);
}
