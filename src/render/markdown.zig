//! Serialize semantic nodes using the selected Markdown dialect. Delimiter
//! choices depend on adjacent siblings, including boundaries introduced by edits.

const std = @import("std");
const ast = @import("../ast/document.zig");
const hooks = @import("../hooks.zig");
const Options = ast.Options;

pub fn render(doc: *const ast.Document, writer: *std.Io.Writer, options: Options) !void {
    try blockChildren(doc, writer, .root, options, 0);
}

const Output = @import("output.zig").Output;

fn fenceLength(bytes: []const u8, marker: u8, minimum: usize) usize {
    var length = minimum;
    var run: usize = 0;
    for (bytes) |c| {
        run = if (c == marker) run + 1 else 0;
        length = @max(length, run + 1);
    }
    return length;
}

fn escaped(writer: *std.Io.Writer, s: []const u8, special: []const u8) !void {
    for (s) |c| {
        if (std.mem.findScalar(u8, special, c) != null) try writer.writeByte('\\');
        try writer.writeByte(c);
    }
}

fn linkField(writer: *std.Io.Writer, value: []const u8, special: []const u8) !void {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == '\t') {
            try writer.print("&#{d};", .{c});
            continue;
        }
        if (std.mem.findScalar(u8, special, c) != null) try writer.writeByte('\\');
        try writer.writeByte(c);
    }
}

fn sameStyle(doc: *const ast.Document, id: ast.NodeId, style: ast.Data) bool {
    return id != .none and std.meta.activeTag(doc.node(id).data) == std.meta.activeTag(style);
}

const Boundary = struct {
    underscore: ?bool = null,
    encode_first: bool = false,
};

fn emphasis(data: ast.Data) bool {
    return data == .emphasis or data == .strong;
}

