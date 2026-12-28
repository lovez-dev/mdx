//! Recognize GFM row boundaries and map decoded cell offsets to source bytes.

const std = @import("std");
const ast = @import("../ast/document.zig");
const inl = @import("inline.zig");

/// decoded must differ from raw only by replacing escaped pipes with pipes.
/// Each new origin starts after the contraction so a pipe's span includes
/// its backslash, even at the end of the cell.
pub fn cellOrigin(
    scratch: std.mem.Allocator,
    decoded: []const u8,
    raw: []const u8,
    base: usize,
) !inl.Origin {
    const starts = try scratch.alloc(inl.Origin.Line, raw.len - decoded.len + 1);
    starts[0] = .{ .local = 0, .original = base };
    var cursor: usize = 0;
    for (starts[1..], 1..) |*start, removed| {
        cursor = std.mem.findPos(u8, raw, cursor, "\\|").? + 2;
        start.* = .{ .local = cursor - removed, .original = base + cursor };
    }
    return .{ .lines = starts, .offset = 0 };
}

pub fn containsUnescapedPipe(text: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, text, start, '|')) |pipe| {
        var first = pipe;
        while (first > start and text[first - 1] == '\\') first -= 1;
        if ((pipe - first) % 2 == 0) return true;
        start = pipe + 1;
    }
    return false;
}

/// Use a scratch arena. A candidate can fail after allocating alignments
/// for the row, and the caller discards all candidates together.
pub fn parseDelimiterRow(
    allocator: std.mem.Allocator,
    buffer: *std.ArrayList([]const u8),
    text: []const u8,
) !?[]ast.Align {
    const cells = try splitTableCells(allocator, buffer, text);
    if (cells.len == 0) return null;

    const alignments = try allocator.alloc(ast.Align, cells.len);
    for (cells, 0..) |cell, index| {
        alignments[index] = stripTableAlignment(cell) orelse return null;
    }
    return alignments;
}

/// The result borrows the reusable cells array until its next use. Individual
/// entries still point into text and may outlive the array.
pub fn splitTableCells(
    allocator: std.mem.Allocator,
    cells: *std.ArrayList([]const u8),
    text: []const u8,
) ![][]const u8 {
    cells.clearRetainingCapacity();
    var start: usize = 0;
    var escaped = false;
    for (text, 0..) |byte, index| {
        if (escaped) {
            escaped = false;
        } else if (byte == '\\') {
            escaped = true;
        } else if (byte == '|') {
            try cells.append(allocator, text[start..index]);
            start = index + 1;
        }
    }
    try cells.append(allocator, text[start..]);
    var row = cells.items;
    if (std.mem.trim(u8, row[0], " \t").len == 0) row = row[1..];
    if (row.len > 0 and std.mem.trim(
        u8,
        row[row.len - 1],
        " \t",
    ).len == 0) row = row[0 .. row.len - 1];
    return row;
}

fn stripTableAlignment(text: []const u8) ?ast.Align {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 1) return null;
    const left = trimmed[0] == ':';
    const right = trimmed[trimmed.len - 1] == ':';
    const begin: usize = if (left) 1 else 0;
    const end = trimmed.len - @as(usize, if (right) 1 else 0);
    if (end <= begin) return null;
    for (trimmed[begin..end]) |byte| if (byte != '-') return null;
    if (end - begin < 1) return null;
    if (left and right) return .center;
    if (left) return .left;
    if (right) return .right;
    return .none;
}
