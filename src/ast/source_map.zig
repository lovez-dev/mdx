//! Line index over borrowed source. Lines and UTF-16 columns are one based.
//! Offset and column conversions reject partial code points and CRLF interiors.

const std = @import("std");
const lex = @import("../html/lex.zig");
const ast = @import("document.zig");
const Self = @This();

pub const Position = struct { offset: usize, line: usize, col: usize };
pub const Range = struct { start: Position, end: Position };

source: []const u8,
starts: []const usize,
allocator: std.mem.Allocator,

/// Borrow source without copying it. Keep it unchanged until deinit, which
/// frees the line index with the supplied allocator. Rebuild after edits.
pub fn init(a: std.mem.Allocator, source: []const u8) !Self {
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(a);
    try starts.append(a, 0);
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\r' and i + 1 < source.len and source[i + 1] == '\n') i += 1;
        if (source[i] == '\n' or source[i] == '\r') try starts.append(a, i + 1);
    }
    return .{ .source = source, .starts = try starts.toOwnedSlice(a), .allocator = a };
}

pub fn deinit(self: *Self) void {
    self.allocator.free(self.starts);
    self.* = undefined;
}

/// Convert a zero-based byte boundary, including the end of the input.
/// A supplementary character advances the column by two UTF-16 units.
pub fn position(self: Self, offset: usize) !Position {
    if (offset > self.source.len) return error.InvalidOffset;
    if (offset > 0 and offset < self.source.len and
        self.source[offset - 1] == '\r' and self.source[offset] == '\n') return error.InvalidOffset;
    var lo: usize = 0;
    var hi = self.starts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.starts[mid] <= offset) lo = mid + 1 else hi = mid;
    }
    var col: usize = 1;
    var i = self.starts[lo - 1];
    while (i < offset) {
        const n = lex.width(self.source[i..]);
        col += 1 + @as(usize, @intFromBool(n == 4));
        i += n;
    }
    if (i != offset) return error.InvalidOffset;
    return .{ .line = lo, .col = col, .offset = i };
}

/// Return a byte offset. Columns inside a surrogate pair or past the
/// boundary immediately before a line ending return InvalidPosition.
pub fn offsetAt(self: Self, line: usize, col: usize) !usize {
    if (line == 0 or line > self.starts.len or col == 0) return error.InvalidPosition;
    var i = self.starts[line - 1];
    var current: usize = 1;
    while (current < col) {
        if (i == self.source.len or self.source[i] == '\r' or self.source[i] == '\n')
            return error.InvalidPosition;
        const n = lex.width(self.source[i..]);
        current += 1 + @as(usize, @intFromBool(n == 4));
        i += n;
    }
    if (current != col) return error.InvalidPosition;
    return i;
}

/// Both endpoints must be valid byte boundaries. The end stays exclusive.
pub fn range(self: Self, span: ast.Span) !Range {
    if (span.start > span.end) return error.InvalidOffset;
    return .{ .start = try self.position(span.start), .end = try self.position(span.end) };
}

test "positions round trip at UTF-8 and CRLF boundaries" {
    const text = "x\r\n# 🙂 ***word***\r\n";
    var map = try init(std.testing.allocator, text);
    defer map.deinit();

    for (0..text.len + 1) |i| {
        const inside_crlf = i == 2 or i == text.len - 1;
        const inside_emoji = i > 5 and i < 9;
        if (inside_crlf or inside_emoji) {
            try std.testing.expectError(error.InvalidOffset, map.position(i));
            continue;
        }
        const pos = try map.position(i);
        try std.testing.expectEqual(i, try map.offsetAt(pos.line, pos.col));
    }
    try std.testing.expectError(error.InvalidPosition, map.offsetAt(2, 4));
}