fn inlineNode(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
    depth: usize,
    boundary: Boundary,
) anyerror!void {
    if (depth >= options.limits.max_depth) return error.DepthLimit;
    if (try hooks.render(options, .markdown, doc, id, writer)) return;
    const n = doc.node(id);
    switch (n.data) {
        .custom => |c| {
            try escaped(writer, c.literal, "\\[]*_`~<>|&#!{}$=^");
            try inlineChildren(doc, writer, id, options, depth + 1);
        },
        .abbreviation => try inlineChildren(doc, writer, id, options, depth + 1),
        .citation => |key| try writer.print("[@{s}]", .{key}),
        .emoji => |item| try writer.print(":{s}:", .{item.name}),
        .text => |s| {
            // HTML spans and AST edits can split an ordered marker across text nodes.
            const previous = if (n.prev != .none) doc.node(n.prev).data else ast.Data.document;
            const line_start = n.prev == .none or previous == .soft_break or
                previous == .hard_break;
            const after_digit = previous == .text and previous.text.len != 0 and
                std.ascii.isDigit(previous.text[previous.text.len - 1]);
            var digits: usize = 0;
            while (digits < s.len and std.ascii.isDigit(s[digits])) digits += 1;
            // An underscore cannot close inside a word. An entity gives the
            // delimiter a punctuation boundary without adding visible text.
            var offset: usize = 0;
            if (boundary.encode_first and s.len != 0 and
                (std.ascii.isAlphanumeric(s[0]) or s[0] >= 128))
            {
                const len = std.unicode.utf8ByteSequenceLength(s[0]) catch 0;
                if (len > 0 and len <= s.len) {
                    const cp = std.unicode.utf8Decode(s[0..len]) catch 0;
                    if (cp > 0 and (cp < 128 or cp >= 160)) {
                        try writer.print("&#{d};", .{cp});
                        offset = len;
                    }
                }
            }
            for (s[offset..], offset..) |c, i| {
                if (c == '\t' or c == '\n' or c == '\r') {
                    try writer.print("&#{d};", .{c});
                    continue;
                }
                const image_prefix = c == '!' and i + 1 == s.len and
                    n.next != .none and doc.node(n.next).data == .link;
                const ordered = (c == '.' or c == ')') and
                    ((i == 0 and after_digit) or (i == digits and digits > 0 and digits <= 9)) and
                    (i + 1 == s.len or std.ascii.isWhitespace(s[i + 1]));
                const block_marker = line_start and i == 0 and
                    std.mem.findScalar(u8, "-+=", c) != null;
                const special = std.mem.findScalar(u8, "\\|*_[]<>&~#", c) != null;
                const ext = options.extensions;
                const colon = c == ':' and (ext.emoji or
                    (line_start and i == 0 and (ext.containers or ext.definition_lists)));
                const attribute = ext.attributes and c == '{';
                // Literal addresses in HTML must not become links in GFM.
                const address = ext.autolink and (c == '@' or
                    (c == ':' and std.mem.startsWith(u8, s[i..], "://")) or
                    (c == '.' and i >= 3 and std.mem.eql(u8, s[i - 3 .. i], "www")));
                if (attribute or address or colon or (c == '=' and ext.highlight) or
                    (c == '^' and ext.superscript) or
                    ordered or block_marker or image_prefix or special or c == 96 or
                    (c == '$' and options.extensions.math)) try writer.writeByte('\\');
                try writer.writeByte(c);
            }
        },
        .soft_break => try writer.writeAll("\n"),
        .hard_break => try writer.writeAll("  \n"),
        .code_span => unreachable, // Processed as a run by inlineChildren.
        .highlight, .superscript, .subscript => {
            const marker = switch (n.data) {
                .highlight => "==",
                .superscript => "^",
                else => "~",
            };
            if (!sameStyle(doc, n.prev, n.data)) try writer.writeAll(marker);
            try inlineChildren(doc, writer, id, options, depth + 1);
            if (!sameStyle(doc, n.next, n.data)) try writer.writeAll(marker);
        },
        .wiki_link => |raw| {
            const target = try hooks.resolve(options, doc, id, raw) orelse
                return inlineChildren(doc, writer, id, options, depth + 1);
            try writer.writeAll("[[");
            try linkField(writer, target, "\\[]&|");
            const first = n.first_child;
            if (first == .none or first != n.last_child or doc.node(first).data != .text or
                !std.mem.eql(u8, doc.node(first).data.text, target))
            {
                var ancestor = n.parent;
                while (ancestor != .none and doc.node(ancestor).data != .table_cell)
                    ancestor = doc.node(ancestor).parent;
                try writer.writeAll(if (ancestor == .none) "|" else "\\|");
                try inlineChildren(doc, writer, id, options, depth + 1);
            }
            try writer.writeAll("]]");
        },
        .emphasis, .strong, .strikethrough => {
            const strong = n.data == .strong;
            var underscore = options.markdown.emphasis == .underscore;
            var parent = n.parent;
            while (n.data == .emphasis and parent != .none and doc.node(parent).data == .emphasis) {
                underscore = !underscore;
                parent = doc.node(parent).parent;
            }
            if (boundary.underscore) |use| underscore = use;
            const marker: []const u8 = if (n.data == .strikethrough)
                "~~"
            else if (underscore)
                (if (strong) "__" else "_")
            else
                (if (strong) "**" else "*");
            if (strong or n.data == .emphasis or !sameStyle(doc, n.prev, n.data))
                try writer.writeAll(marker);
            try inlineChildren(doc, writer, id, options, depth + 1);
            if (strong or n.data == .emphasis or !sameStyle(doc, n.next, n.data))
                try writer.writeAll(marker);
        },
        .link, .image => |link| {
            const dest = try hooks.resolve(options, doc, id, link.destination) orelse
                return inlineChildren(doc, writer, id, options, depth + 1);
            if (n.data == .image) try writer.writeByte('!');
            try writer.writeByte('[');
            try inlineChildren(doc, writer, id, options, depth + 1);
            try writer.writeAll("](");
            try writer.writeByte('<');
            try linkField(writer, dest, "\\<>&|");
            try writer.writeByte('>');
            if (link.title) |title| {
                try writer.writeAll(" \"");
                try linkField(writer, title, "\\\"&|");
                try writer.writeByte('"');
            }
            try writer.writeByte(')');
        },
        .html_inline => |raw| switch (options.unsupported_html) {
            .preserve => try writer.writeAll(raw),
            .reject => return error.UnsupportedHtml,
            .unwrap => if (options.retain_html) try writer.writeAll(raw),
            .drop => {},
        },
        .footnote_ref => |label| {
            try writer.writeAll("[^");
            try writer.writeAll(label);
            try writer.writeByte(']');
        },
        .math_block => |s| {
            try writer.writeAll("$$");
            try writer.writeAll(s);
            try writer.writeAll("$$");
        },
        .math => |s| {
            try writer.writeByte('$');
            try writer.writeAll(s);
            try writer.writeByte('$');
        },
        else => try inlineChildren(doc, writer, id, options, depth + 1),
    }
}

