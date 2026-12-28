//! Recognize CommonMark raw HTML boundaries without validating or sanitizing markup.

const std = @import("std");

pub const BlockEnd = union(enum) {
    literal: []const u8,
    folded: []const u8,
    blank,
    blank_without_interrupting,

    /// Test explicit closing sequences only. The block parser handles blank
    /// lines separately so that they remain available to enclosing containers.
    pub fn closes(self: BlockEnd, line: []const u8) bool {
        switch (self) {
            .literal => |needle| return std.mem.indexOf(u8, line, needle) != null,
            .folded => |needle| {
                if (needle.len > line.len) return false;
                for (0..line.len - needle.len + 1) |i| {
                    if (std.ascii.eqlIgnoreCase(line[i..][0..needle.len], needle)) return true;
                }
                return false;
            },
            .blank, .blank_without_interrupting => return false,
        }
    }
};

/// `line` excludes indentation. The caller checks indentation columns.
pub fn blockStart(line: []const u8) ?BlockEnd {
    if (line.len < 2 or line[0] != '<') return null;
    if (std.mem.startsWith(u8, line, "<!--")) return .{ .literal = "-->" };
    if (std.mem.startsWith(u8, line, "<?")) return .{ .literal = "?>" };
    if (std.mem.startsWith(u8, line, "<![CDATA[")) return .{ .literal = "]]>" };
    if (line[1] == '!' and line.len > 2 and std.ascii.isAlphabetic(line[2])) {
        return .{ .literal = ">" };
    }

    const closing = line[1] == '/';
    const start: usize = if (closing) 2 else 1;
    const end = tagNameEnd(line, start) orelse return null;
    const name = line[start..end];
    const tail = line[end..];
    if (tail.len == 0 or space(tail[0]) or tail[0] == '>') {
        if (!closing) {
            const containers = .{ "script", "pre", "style", "textarea" };
            inline for (containers) |tag| {
                if (std.ascii.eqlIgnoreCase(name, tag)) return .{ .folded = "</" ++ tag ++ ">" };
            }
        }
    }
    if (tail.len == 0 or space(tail[0]) or tail[0] == '>' or
        std.mem.startsWith(u8, tail, "/>"))
    {
        for (block_names) |tag| {
            if (std.ascii.eqlIgnoreCase(name, tag)) return .blank;
        }
    }
    const tag_end = tagEnd(line) orelse return null;
    if (std.mem.trim(u8, line[tag_end..], " \t").len == 0) return .blank_without_interrupting;
    return null;
}

pub fn inlineEnd(input: []const u8) ?usize {
    if (input.len < 2 or input[0] != '<') return null;
    if (std.mem.startsWith(u8, input, "<!--")) {
        if (std.mem.startsWith(u8, input, "<!-->")) return 5;
        if (std.mem.startsWith(u8, input, "<!--->")) return 6;
        return endOf(input, 4, "-->");
    }
    if (std.mem.startsWith(u8, input, "<?")) return endOf(input, 2, "?>");
    if (std.mem.startsWith(u8, input, "<![CDATA[")) return endOf(input, 9, "]]>");
    if (input[1] == '!') {
        if (input.len < 3 or !std.ascii.isAlphabetic(input[2])) return null;
        return endOf(input, 3, ">");
    }
    return tagEnd(input);
}

fn endOf(input: []const u8, start: usize, needle: []const u8) ?usize {
    const end = std.mem.indexOfPos(u8, input, start, needle) orelse return null;
    return end + needle.len;
}

fn tagEnd(input: []const u8) ?usize {
    const closing = input[1] == '/';
    var i = tagNameEnd(input, if (closing) 2 else 1) orelse return null;
    while (i < input.len) {
        const before_space = i;
        skipSpace(input, &i);
        if (i == input.len) return null;
        if (input[i] == '>') return i + 1;
        if (closing) return null;
        if (input[i] == '/' and i + 1 < input.len and input[i + 1] == '>') return i + 2;
        if (i == before_space or !attributeStart(input[i])) return null;
        i += 1;
        while (i < input.len and (attributeStart(input[i]) or std.ascii.isDigit(input[i]) or
            input[i] == '-' or input[i] == '.')) : (i += 1)
        {}
        const name_end = i;
        skipSpace(input, &i);
        if (i == input.len or input[i] != '=') {
            i = name_end;
            continue;
        }
        i += 1;
        skipSpace(input, &i);
        if (i == input.len) return null;
        const value = input[i];
        if (value == '"' or value == '\'') {
            const close = std.mem.indexOfScalarPos(u8, input, i + 1, value) orelse return null;
            i = close + 1;
        } else {
            const start = i;
            while (i < input.len and !space(input[i]) and
                std.mem.indexOfScalar(u8, "\"'=<>`", input[i]) == null) : (i += 1)
            {}
            if (i == start) return null;
        }
    }
    return null;
}

fn tagNameEnd(input: []const u8, start: usize) ?usize {
    if (start >= input.len or !std.ascii.isAlphabetic(input[start])) return null;
    var i = start + 1;
    while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '-')) : (i += 1) {}
    return i;
}

fn attributeStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == ':';
}

fn space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn skipSpace(input: []const u8, i: *usize) void {
    while (i.* < input.len and space(input[i.*])) i.* += 1;
}

const block_names = [_][]const u8{
    "address",
    "article",
    "aside",
    "base",
    "basefont",
    "blockquote",
    "body",
    "caption",
    "center",
    "col",
    "colgroup",
    "dd",
    "details",
    "dialog",
    "dir",
    "div",
    "dl",
    "dt",
    "fieldset",
    "figcaption",
    "figure",
    "footer",
    "form",
    "frame",
    "frameset",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "head",
    "header",
    "hr",
    "html",
    "iframe",
    "legend",
    "li",
    "link",
    "main",
    "menu",
    "menuitem",
    "nav",
    "noframes",
    "ol",
    "optgroup",
    "option",
    "p",
    "param",
    "search",
    "section",
    "summary",
    "table",
    "tbody",
    "td",
    "tfoot",
    "th",
    "thead",
    "title",
    "tr",
    "track",
    "ul",
};
