//! HTML character references and line normalization for both tree consumers.

const std = @import("std");
const entity = @import("../text/entity.zig");
const TextMode = @import("tree.zig").TextMode;

/// Borrow unchanged input or reuse output until the next decode call.
pub fn decode(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    bytes: []const u8,
    mode: TextMode,
    attribute: bool,
) ![]const u8 {
    const triggers = if (mode == .normal) "&\r\x00" else "\r\x00";
    var cursor = std.mem.findAny(u8, bytes, triggers) orelse return bytes;
    output.clearRetainingCapacity();
    try output.appendSlice(allocator, bytes[0..cursor]);
    while (cursor < bytes.len) {
        if (bytes[cursor] == '&' and mode == .normal) {
            var buffer: [4]u8 = undefined;
            if (decodeReference(bytes[cursor..], &buffer, attribute)) |match| {
                try output.appendSlice(allocator, match.bytes);
                cursor += match.len;
                continue;
            }
        }
        switch (bytes[cursor]) {
            '\r' => {
                try output.append(allocator, '\n');
                if (cursor + 1 < bytes.len and bytes[cursor + 1] == '\n') cursor += 1;
            },
            0 => try output.appendSlice(allocator, "\xef\xbf\xbd"),
            else => |byte| try output.append(allocator, byte),
        }
        cursor += 1;
    }
    return output.items;
}

/// Input begins at '&'. Numeric results borrow buffer. HTML permits some
/// missing semicolons that the Markdown entity decoder must reject.
pub fn decodeReference(input: []const u8, buffer: *[4]u8, attribute: bool) ?entity.Match {
    if (input.len > 2 and input[1] == '#') return decodeNumericReference(input, buffer);
    if (entity.decode(input, buffer)) |match| return match;
    // HTML defines a fixed set of legacy names whose semicolon may be omitted. In attributes
    // the same prefix stays literal when immediately followed by an alphanumeric or '='.
    var length: usize = @min(input.len - 1, 6);
    while (length != 0) : (length -= 1) {
        const prefix = input[1 .. length + 1];
        if (legacy_names.get(prefix) == null) continue;
        if (attribute and length + 1 < input.len) {
            const next = input[length + 1];
            if (std.ascii.isAlphanumeric(next) or next == '=') return null;
        }
        var named: [8]u8 = undefined;
        @memcpy(named[0 .. length + 1], input[0 .. length + 1]);
        named[length + 1] = ';';
        const match = entity.decode(named[0 .. length + 2], buffer) orelse return null;
        return .{ .len = length + 1, .bytes = match.bytes };
    }
    return null;
}

fn decodeNumericReference(input: []const u8, buffer: *[4]u8) ?entity.Match {
    const hex = input[2] == 'x' or input[2] == 'X';
    const first: usize = if (hex) 3 else 2;
    const base: u32 = if (hex) 16 else 10;
    var end = first;
    var scalar: u32 = 0;
    while (end < input.len) : (end += 1) {
        const digit = std.fmt.charToDigit(input[end], @intCast(base)) catch break;
        if (scalar <= 0x10ffff) scalar = scalar * base + digit;
    }
    if (end == first) return null;
    if (end < input.len and input[end] == ';') end += 1;
    if (scalar == 0 or scalar > 0x10ffff or (scalar >= 0xd800 and scalar <= 0xdfff)) {
        scalar = 0xfffd;
    } else if (scalar >= 0x80 and scalar <= 0x9f) {
        // HTML uses Windows-1252 for these references. Unmapped entries keep their value.
        const mapping = [_]u21{
            0x20ac, 0x81,   0x201a, 0x192,  0x201e, 0x2026, 0x2020, 0x2021,
            0x2c6,  0x2030, 0x160,  0x2039, 0x152,  0x8d,   0x17d,  0x8f,
            0x90,   0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014,
            0x2dc,  0x2122, 0x161,  0x203a, 0x153,  0x9d,   0x17e,  0x178,
        };
        scalar = mapping[scalar - 0x80];
    }
    const len = std.unicode.utf8Encode(@intCast(scalar), buffer) catch return null;
    return .{ .len = end, .bytes = buffer[0..len] };
}

const legacy_names = std.StaticStringMap(void).initComptime(.{
    .{"AElig"},  .{"AMP"},    .{"Aacute"}, .{"Acirc"},  .{"Agrave"}, .{"Aring"},  .{"Atilde"},
    .{"Auml"},   .{"COPY"},   .{"Ccedil"}, .{"ETH"},    .{"Eacute"}, .{"Ecirc"},  .{"Egrave"},
    .{"Euml"},   .{"GT"},     .{"Iacute"}, .{"Icirc"},  .{"Igrave"}, .{"Iuml"},   .{"LT"},
    .{"Ntilde"}, .{"Oacute"}, .{"Ocirc"},  .{"Ograve"}, .{"Oslash"}, .{"Otilde"}, .{"Ouml"},
    .{"QUOT"},   .{"REG"},    .{"THORN"},  .{"Uacute"}, .{"Ucirc"},  .{"Ugrave"}, .{"Uuml"},
    .{"Yacute"}, .{"aacute"}, .{"acirc"},  .{"acute"},  .{"aelig"},  .{"agrave"}, .{"amp"},
    .{"aring"},  .{"atilde"}, .{"auml"},   .{"brvbar"}, .{"ccedil"}, .{"cedil"},  .{"cent"},
    .{"copy"},   .{"curren"}, .{"deg"},    .{"divide"}, .{"eacute"}, .{"ecirc"},  .{"egrave"},
    .{"eth"},    .{"euml"},   .{"frac12"}, .{"frac14"}, .{"frac34"}, .{"gt"},     .{"iacute"},
    .{"icirc"},  .{"iexcl"},  .{"igrave"}, .{"iquest"}, .{"iuml"},   .{"laquo"},  .{"lt"},
    .{"macr"},   .{"micro"},  .{"middot"}, .{"nbsp"},   .{"not"},    .{"ntilde"}, .{"oacute"},
    .{"ocirc"},  .{"ograve"}, .{"ordf"},   .{"ordm"},   .{"oslash"}, .{"otilde"}, .{"ouml"},
    .{"para"},   .{"plusmn"}, .{"pound"},  .{"quot"},   .{"raquo"},  .{"reg"},    .{"sect"},
    .{"shy"},    .{"sup1"},   .{"sup2"},   .{"sup3"},   .{"szlig"},  .{"thorn"},  .{"times"},
    .{"uacute"}, .{"ucirc"},  .{"ugrave"}, .{"uml"},    .{"uuml"},   .{"yacute"}, .{"yen"},
    .{"yuml"},
});