// Adjacent backtick fences coalesce into a longer delimiter. Emit the full
// run as one span, including backticks split across source node boundaries.
fn codeRun(doc: *const ast.Document, writer: *std.Io.Writer, first: ast.NodeId) !ast.NodeId {
    var end = first;
    var width: usize = 1;
    var ticks: usize = 0;
    var left: ?u8 = null;
    var right: ?u8 = null;
    var non_space = false;
    while (end != .none and doc.node(end).data == .code_span) : (end = doc.node(end).next) {
        for (doc.node(end).data.code_span) |c| {
            if (left == null) left = c;
            right = c;
            if (c != ' ') non_space = true;
            ticks = if (c == 96) ticks + 1 else 0;
            width = @max(width, ticks + 1);
        }
    }
    if (left == null) return end;
    const pad = left == 96 or right == 96 or (left == ' ' and right == ' ' and non_space);
    var parent = doc.node(first).parent;
    while (parent != .none and doc.node(parent).data != .table_cell)
        parent = doc.node(parent).parent;
    try writer.splatByteAll(96, width);
    if (pad) try writer.writeByte(' ');
    var part = first;
    while (part != end) : (part = doc.node(part).next) {
        const bytes = doc.node(part).data.code_span;
        if (parent == .none) try writer.writeAll(bytes) else try escaped(writer, bytes, "|");
    }
    if (pad) try writer.writeByte(' ');
    try writer.splatByteAll(96, width);
    return end;
}

fn headingAttributes(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
) !void {
    if (!options.extensions.attributes) return;
    const attrs = doc.attributes(id);
    if (attrs.id == null and attrs.classes.len == 0) return;
    if (doc.node(id).first_child != .none) try writer.writeByte(' ');
    try writer.writeByte('{');
    if (attrs.id) |name| try writer.print("#{s}", .{name});
    var classes = std.mem.tokenizeScalar(u8, attrs.classes, ' ');
    var space = attrs.id != null;
    while (classes.next()) |name| {
        if (space) try writer.writeByte(' ');
        try writer.print(".{s}", .{name});
        space = true;
    }
    try writer.writeByte('}');
}

fn inlineChildren(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
    depth: usize,
) anyerror!void {
    var child = doc.node(id).first_child;
    var previous: ?bool = null;
    while (child != .none) {
        const n = doc.node(child);
        if (n.data == .code_span) {
            previous = null;
            if (depth >= options.limits.max_depth) return error.DepthLimit;
            if (try hooks.render(options, .markdown, doc, child, writer)) {
                child = doc.node(child).next;
            } else child = try codeRun(doc, writer, child);
        } else {
            var boundary = Boundary{ .encode_first = previous orelse false };
            // Alternate delimiters across a run in one pass. Always start
            // with stars, which can open after a letter or digit.
            if (emphasis(n.data)) {
                if (previous) |underscore| {
                    boundary.underscore = !underscore;
                } else if (n.next != .none and emphasis(doc.node(n.next).data)) {
                    boundary.underscore = false;
                }
            }
            previous = boundary.underscore;
            try inlineNode(doc, writer, child, options, depth, boundary);
            child = n.next;
        }
    }
}

