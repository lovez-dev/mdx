//! Parse CommonMark link destinations, titles and reference definitions.
//! Scratch owns normalized labels until the last deferred inline pass.

const std = @import("std");
const ast = @import("../ast/document.zig");
const entity = @import("../text/entity.zig");
const chars = @import("chars.zig");
const decodeUtf8 = chars.decodeUtf8;
const isUnicodeWhitespace = chars.isUnicodeWhitespace;
const isAsciiPunctuation = chars.isAsciiPunctuation;

pub const References = struct {
    by_label: std.StringHashMapUnmanaged(Definition) = .empty,
    abbreviations: std.StringHashMapUnmanaged([]const u8) = .empty,

    const Definition = struct {
        destination: []const u8,
        title: ?[]const u8,
        stable: ?ast.Link = null,
    };

    /// A successful lookup borrows the table entry so deferred references
    /// can share a promoted link. Inserting more labels may move that entry.
    pub fn lookup(
        self: *const References,
        label: []const u8,
        scratch: std.mem.Allocator,
    ) !?*Definition {
        const normalized = try normalizeLabel(scratch, label);
        return self.by_label.getPtr(normalized);
    }
};

/// Return the byte count occupied by leading reference definitions. Keep
/// input and the scratch arena alive through all deferred reference lookups.
pub fn definitions(
    refs: *References,
    scratch: std.mem.Allocator,
    input: []const u8,
) !usize {
    var offset: usize = 0;
    while (offset < input.len) {
        const parsed = try parseDefinition(refs, scratch, input, offset) orelse break;
        offset = parsed;
    }
    return offset;
}

pub const InlineDestination = struct {
    stable: ?ast.Link = null,
    destination: []const u8,
    title: ?[]const u8,
    next: usize,
};

fn parseDefinition(
    refs: *References,
    scratch: std.mem.Allocator,
    input: []const u8,
    start: usize,
) !?usize {
    if (input[start] != '[') return null;
    const end = findDefinitionLabelEnd(input, start + 1, input.len) orelse return null;
    if (end + 1 >= input.len or input[end + 1] != ':') return null;
    const raw = input[start + 1 .. end];
    if (!validLabelLength(raw)) return null;
    const label = try normalizeLabel(scratch, raw);
    if (label.len == 0) return null;
    var index = end + 2;
    while (index < input.len and std.ascii.isWhitespace(input[index])) index += 1;
    const line_end = std.mem.indexOfScalarPos(u8, input, index, '\n') orelse input.len;
    const destination_result = try parseDefinitionDestination(
        scratch,
        input,
        index,
        line_end,
    ) orelse return null;
    index = destination_result.next;
    if (index < line_end and !std.ascii.isWhitespace(input[index])) return null;
    while (index < input.len and std.ascii.isWhitespace(input[index])) index += 1;

    var title: ?[]const u8 = null;
    var next = @min(line_end + 1, input.len);
    if (try parseTitle(scratch, input, index, input.len)) |parsed| {
        var tail = parsed.next;
        while (tail < input.len and (input[tail] == ' ' or input[tail] == '\t')) tail += 1;
        if (tail == input.len or input[tail] == '\n') {
            title = parsed.value;
            next = @min(tail + 1, input.len);
        }
    }
    if (index < line_end and title == null) return null;
    const entry = try refs.by_label.getOrPut(scratch, label);
    if (!entry.found_existing) entry.value_ptr.* = .{
        .destination = destination_result.destination,
        .title = title,
    };
    return next;
}

const ParsedDestination = struct {
    destination: []const u8,
    title: ?[]const u8,
    next: usize,
};

