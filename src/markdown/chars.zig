//! Delimiter classification and UTF-8 decoding shared with reference labels.
//! Invalid sequences advance one byte so scanning always makes progress.

const std = @import("std");

pub fn isAsciiPunctuation(byte: u8) bool {
    return (byte >= 0x21 and byte <= 0x2f) or (byte >= 0x3a and byte <= 0x40) or
        (byte >= 0x5b and byte <= 0x60) or (byte >= 0x7b and byte <= 0x7e);
}

const Decoded = struct {
    codepoint: u21,
    length: usize,
};

pub fn decodeUtf8(input: []const u8, start: usize) Decoded {
    const invalid: Decoded = .{ .codepoint = 0xfffd, .length = 1 };
    const first = input[start];
    if (first < 0x80) return .{ .codepoint = first, .length = 1 };
    const len = std.unicode.utf8ByteSequenceLength(first) catch return invalid;
    if (len > input.len - start) return invalid;
    const cp = std.unicode.utf8Decode(input[start..][0..len]) catch return invalid;
    return .{ .codepoint = cp, .length = len };
}

pub fn previousCodepoint(input: []const u8, position: usize) ?Decoded {
    if (position == 0) return null;
    var start = position - 1;
    while (start > 0 and position - start < 4 and (input[start] & 0xc0) == 0x80) start -= 1;
    return decodeUtf8(input[0..position], start);
}

pub fn nextCodepoint(input: []const u8, position: usize) ?Decoded {
    if (position >= input.len) return null;
    return decodeUtf8(input, position);
}

pub fn isUnicodeWhitespace(codepoint: u21) bool {
    return switch (codepoint) {
        0x09...0x0d, 0x20, 0x85, 0xa0 => true,
        0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn isUnicodePunctuation(codepoint: u21) bool {
    if (codepoint < 128) return isAsciiPunctuation(@intCast(codepoint));
    return @import("../text/unicode_data.zig").punctuation(codepoint);
}