fn block(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
    depth: usize,
    alternate: bool,
) anyerror!void {
    if (depth >= options.limits.max_depth) return error.DepthLimit;
    if (try hooks.render(options, .markdown, doc, id, writer)) return;
    const n = doc.node(id);
    switch (n.data) {
        .custom => |c| {
            try escaped(writer, c.literal, "\\[]*_`~<>|&#!{}$=^");
            try blockChildren(doc, writer, id, options, depth + 1);
        },
        .abbreviation_definition => |d| try writer.print("*[{s}]: {s}", .{ d.name, d.title }),
        .front_matter => |raw| try writer.writeAll(raw),
        .alert => |alert| {
            try writer.print("> [!{s}] {s}", .{ alert.name, alert.title });
            if (n.first_child != .none) {
                try writer.writeAll("\n> ");
                var buf: [128]u8 = undefined;
                var quoted = Output.init(writer, &buf, std.math.maxInt(usize));
                quoted.prefix = "> ";
                try blockChildren(doc, &quoted.writer, id, options, depth + 1);
                try quoted.writer.flush();
            }
        },
        .container => |name| {
            try writer.print("::: {s}\n", .{name});
            try blockChildren(doc, writer, id, options, depth + 1);
            try writer.writeAll("\n:::");
        },
        .definition_list => {
            var child = n.first_child;
            while (child != .none) : (child = doc.node(child).next) {
                if (child != n.first_child) try writer.writeByte('\n');
                if (doc.node(child).data == .definition) try writer.writeAll(": ");
                if (doc.definitionHasBlocks(child)) {
                    var buf: [128]u8 = undefined;
                    var entry = Output.init(writer, &buf, std.math.maxInt(usize));
                    entry.prefix = "  ";
                    try blockChildren(doc, &entry.writer, child, options, depth + 2);
                    try entry.writer.flush();
                } else try inlineChildren(doc, writer, child, options, depth + 1);
            }
        },
        .paragraph => try inlineChildren(doc, writer, id, options, depth + 1),
        .heading => |level| {
            var multiline = false;
            var walk = doc.walkFrom(id);
            while (walk.next()) |event| {
                const data = doc.node(event.id).data;
                if (data == .soft_break or data == .hard_break) multiline = true;
            }
            if (level <= 2 and n.first_child != .none and (options.markdown.heading == .setext or
                multiline))
            {
                try inlineChildren(doc, writer, id, options, depth + 1);
                try headingAttributes(doc, writer, id, options);
                try writer.writeAll(if (level == 1) "\n===" else "\n---");
            } else {
                try writer.splatByteAll('#', @min(level, 6));
                const attrs = doc.attributes(id);
                if (n.first_child != .none or attrs.id != null or attrs.classes.len != 0)
                    try writer.writeByte(' ');
                try inlineChildren(doc, writer, id, options, depth + 1);
                try headingAttributes(doc, writer, id, options);
            }
        },
        .block_quote => {
            var buffer: [128]u8 = undefined;
            var quoted = Output.init(writer, &buffer, std.math.maxInt(usize));
            quoted.prefix = "> ";
            try writer.writeAll(if (n.first_child == .none) ">" else "> ");
            try blockChildren(doc, &quoted.writer, id, options, depth + 1);
            try quoted.writer.flush();
        },
        .list => |data| {
            var child = n.first_child;
            var number = data.start;
            while (child != .none) : (child = doc.node(child).next) {
                if (child != n.first_child) try writer.writeAll(if (data.tight) "\n" else "\n\n");
                var label: [16]u8 = undefined;
                const marker: []const u8 = if (data.ordered)
                    try std.fmt.bufPrint(
                        &label,
                        "{d}{c}",
                        .{ number, @as(u8, if (alternate) ')' else '.') },
                    )
                else switch (options.markdown.bullet) {
                    .dash => if (alternate) "+" else "-",
                    .plus => if (alternate) "-" else "+",
                    .asterisk => if (alternate) "+" else "*",
                };
                try writer.writeAll(marker);
                const item = doc.node(child);
                if (item.data != .list_item) return error.InvalidNode;
                if (data.ordered and options.extensions.attributes) {
                    if (item.data.list_item.value) |value|
                        try writer.print(" {{value={d}}}", .{value});
                }
                if (item.first_child != .none or item.data.list_item.checked != null)
                    try writer.writeByte(' ');
                if (item.data.list_item.checked) |checked|
                    try writer.writeAll(if (checked) "[x] " else "[ ] ");
                var buffer: [128]u8 = undefined;
                var indented = Output.init(writer, &buffer, std.math.maxInt(usize));
                indented.prefix = "                "[0 .. marker.len + 1];
                var part = item.first_child;
                while (part != .none) : (part = doc.node(part).next) {
                    if (part != item.first_child)
                        try indented.writer.writeAll(if (data.tight) "\n" else "\n\n");
                    try block(
                        doc,
                        &indented.writer,
                        part,
                        options,
                        depth + 1,
                        false,
                    );
                }
                try indented.writer.flush();
                // CommonMark allows at most nine digits. Only the first marker
                // controls numbering. Later markers must stay valid list syntax.
                if (data.ordered and number < 999_999_999) number += 1;
            }
        },
        .list_item => try blockChildren(doc, writer, id, options, depth + 1),
        .code_block => |code| {
            const marker: u8 = if (std.mem.findScalar(u8, code.info, 96) == null) 96 else '~';
            const width = fenceLength(code.literal, marker, 3);
            try writer.splatByteAll(marker, width);
            if (code.info.len > 0 and code.info[0] == marker) try writer.writeByte(' ');
            try escaped(writer, code.info, "\\&");
            try writer.writeByte('\n');
            try writer.writeAll(code.literal);
            if (code.literal.len > 0 and code.literal[code.literal.len - 1] != '\n')
                try writer.writeByte('\n');
            try writer.splatByteAll(marker, width);
        },
        .math_block => |s| {
            try writer.writeAll("$$\n");
            try writer.writeAll(s);
            try writer.writeByte('\n');
            try writer.writeAll("$$");
        },
        .thematic_break => {
            const item = n.parent != .none and doc.node(n.parent).data == .list_item;
            try writer.writeAll(if (item or options.extensions.front_matter) "___" else "---");
        },
        .html_block => |s| switch (options.unsupported_html) {
            .preserve => try writer.writeAll(s),
            .reject => return error.UnsupportedHtml,
            .unwrap => if (options.retain_html) try writer.writeAll(s),
            .drop => {},
        },
        .table => try table(doc, writer, id, options, depth),
        .footnote => |label| {
            try writer.print("[^{s}]: ", .{label});
            var buffer: [128]u8 = undefined;
            var body = Output.init(writer, &buffer, std.math.maxInt(usize));
            body.prefix = "  ";
            try blockChildren(doc, &body.writer, id, options, depth + 1);
            try body.writer.flush();
        },
        else => try blockChildren(doc, writer, id, options, depth + 1),
    }
}

