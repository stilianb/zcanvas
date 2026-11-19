//! Input event types delivered from the JS shim to the editor and tools.

pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
    _pad: u4 = 0,

    /// Ctrl on Linux/Windows, Cmd on macOS.
    pub fn primary(m: Mods) bool {
        return m.ctrl or m.meta;
    }
};

pub const Button = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
    _,
};

pub const Pointer = struct {
    /// Device pixels, relative to the canvas.
    sx: f32,
    sy: f32,
    /// World coordinates (camera applied).
    wx: f32,
    wy: f32,
    button: Button,
    mods: Mods,
    /// Event timestamp, ms (same clock as the frame time).
    time: f64,
};

pub const Key = struct {
    /// DOM `KeyboardEvent.key` ("a", "Escape", " ", "ArrowLeft", ...).
    key: []const u8,
    mods: Mods,
    repeat: bool,
};
