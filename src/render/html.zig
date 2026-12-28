//! Render the shared tree into HTML. Raw markup and custom render hooks
//! can emit bytes outside the built-in escaping and URL checks.

const std = @import("std");
const ast = @import("../ast/document.zig");
const hooks = @import("../hooks.zig");
const Options = ast.Options;

pub fn render(doc: *const ast.Document, writer: *std.Io.Writer, options: Options) !void {
    if (doc.source.len > options.limits.max_input_bytes) return error.InputLimit;
    var renderer = Renderer{
        .doc = doc,
        .writer = writer,
        .options = options,
        .anchors = try @import("anchors.zig").init(doc, options),
    };
    defer renderer.anchors.deinit();
    var child = doc.root.first_child;
    while (child != .none) : (child = doc.node(child).next) try renderer.block(child, 0);
}

const Renderer = struct {
    doc: *const ast.Document,
    writer: *std.Io.Writer,
    options: Options,
    depth: usize = 0,
    heading_number: usize = 0,
    anchors: @import("anchors.zig"),

    // Called only for allowed raw markup. GFM tag filtering escapes the opening
    // angle of selected tags and leaves attributes untouched. It cannot sanitize HTML.
    fn rawHtml(self: *Renderer, bytes: []const u8) !void {
        if (!self.options.extensions.tag_filter) return self.put(bytes);
        const tags = [_][]const u8{
            "title",
            "textarea",
            "style",
            "xmp",
            "iframe",
            "noembed",
            "noframes",
            "script",
            "plaintext",
        };
        var offset: usize = 0;
        for (bytes, 0..) |byte, i| {
            if (byte != '<') continue;
            var start = i + 1;
            if (start < bytes.len and bytes[start] == '/') start += 1;
            for (tags) |tag| {
                if (bytes.len - start <= tag.len) continue;
                if (!std.ascii.eqlIgnoreCase(bytes[start..][0..tag.len], tag)) continue;
                const tail = bytes[start + tag.len ..];
                if (tail[0] != '>' and !std.ascii.isWhitespace(tail[0]) and
                    !std.mem.startsWith(u8, tail, "/>")) continue;
                try self.put(bytes[offset..i]);
                try self.put("&lt;");
                offset = i + 1;
                break;
            }
        }
        try self.put(bytes[offset..]);
    }

    fn put(self: *Renderer, bytes: []const u8) !void {
        try self.writer.writeAll(bytes);
    }

    fn escaped(self: *Renderer, bytes: []const u8, attribute: bool) !void {
        var start: usize = 0;
        for (bytes, 0..) |byte, i| {
            const replacement: []const u8 = switch (byte) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => if (attribute) "&#39;" else continue,
                else => continue,
            };
            if (i > start) try self.put(bytes[start..i]);
            try self.put(replacement);
            start = i + 1;
        }
        if (start < bytes.len) try self.put(bytes[start..]);
    }

    fn urlAttribute(self: *Renderer, url: []const u8) !void {
        const hex = "0123456789ABCDEF";
        var start: usize = 0;
        for (url, 0..) |c, i| {
            switch (c) {
                'a'...'z',
                'A'...'Z',
                '0'...'9',
                '-',
                '.',
                '_',
                '~',
                ':',
                '/',
                '?',
                '#',
                '@',
                '!',
                '$',
                '(',
                ')',
                '*',
                '+',
                ',',
                ';',
                '=',
                '%',
                => continue,
                else => {},
            }
            if (i > start) try self.put(url[start..i]);
            switch (c) {
                '&' => try self.put("&amp;"),
                '\'' => try self.put("&#x27;"),
                else => try self.put(&.{ '%', hex[c >> 4], hex[c & 15] }),
            }
            start = i + 1;
        }
        if (start < url.len) try self.put(url[start..]);
    }

    fn childrenInline(self: *Renderer, id: ast.NodeId) anyerror!void {
        var child = self.doc.node(id).first_child;
        while (child != .none) : (child = self.doc.node(child).next) try self.renderInline(child);
    }

    fn renderInline(self: *Renderer, id: ast.NodeId) anyerror!void {
        if (self.depth >= self.options.limits.max_depth) return error.DepthLimit;
        self.depth += 1;
        defer self.depth -= 1;
        if (try hooks.render(self.options, .html, self.doc, id, self.writer)) return;
        const n = self.doc.node(id);
        switch (n.data) {
            .custom => |c| {
                try self.escaped(c.literal, false);
                try self.childrenInline(id);
            },
            .emoji => |item| try self.escaped(item.value, false),
            .citation => |key| {
                try self.put("<cite data-cite=\"");
                try self.escaped(key, true);
                try self.put("\">[");
                try self.escaped(key, false);
                try self.put("]</cite>");
            },
            .abbreviation => |title| {
                try self.put("<abbr title=\"");
                try self.escaped(title, true);
                try self.put("\">");
                try self.childrenInline(id);
                try self.put("</abbr>");
            },
            .text => |text| try self.escaped(text, false),
            .soft_break => try self.put("\n"),
            .hard_break => try self.put(if (self.options.html.xhtml) "<br />\n" else "<br>\n"),
            .code_span => |text| {
                try self.put("<code>");
                try self.escaped(text, false);
                try self.put("</code>");
            },
            .emphasis, .strong, .strikethrough, .highlight, .superscript, .subscript => {
                const tag = switch (n.data) {
                    .emphasis => "em",
                    .strong => "strong",
                    .highlight => "mark",
                    .subscript => "sub",
                    .superscript => "sup",
                    else => "del",
                };
                try self.writer.print("<{s}>", .{tag});
                try self.childrenInline(id);
                try self.writer.print("</{s}>", .{tag});
            },
            .wiki_link => |raw| {
                const target = try hooks.resolve(
                    self.options,
                    self.doc,
                    id,
                    raw,
                ) orelse return self.childrenInline(id);
                try self.put("<a class=\"wiki-link\" href=\"");
                try self.urlAttribute(target);
                try self.put("\">");
                try self.childrenInline(id);
                try self.put("</a>");
            },
            .link => |link| {
                const dest = try hooks.resolve(
                    self.options,
                    self.doc,
                    id,
                    link.destination,
                ) orelse return self.childrenInline(id);
                try self.put("<a href=\"");
                try self.urlAttribute(dest);
                try self.put("\"");
                if (link.title) |title| {
                    try self.put(" title=\"");
                    try self.escaped(title, true);
                    try self.put("\"");
                }
                try self.put(">");
                try self.childrenInline(id);
                try self.put("</a>");
            },
            .image => |link| {
                try self.put("<img src=\"");
                if (try hooks.resolve(
                    self.options,
                    self.doc,
                    id,
                    link.destination,
                )) |dest| try self.urlAttribute(dest);
                try self.put("\" alt=\"");
                try self.imageAlt(id);
                try self.put("\"");
                if (link.title) |title| {
                    try self.put(" title=\"");
                    try self.escaped(title, true);
                    try self.put("\"");
                }
                try self.put(if (self.options.html.xhtml) " />" else ">");
            },
            .html_inline => |raw| switch (self.options.html.raw_html) {
                .allow => try self.rawHtml(raw),
                .omit => {},
                .escape => try self.escaped(raw, false),
            },
            .footnote_ref => |label| {
                if (self.anchors.occurrence(label)) |number| {
                    try self.writer.print("<sup id=\"fnref-{d}-", .{number});
                    try self.escaped(label, true);
                    try self.put("\">");
                } else try self.put("<sup>");
                try self.put("<a href=\"#fn-");
                try self.escaped(label, true);
                try self.put("\">");
                try self.escaped(label, false);
                try self.put("</a></sup>");
            },
            .math_block => |text| {
                try self.put("<code class=\"language-math math-display\">");
                try self.escaped(text, false);
                try self.put("</code>");
            },
            .math => |text| {
                try self.put("<code class=\"language-math math-inline\">");
                try self.escaped(text, false);
                try self.put("</code>");
            },
            else => try self.childrenInline(id),
        }
    }

    fn imageAlt(self: *Renderer, id: ast.NodeId) anyerror!void {
        if (self.depth >= self.options.limits.max_depth) return error.DepthLimit;
        self.depth += 1;
        defer self.depth -= 1;
        var child = self.doc.node(id).first_child;
        while (child != .none) : (child = self.doc.node(child).next) {
            const n = self.doc.node(child);
            switch (n.data) {
                .text, .code_span => |text| try self.escaped(text, true),
                else => try self.imageAlt(child),
            }
        }
    }

    fn childrenBlock(self: *Renderer, id: ast.NodeId, depth: usize) anyerror!void {
        var child = self.doc.node(id).first_child;
        while (child != .none) : (child = self.doc.node(child).next) try self.block(child, depth);
    }

    fn block(self: *Renderer, id: ast.NodeId, depth: usize) anyerror!void {
        if (self.depth >= self.options.limits.max_depth) return error.DepthLimit;
        self.depth += 1;
        defer self.depth -= 1;
        if (try hooks.render(self.options, .html, self.doc, id, self.writer)) return;
        const n = self.doc.node(id);
        switch (n.data) {
            .custom => |c| {
                try self.escaped(c.literal, false);
                try self.childrenBlock(id, depth + 1);
                try self.put("\n");
            },
            .front_matter => {},
            .alert => |alert| {
                try self.put("<div class=\"");
                try self.escaped(alert.name, true);
                try self.put("\">\n<p class=\"alert-title\">");
                try self.escaped(alert.title, false);
                try self.put("</p>\n");
                try self.childrenBlock(id, depth + 1);
                try self.put("</div>\n");
            },
            .container => |name| {
                try self.put("<div class=\"");
                try self.escaped(name, true);
                try self.put("\">\n");
                try self.childrenBlock(id, depth + 1);
                try self.put("</div>\n");
            },
            .definition_list => {
                try self.put("<dl>\n");
                try self.childrenBlock(id, depth + 1);
                try self.put("</dl>\n");
            },
            .term, .definition => {
                const tag = if (n.data == .term) "dt" else "dd";
                try self.writer.print("<{s}>", .{tag});
                if (self.doc.definitionHasBlocks(id)) {
                    try self.put("\n");
                    try self.childrenBlock(id, depth + 1);
                } else try self.childrenInline(id);
                try self.writer.print("</{s}>\n", .{tag});
            },
            .paragraph => {
                try self.put("<p>");
                try self.childrenInline(id);
                try self.put("</p>\n");
            },
            .heading => |level| {
                const tag = [_]u8{ 'h', @as(u8, '0') + @min(level, 6) };
                try self.put("<");
                try self.writer.writeAll(&tag);
                // The TOC counts every heading, including those with explicit
                // IDs. Keep the fallback numbers aligned across both renders.
                self.heading_number += 1;
                const attrs = self.doc.attributes(id);
                if (try self.anchors.heading(
                    self.options,
                    self.doc,
                    id,
                    self.heading_number,
                )) |name| {
                    try self.put(" id=\"");
                    try self.escaped(name, true);
                    try self.put("\"");
                } else if (self.options.html.heading_ids) {
                    try self.writer.print(" id=\"heading-{d}\"", .{self.heading_number});
                }
                if (attrs.classes.len > 0) {
                    try self.put(" class=\"");
                    try self.escaped(attrs.classes, true);
                    try self.put("\"");
                }
                try self.put(">");
                try self.childrenInline(id);
                try self.put("</");
                try self.writer.writeAll(&tag);
                try self.put(">\n");
            },
            .block_quote => {
                try self.put("<blockquote>\n");
                try self.childrenBlock(id, depth + 1);
                try self.put("</blockquote>\n");
            },
            .list => |list_data| try self.list(id, list_data, depth),
            .list_item => |item| {
                if (item.value) |value| {
                    try self.writer.print("<li value=\"{d}\">", .{value});
                } else try self.put("<li>");
                try self.childrenBlock(id, depth + 1);
                try self.put("</li>\n");
            },
            .code_block => |code| {
                try self.put("<pre><code");
                const info = std.mem.trim(u8, code.info, " \t\r\n");
                const language = std.mem.sliceTo(info, ' ');
                if (language.len != 0) {
                    try self.put(" class=\"language-");
                    try self.escaped(language, true);
                    try self.put("\"");
                }
                try self.put(">");
                try self.escaped(code.literal, false);
                try self.put("</code></pre>\n");
            },
            .math_block => |text| {
                try self.put("<pre><code class=\"language-math math-display\">");
                try self.escaped(text, false);
                try self.put("</code></pre>\n");
            },
            .thematic_break => try self.put(if (self.options.html.xhtml) "<hr />\n" else "<hr>\n"),
            .html_block => |raw| switch (self.options.html.raw_html) {
                .allow => {
                    try self.rawHtml(raw);
                    if (raw.len != 0 and raw[raw.len - 1] != '\n') try self.put("\n");
                },
                .omit => {},
                .escape => {
                    try self.put("<p>");
                    try self.escaped(raw, false);
                    try self.put("</p>\n");
                },
            },
            .table => try self.table(id),
            .footnote => |label| {
                try self.put("<div class=\"footnote\" id=\"fn-");
                try self.escaped(label, true);
                try self.put("\">\n");
                try self.childrenBlock(id, depth + 1);
                for (0..self.anchors.references(id, label)) |i| {
                    try self.writer.print(
                        "<a class=\"footnote-backref\" href=\"#fnref-{d}-",
                        .{i + 1},
                    );
                    try self.escaped(label, true);
                    try self.writer.print(
                        "\" aria-label=\"Back to reference {d}\">↩</a>\n",
                        .{i + 1},
                    );
                }
                try self.put("</div>\n");
            },
            else => try self.childrenBlock(id, depth + 1),
        }
    }

    fn list(self: *Renderer, id: ast.NodeId, data: ast.List, depth: usize) anyerror!void {
        if (data.ordered) {
            try self.writer.print("<ol", .{});
            if (data.start != 1) try self.writer.print(" start=\"{d}\"", .{data.start});
            try self.put(">\n");
        } else try self.put("<ul>\n");
        var child = self.doc.node(id).first_child;
        while (child != .none) : (child = self.doc.node(child).next) {
            const item = self.doc.node(child);
            if (item.data != .list_item) continue;
            if (item.data.list_item.value) |value| {
                try self.writer.print("<li value=\"{d}\">", .{value});
            } else try self.put("<li>");
            if (item.data.list_item.checked) |checked| {
                try self.put("<input ");
                if (checked) try self.put("checked=\"\" ");
                try self.put("disabled=\"\" type=\"checkbox\"");
                try self.put(if (self.options.html.xhtml) " /> " else "> ");
            }

            var block_id = item.first_child;
            var line_start = false;
            while (block_id != .none) : (block_id = self.doc.node(block_id).next) {
                const block_data = self.doc.node(block_id).data;
                if (block_data == .paragraph and data.tight) {
                    try self.childrenInline(block_id);
                    line_start = false;
                } else {
                    if (!line_start) try self.put("\n");
                    try self.block(block_id, depth + 1);
                    line_start = true;
                }
            }
            try self.put("</li>\n");
        }
        try self.put(if (data.ordered) "</ol>\n" else "</ul>\n");
    }

    fn table(self: *Renderer, id: ast.NodeId) anyerror!void {
        try self.put("<table>\n");
        var row = self.doc.node(id).first_child;
        var index: usize = 0;
        while (row != .none) : (row = self.doc.node(row).next) {
            const header = index == 0;
            if (header) try self.put("<thead>\n");
            if (index == 1) try self.put("<tbody>\n");
            try self.put("<tr>\n");
            var cell = self.doc.node(row).first_child;
            while (cell != .none) : (cell = self.doc.node(cell).next) {
                const tag = if (header) "th" else "td";
                const cell_data = self.doc.node(cell).data;
                if (cell_data != .table_cell) return error.InvalidNode;
                const alignment = cell_data.table_cell;
                try self.writer.print("<{s}", .{tag});
                if (alignment != .none) {
                    try self.writer.print(" align=\"{s}\"", .{@tagName(alignment)});
                }
                try self.put(">");
                try self.childrenInline(cell);
                try self.writer.print("</{s}>\n", .{tag});
            }
            try self.put("</tr>\n");
            if (header) try self.put("</thead>\n");
            index += 1;
        }
        if (index > 1) try self.put("</tbody>\n");
        try self.put("</table>\n");
    }
};