fn blockChildren(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
    depth: usize,
) anyerror!void {
    var child = doc.node(id).first_child;
    var previous: ?bool = null;
    var alternate = false;
    var wrote_block = false;
    while (child != .none) : (child = doc.node(child).next) {
        const n = doc.node(child);
        const data = n.data;
        // Empty HTML placeholders have no Markdown representation.
        if (n.first_child == .none and (data == .list or data == .paragraph)) continue;
        if (data == .html_block and (options.unsupported_html == .drop or
            (options.unsupported_html == .unwrap and !options.retain_html))) continue;
        if (wrote_block) try writer.writeAll("\n\n");
        wrote_block = true;
        // Adjacent lists with identical markers would merge into one loose list.
        alternate = data == .list and previous == data.list.ordered and !alternate;
        previous = if (data == .list) data.list.ordered else null;
        try block(doc, writer, child, options, depth, alternate);
    }
}

fn table(
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    id: ast.NodeId,
    options: Options,
    depth: usize,
) anyerror!void {
    var row = doc.node(id).first_child;
    var index: usize = 0;
    while (row != .none) : (row = doc.node(row).next) {
        try writer.writeByte('|');
        var cell = doc.node(row).first_child;
        while (cell != .none) : (cell = doc.node(cell).next) {
            try writer.writeByte(' ');
            try inlineChildren(doc, writer, cell, options, depth + 1);
            try writer.writeAll(" |");
        }
        if (index == 0) {
            try writer.writeAll("\n|");
            cell = doc.node(row).first_child;
            while (cell != .none) : (cell = doc.node(cell).next) {
                if (doc.node(cell).data != .table_cell) return error.InvalidNode;
                try writer.writeAll(switch (doc.node(cell).data.table_cell) {
                    .left => ":---|",
                    .center => ":---:|",
                    .right => "---:|",
                    .none => "---|",
                });
            }
        }
        index += 1;
        if (doc.node(row).next != .none) try writer.writeByte('\n');
    }
}
