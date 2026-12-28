//! Scan source spans and attributes without deciding where nodes belong.
//! The caller selects raw text states using the current element and namespace.

const std = @import("std");
const ast = @import("../ast/document.zig");
const lex = @import("lex.zig");
const html = @import("tree.zig");
const Tree = html.Tree;
const Tag = html.Tag;
const Element = html.Element;
const AttributeNames = html.AttributeNames;
const lowerName = html.lowerName;
const isSpace = html.isSpace;
const nameEnd = html.nameEnd;

pub const TagToken = struct {
    span: ast.Span,
    name: []const u8,
    element: Element,
    closing: bool,
    self_closing: bool,
    malformed: bool,
};

const Token = union(enum) {
    text: ast.Span,
    tag: TagToken,
    ignored: struct { span: ast.Span, malformed: bool },
};

pub const Tokenizer = struct {
    report: ?*lex.Report = null,
    attribute_spans: ?*std.ArrayList(ast.Span) = null,
    source: []const u8,
    index: usize = 0,

    /// Tag tokens index tree.attrs. Later scans may move the array, so keep
    /// indices across calls. Raw attribute bytes borrow the source.
    pub fn next(self: *Tokenizer, tree: *Tree, allocator: std.mem.Allocator) !?Token {
        if (self.index == self.source.len) return null;
        const start = self.index;
        if (self.tagStart(start)) {
            switch (self.source[start + 1]) {
                '!' => return self.declaration(),
                '?' => return self.bogusComment(),
                '/' => {
                    if (start + 2 < self.source.len and
                        !std.ascii.isAlphabetic(self.source[start + 2]))
                    {
                        return self.bogusComment();
                    }
                },
                else => {},
            }
            if (try self.tag(tree, allocator)) |tag_token| return .{ .tag = tag_token };
            if (self.report) |r| try r.add(self.source.len, "eof-in-tag");
            // An EOF inside an unfinished tag drops the incomplete token.
            self.index = self.source.len;
            return .{ .ignored = .{
                .span = .{ .start = start, .end = self.index },
                .malformed = true,
            } };
        }

        self.index += 1;
        while (self.index < self.source.len and !self.tagStart(self.index)) : (self.index += 1) {}
        return .{ .text = .{ .start = start, .end = self.index } };
    }

    fn tagStart(self: *const Tokenizer, index: usize) bool {
        if (self.source[index] != '<' or index + 1 == self.source.len) return false;
        return switch (self.source[index + 1]) {
            '!', '?' => true,
            '/' => index + 2 < self.source.len,
            else => |byte| std.ascii.isAlphabetic(byte),
        };
    }

    fn declaration(self: *Tokenizer) Token {
        const start = self.index;
        const tail = self.source[start..];
        if (std.mem.startsWith(u8, tail, "<!--")) {
            var cursor = start + 4;
            if (cursor < self.source.len and self.source[cursor] == '>') {
                self.index = cursor + 1;
            } else if (std.mem.startsWith(u8, self.source[cursor..], "->")) {
                self.index = cursor + 2;
            } else {
                while (cursor < self.source.len) : (cursor += 1) {
                    if (self.source[cursor] != '-') continue;
                    if (std.mem.startsWith(u8, self.source[cursor..], "-->")) {
                        self.index = cursor + 3;
                        return .{ .ignored = .{
                            .span = .{ .start = start, .end = self.index },
                            .malformed = false,
                        } };
                    }
                    if (std.mem.startsWith(u8, self.source[cursor..], "--!>")) {
                        self.index = cursor + 4;
                        break;
                    }
                } else {
                    self.index = self.source.len;
                }
            }
            return .{ .ignored = .{
                .span = .{ .start = start, .end = self.index },
                .malformed = true,
            } };
        }
        var ignored = self.bogusComment();
        const prefix = "<!doctype";
        if (tail.len > prefix.len and std.ascii.eqlIgnoreCase(tail[0..prefix.len], prefix) and
            (isSpace(tail[prefix.len]) or tail[prefix.len] == '>') and
            self.source[self.index - 1] == '>')
        {
            ignored.ignored.malformed = false;
        }
        return ignored;
    }

    fn bogusComment(self: *Tokenizer) Token {
        const start = self.index;
        self.index = if (std.mem.indexOfScalarPos(u8, self.source, start + 2, '>')) |end|
            end + 1
        else
            self.source.len;
        return .{ .ignored = .{
            .span = .{ .start = start, .end = self.index },
            .malformed = true,
        } };
    }

    fn tag(self: *Tokenizer, tree: *Tree, allocator: std.mem.Allocator) !?TagToken {
        const start = self.index;
        const closing = self.source[start + 1] == '/';
        const name_start = start + @as(usize, if (closing) 2 else 1);
        var cursor = name_start;
        while (cursor < self.source.len and !nameEnd(self.source[cursor])) : (cursor += 1) {}
        const name = self.source[name_start..cursor];
        const attrs_start = tree.attrs.items.len;
        var self_closing = false;
        var malformed = std.mem.indexOfScalar(u8, name, 0) != null;
        var seen: AttributeNames = .{};
        defer seen.deinit(allocator);
        var names = std.heap.ArenaAllocator.init(allocator);
        defer names.deinit();
        if (self.report) |r| try r.characters(name_start, cursor, .literal);
        while (cursor < self.source.len) {
            self.skipSpaces(&cursor);
            if (cursor == self.source.len) break;
            switch (self.source[cursor]) {
                '>' => {
                    if (closing) {
                        if (self.report) |r| {
                            if (seen.len != 0) try r.add(cursor, "end-tag-with-attributes");
                            if (self_closing) try r.add(cursor, "end-tag-with-trailing-solidus");
                        }
                    }
                    self.index = cursor + 1;
                    return .{
                        .span = .{ .start = start, .end = self.index },
                        .name = name,
                        .element = .{
                            .tag = Tag.fromName(name),
                            .leading_newline = self.index < self.source.len and
                                (self.source[self.index] == '\r' or
                                    self.source[self.index] == '\n'),
                            .attrs_start = attrs_start,
                            .attrs_end = tree.attrs.items.len,
                        },
                        .closing = closing,
                        .self_closing = self_closing,
                        .malformed = malformed or (closing and self_closing),
                    };
                },
                '/' => {
                    cursor += 1;
                    if (cursor < self.source.len and self.source[cursor] == '>') {
                        self_closing = true;
                    } else {
                        if (self.report) |r| {
                            if (cursor < self.source.len) {
                                try r.add(cursor, "unexpected-solidus-in-tag");
                            }
                        }
                        malformed = true;
                    }
                    continue;
                },
                else => {},
            }

            const attr_start = cursor;
            cursor += 1;
            while (cursor < self.source.len and !nameEnd(self.source[cursor]) and
                self.source[cursor] != '=') : (cursor += 1)
            {}
            const attr_name = self.source[attr_start..cursor];
            if (self.report) |r| {
                for (attr_name, attr_start..) |c, pos| switch (c) {
                    0 => try r.add(pos, "unexpected-null-character"),
                    '"', '\'', '<' => try r.add(pos, "unexpected-character-in-attribute-name"),
                    '=' => try r.add(pos, "unexpected-equals-sign-before-attribute-name"),
                    else => {},
                };
                const normalized = if (std.mem.findScalar(u8, attr_name, 0) != null)
                    try std.mem.replaceOwned(u8, names.allocator(), attr_name, "\x00", "�")
                else
                    attr_name;
                const key = try lowerName(names.allocator(), normalized);
                if (try seen.duplicate(allocator, key))
                    try r.add(cursor, "duplicate-attribute");
            }
            if (closing or std.mem.indexOfAny(u8, attr_name, "\x00=\"'<") != null) {
                malformed = true;
            }
            self.skipSpaces(&cursor);
            var value: []const u8 = "";
            if (cursor < self.source.len and self.source[cursor] == '=') {
                cursor += 1;
                self.skipSpaces(&cursor);
                if (cursor == self.source.len) break;
                const quote = self.source[cursor];
                if (quote == '"' or quote == '\'') {
                    cursor += 1;
                    const value_start = cursor;
                    cursor = std.mem.indexOfScalarPos(
                        u8,
                        self.source,
                        cursor,
                        quote,
                    ) orelse self.source.len;
                    if (self.report) |r| try r.characters(value_start, cursor, .attribute);
                    if (cursor == self.source.len) break;
                    value = self.source[value_start..cursor];
                    cursor += 1;
                    if (self.report) |r| {
                        if (cursor < self.source.len and !nameEnd(self.source[cursor]))
                            try r.add(cursor, "missing-whitespace-between-attributes");
                    }
                } else {
                    const value_start = cursor;
                    while (cursor < self.source.len and !isSpace(self.source[cursor]) and
                        self.source[cursor] != '>') : (cursor += 1)
                    {}
                    value = self.source[value_start..cursor];
                    if (self.report) |r| {
                        if (value.len == 0) try r.add(cursor, "missing-attribute-value");
                        try r.characters(value_start, cursor, .attribute);
                        for (value, value_start..) |c, pos| switch (c) {
                            '"', '\'', '<', 96, '=' => try r.add(
                                pos,
                                "unexpected-character-in-unquoted-attribute-value",
                            ),
                            else => {},
                        };
                    }
                    if (value.len == 0 or std.mem.indexOfAny(u8, value, "\"'<`=") != null) {
                        malformed = true;
                    }
                }
            }
            if (!closing) {
                try tree.attrs.append(allocator, .{ .name = attr_name, .value = value });
                if (self.attribute_spans) |spans| {
                    var end = cursor;
                    while (end > attr_start and isSpace(self.source[end - 1])) end -= 1;
                    try spans.append(allocator, .{ .start = attr_start, .end = end });
                }
            }
        }
        tree.attrs.items.len = attrs_start;
        return null;
    }

    fn skipSpaces(self: *const Tokenizer, cursor: *usize) void {
        while (cursor.* < self.source.len and isSpace(self.source[cursor.*])) : (cursor.* += 1) {}
    }

    // Script data can enter an escaped state inside a legacy comment. A nested
    // script opener then makes the first matching end tag part of the text.
    pub fn scriptEnd(self: *const Tokenizer, last: []const u8) !usize {
        var state: enum { data, escaped, double } = .data;
        var at = self.index;
        while (at < self.source.len) : (at += 1) {
            const rest = self.source[at..];
            if (state != .data and std.mem.startsWith(u8, rest, "-->")) {
                state = .data;
                at += 2;
                continue;
            }
            if (rest[0] != '<') continue;
            if (state != .double and last.len != 0 and rest.len > 2 and rest[1] == '/' and
                last.len < rest.len - 2 and
                std.ascii.eqlIgnoreCase(rest[2 .. 2 + last.len], last) and
                nameEnd(rest[last.len + 2])) return at;
            if (state == .data and std.mem.startsWith(u8, rest, "<!--")) {
                state = .escaped;
                at += 1;
            } else if (rest.len > 8 and std.ascii.startsWithIgnoreCase(rest, "</script") and
                nameEnd(rest[8]))
            {
                if (state != .double) continue;
                state = .escaped;
                at += 7;
            } else if (state == .escaped and rest.len > 7 and
                std.ascii.startsWithIgnoreCase(rest, "<script") and nameEnd(rest[7]))
            {
                state = .double;
                at += 6;
            }
        }
        if (self.report) |r| {
            if (state != .data) try r.add(at, "eof-in-script-html-comment-like-text");
        }
        return at;
    }

    pub fn rawEnd(self: *const Tokenizer, name: []const u8) usize {
        var cursor = self.index;
        while (std.mem.indexOfScalarPos(u8, self.source, cursor, '<')) |start| {
            const tail = self.source[start + 1 ..];
            if (tail.len >= 2 and tail[0] == '/' and name.len < tail.len - 1 and
                std.ascii.eqlIgnoreCase(tail[1 .. name.len + 1], name) and
                nameEnd(tail[name.len + 1])) return start;
            cursor = start + 1;
        }
        return self.source.len;
    }
};

