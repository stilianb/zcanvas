//! Tiny 3x5 bitmap font. Each glyph is a 15-bit mask, row-major from the
//! top-left, MSB first. The GPU decodes these bits directly in the sprite
//! fragment shader, so no font texture is needed.
const std = @import("std");

pub const cols = 3;
pub const rows = 5;
/// Horizontal advance in cells (glyph + 1 cell spacing).
pub const advance = cols + 1;

/// Character code drawn as a check mark.
pub const check: u8 = 0x01;

pub fn glyph(ch: u8) u15 {
    return switch (std.ascii.toUpper(ch)) {
        '0' => 0b111_101_101_101_111,
        '1' => 0b010_110_010_010_111,
        '2' => 0b111_001_111_100_111,
        '3' => 0b111_001_111_001_111,
        '4' => 0b101_101_111_001_001,
        '5' => 0b111_100_111_001_111,
        '6' => 0b111_100_111_101_111,
        '7' => 0b111_001_001_001_001,
        '8' => 0b111_101_111_101_111,
        '9' => 0b111_101_111_001_111,
        'A' => 0b010_101_111_101_101,
        'B' => 0b110_101_110_101_110,
        'C' => 0b011_100_100_100_011,
        'D' => 0b110_101_101_101_110,
        'E' => 0b111_100_110_100_111,
        'F' => 0b111_100_110_100_100,
        'G' => 0b011_100_101_101_011,
        'H' => 0b101_101_111_101_101,
        'I' => 0b111_010_010_010_111,
        'J' => 0b001_001_001_101_010,
        'K' => 0b101_101_110_101_101,
        'L' => 0b100_100_100_100_111,
        'M' => 0b101_111_111_101_101,
        'N' => 0b110_101_101_101_101,
        'O' => 0b010_101_101_101_010,
        'P' => 0b110_101_110_100_100,
        'Q' => 0b010_101_101_110_011,
        'R' => 0b110_101_110_101_101,
        'S' => 0b011_100_010_001_110,
        'T' => 0b111_010_010_010_010,
        'U' => 0b101_101_101_101_111,
        'V' => 0b101_101_101_101_010,
        'W' => 0b101_101_111_111_101,
        'X' => 0b101_101_010_101_101,
        'Y' => 0b101_101_010_010_010,
        'Z' => 0b111_001_010_100_111,
        '-' => 0b000_000_111_000_000,
        ':' => 0b000_010_000_010_000,
        '.' => 0b000_000_000_000_010,
        '%' => 0b101_001_010_100_101,
        '>' => 0b100_010_001_010_100,
        '/' => 0b001_001_010_100_100,
        '=' => 0b000_111_000_111_000,
        '+' => 0b000_010_111_010_000,
        check => 0b000_001_001_101_010,
        else => 0,
    };
}

/// Width in device pixels of `str` drawn with `cell`-pixel glyph cells.
pub fn width(str: []const u8, cell: f32) f32 {
    if (str.len == 0) return 0;
    return @as(f32, @floatFromInt(str.len * advance - 1)) * cell;
}

pub fn height(cell: f32) f32 {
    return rows * cell;
}
