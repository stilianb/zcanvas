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
    /// Rotate what the active tool places: +1 clockwise, -1 counter-clockwise.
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
    /// Cancel a pending paste, or else clear the selection.
    cancel,
    /// PLAY / STOP the active board's test; true = skip to the end (run
    /// every remaining row at once).
    play: bool,
    zoom_in,
    zoom_out,
    zoom_reset,
    /// Jump the camera back to the world origin at 100%.
    home,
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
};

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