fn parseDefinitionDestination(
    scratch: std.mem.Allocator,
    input: []const u8,
    start: usize,
    end: usize,
) !?ParsedDestination {
    if (start >= end) return null;
    var index = start;
    var raw_end = start;
    if (input[index] == '<') {
        index += 1;
        while (index < end and input[index] != '>') {
            if (input[index] == '\\' and index + 1 < end) index += 2 else index += 1;
        }
        if (index >= end) return null;
        raw_end = index;
        const destination = try decodeEscapesAndEntities(scratch, input[start + 1 .. raw_end]);
        return .{ .destination = destination, .title = null, .next = index + 1 };
    }

    var depth: usize = 0;
    while (index < end) {
        const byte = input[index];
        if (byte == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (byte == '(') {
            depth += 1;
            if (depth > 32) return null;
        } else if (byte == ')') {
            if (depth == 0) break;
            depth -= 1;
        } else if ((byte == ' ' or byte == '\t') and depth == 0) {
            break;
        }
        index += 1;
    }
    if (index == start or depth != 0) return null;
    raw_end = index;
    return .{
        .destination = try decodeEscapesAndEntities(scratch, input[start..raw_end]),
        .title = null,
        .next = raw_end,
    };
}

const ParsedTitle = struct {
    value: []const u8,
    next: usize,
};

fn parseTitle(
    scratch: std.mem.Allocator,
    input: []const u8,
    start: usize,
    end: usize,
) !?ParsedTitle {
    if (start >= end) return null;
    const opener = input[start];
    const closer: u8 = switch (opener) {
        '\'' => '\'',
        '"' => '"',
        '(' => ')',
        else => return null,
    };
    var index = start + 1;
    while (index < end) {
        if (input[index] == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (input[index] == closer) {
            return .{
                .value = try decodeEscapesAndEntities(scratch, input[start + 1 .. index]),
                .next = index + 1,
            };
        }
        index += 1;
    }
    return null;
}

// Report the lookahead consumed even on a failed match. Repeated unfinished
// titles must not be allowed to scan the entire suffix without a bound.
pub fn parseInlineDestination(
    scratch: std.mem.Allocator,
    input: []const u8,
    cursor: *usize,
    end: usize,
) !?InlineDestination {
    if (cursor.* >= end) return error.LinkScanLimit;
    var index = cursor.* + 1;
    defer cursor.* = index;
    while (index < end and (input[index] == ' ' or input[index] == '\t' or
        input[index] == '\n')) index += 1;
    if (index >= end) return null;

    var destination: []const u8 = undefined;
    if (input[index] == '<') {
        const begin = index + 1;
        index = begin;
        while (index < end and input[index] != '>') {
            if (input[index] == '<' or input[index] == '\n') return null;
            if (input[index] == '\\' and index + 1 < end) index += 1;
            index += 1;
        }
        if (index == end) return null;
        destination = try decodeEscapesAndEntities(scratch, input[begin..index]);
        index += 1;
    } else {
        const destination_start = index;
        var depth: usize = 0;
        while (index < end) {
            const byte = input[index];
            if (byte == '\\' and index + 1 < end) {
                index += 2;
                continue;
            }
            if (byte == '(') {
                depth += 1;
                if (depth > 32) return null;
            } else if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            } else if ((byte == ' ' or byte == '\t' or byte == '\n') and depth == 0) {
                break;
            }
            index += 1;
        }
        if (depth != 0) return null;
        destination = try decodeEscapesAndEntities(scratch, input[destination_start..index]);
    }

    while (index < end and (input[index] == ' ' or input[index] == '\t' or
        input[index] == '\n')) index += 1;
    var title: ?[]const u8 = null;
    if (index < end and input[index] != ')') {
        const parsed_title = (try parseTitle(scratch, input, index, end)) orelse {
            if (input[index] == 39 or input[index] == '"' or input[index] == '(') index = end;
            return null;
        };
        title = parsed_title.value;
        index = parsed_title.next;
        while (index < end and (input[index] == ' ' or input[index] == '\t' or
            input[index] == '\n')) index += 1;
    }
    if (index >= end or input[index] != ')') return null;
    index += 1;
    return .{ .destination = destination, .title = title, .next = index };
}

/// Unchanged bytes borrow input. Promote any scratch-backed result with
/// Document.text before storing it in a node.
pub fn decodeEscapesAndEntities(scratch: std.mem.Allocator, input: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var plain: usize = 0;
    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        switch (input[index]) {
            '\\' => {
                if (index + 1 >= input.len or !isAsciiPunctuation(input[index + 1])) continue;
                try output.appendSlice(scratch, input[plain..index]);
                index += 1;
                plain = index;
            },
            '&' => {
                var buffer: [4]u8 = undefined;
                const decoded = entity.decode(input[index..], &buffer) orelse continue;
                try output.appendSlice(scratch, input[plain..index]);
                try output.appendSlice(scratch, decoded.bytes);
                index += decoded.len - 1;
                plain = index + 1;
            },
            else => {},
        }
    }
    if (plain == 0) return input;
    try output.appendSlice(scratch, input[plain..]);
    return output.items;
}

fn normalizeLabel(scratch: std.mem.Allocator, input: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    var pending_space = false;
    while (index < input.len) {
        const decoded = decodeUtf8(input, index);
        const cp = decoded.codepoint;
        const length = decoded.length;
        if (isUnicodeWhitespace(cp)) {
            pending_space = output.items.len != 0;
            index += length;
            continue;
        }
        if (pending_space) {
            try output.append(scratch, ' ');
            pending_space = false;
        }
        if (cp < 0x80) {
            try output.append(scratch, std.ascii.toLower(@intCast(cp)));
        } else {
            const original = input[index .. index + length];
            try output.appendSlice(scratch, @import("../text/unicode_data.zig").fold(cp, original));
        }
        index += length;
    }
    return output.items;
}

/// CommonMark limits labels to 999 characters. The byte count settles both
/// extremes without decoding. Count code points only in the ambiguous range.
pub fn validLabelLength(label: []const u8) bool {
    if (label.len <= 999) return true;
    if (label.len > 4 * 999) return false;
    return (std.unicode.utf8CountCodepoints(label) catch return false) <= 999;
}

pub fn findDefinitionLabelEnd(input: []const u8, start: usize, end: usize) ?usize {
    var index = start;
    while (index < end and index - start <= 4 * 999) {
        if (input[index] == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (input[index] == ']') return index;
        if (input[index] == '[') return null;
        index += 1;
    }
    return null;
}
