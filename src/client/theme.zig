//! Catppuccin Mocha. Colors are 0xAARRGGBB.

pub const base: u32 = 0xff1e1e2e;
pub const mantle: u32 = 0xff181825;
pub const crust: u32 = 0xff11111b;
pub const surface0: u32 = 0xff313244;
pub const surface1: u32 = 0xff45475a;
pub const overlay0: u32 = 0xff6c7086;
pub const text: u32 = 0xffcdd6f4;
pub const subtext: u32 = 0xffa6adc8;
pub const accent: u32 = 0xff89b4fa;
pub const red: u32 = 0xfff38ba8;
/// Wire colors, selectable before placing (index = Tile.color).
pub const wire_palette = [_]u32{
    0xfff9e2af, // yellow
    0xfff38ba8, // red
    0xffa6e3a1, // green
    0xff89b4fa, // blue
    0xffcba6f7, // mauve
    0xfffab387, // peach
    0xff94e2d5, // teal
    0xffcdd6f4, // white (text)
};
/// Wire arms drawn on components (toggles).
pub const wire: u32 = wire_palette[0];
pub const gate: u32 = 0xffb4befe; // lavender outline
pub const toggle_on: u32 = 0xffa6e3a1; // green
pub const toggle_off: u32 = 0xff6c7086; // overlay0
/// Opacity of placement previews.
pub const preview_alpha: f32 = 0.4;

/// Accent palette used for user cursors.
pub const palette = [_]u32{
    0xff89b4fa, // blue
    0xfff38ba8, // red
    0xffa6e3a1, // green
    0xfff9e2af, // yellow
    0xffcba6f7, // mauve
    0xfffab387, // peach
    0xff94e2d5, // teal
    0xfff5c2e7, // pink
    0xff74c7ec, // sapphire
    0xffb4befe, // lavender
    0xffeba0ac, // maroon
    0xfff2cdcd, // flamingo
};

pub fn userColor(user: u32) u32 {
    return palette[user % palette.len];
}