/// Match an explicit outer pair for trusted Markdown round trips. Count
/// same-name openers, skip quoted attributes, comments and raw-text bodies.
pub fn pairedEnd(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    remaining: *usize,
    max_depth: usize,
) !?usize {
    if (bytes.len < 3 or bytes[0] != '<' or !std.ascii.isAlphabetic(bytes[1])) return null;
    const input = bytes[0..@min(bytes.len, remaining.*)];
    var reader = Tokenizer{ .source = input };
    defer remaining.* -= reader.index;
    var tree: Tree = .{};
    defer tree.deinit(allocator);
    var outer: []const u8 = "";
    var depth: usize = 0;
    while (try reader.next(&tree, allocator)) |token| {
        if (token != .tag) continue;
        const tag = token.tag;
        tree.attrs.clearRetainingCapacity();
        if (outer.len == 0) {
            if (tag.closing or tag.element.tag.isVoid()) return null;
            outer = tag.name;
        }
        if (std.ascii.eqlIgnoreCase(tag.name, outer)) {
            if (tag.closing) {
                depth -= 1;
                if (depth == 0) return reader.index;
            } else if (!tag.self_closing) {
                if (depth >= max_depth) return error.DepthLimit;
                depth += 1;
            } else if (depth == 0) return reader.index;
        }
        if (!tag.closing and tag.element.tag.textMode() != null) {
            reader.index = switch (tag.element.tag) {
                .plaintext => input.len,
                .script => try reader.scriptEnd("script"),
                else => reader.rawEnd(tag.name),
            };
        }
    }
    if (input.len < bytes.len) return error.LinkScanLimit;
    return null;
}

test "an unfinished tag discards its attributes but keeps the preceding tag intact" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const first = "<a title='a > b'>";
    const source = first ++ "<b id=lost title='unfinished";
    var scanner = Tokenizer{ .source = source };
    var tree: Tree = .{};
    defer tree.deinit(allocator);

    const anchor = (try scanner.next(&tree, allocator)).?.tag;
    try testing.expectEqual(first.len, anchor.span.end);
    const incomplete = (try scanner.next(&tree, allocator)).?.ignored;

    try testing.expect(incomplete.malformed);
    try testing.expectEqual(first.len, incomplete.span.start);
    try testing.expectEqual(source.len, incomplete.span.end);
    try testing.expectEqual(1, tree.attrs.items.len);
    try testing.expectEqualStrings("a > b", tree.attr(anchor.element, "title").?);
    try testing.expect(try scanner.next(&tree, allocator) == null);
}
