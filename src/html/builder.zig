//! Build a bounded tree from source tokens. Full documents enable insertion
//! modes and recovery. The semantic fragment path skips document wrappers.

const std = @import("std");
const ast = @import("../ast/document.zig");
const lex = @import("lex.zig");
const html = @import("tree.zig");
const decodeReference = @import("decode.zig").decodeReference;
const scanner = @import("scanner.zig");
const Tokenizer = scanner.Tokenizer;
const TagToken = scanner.TagToken;
const Tree = html.Tree;
const Tag = html.Tag;
const Element = html.Element;
const isSpace = html.isSpace;
const Attribute = html.Attribute;
const TextMode = html.TextMode;
const Context = html.Context;
const Namespace = html.Namespace;
const none = html.none;
const Node = html.Node;

// Only open elements need their original tag spelling and last child.
// Keep these on the depth-bounded stack, including a frame for the root.
const Frame = struct {
    index: usize,
    name: []const u8,
    last: usize = none,
    previous: usize = none,
    deferred_formatting: usize = none,
    explicit_end: ?usize = null,
    html_encoding: bool = false,
    template_mode: ?enum { initial, body, table, section, row, columns } = null,
};

const Builder = struct {
    doc: *ast.Document,
    allocator: std.mem.Allocator,
    tree: Tree = .{},
    stack: std.ArrayList(Frame),
    tokenizer: Tokenizer,
    document: bool = false,
    context: ?Context = null,
    has_doctype: bool = false,
    recovery: ?*lex.Report = null,
    checked_doctype: bool = false,
    current_token: ?ast.Span = null,

    frameset_ok: bool = true,
    form: usize = none,
    quirks: bool = true,
    frameset: bool = false,
    templates: usize = 0,
    saved_head: ?Frame = null,
    after_body: bool = false,
    after_html: bool = false,
    html_attrs: std.ArrayList(Attribute) = .empty,
    body_attrs: std.ArrayList(Attribute) = .empty,
    phase: enum { initial, before_head, in_head, after_head, body } = .initial,
    foster: ?usize = null,
    pending: [ast.depth_ceiling]usize = undefined,
    pending_len: usize = 0,

    fn issue(self: *Builder, at: usize, code: []const u8) !void {
        if (self.recovery) |r| {
            try r.add(at, code);
            if (self.current_token) |span| {
                if (span.start == at) r.list.items[r.list.items.len - 1].end_offset = span.end;
            }
        }
    }

    fn textIssue(self: *Builder, at: usize, end: usize, code: []const u8) !void {
        if (self.recovery) |r| {
            try r.add(at, code);
            r.list.items[r.list.items.len - 1].end_offset = end;
        }
    }

    fn requireDoctype(self: *Builder, at: usize) !void {
        if (self.checked_doctype or self.context != null or self.has_doctype) return;
        self.checked_doctype = true;
        try self.issue(at, "missing-doctype");
    }

    fn openAtEnd(self: *const Builder) bool {
        for (self.stack.items[1..]) |f| {
            if (f.template_mode != null) break;
            const n = self.tree.nodes.items[f.index];
            if (n.kindTag() == .template and n.namespace == .html) break;
            if (n.namespace != .html or !n.kindTag().optionalEnd() or n.kindTag() == .plaintext)
                return true;
        }
        return false;
    }

    // A fostered element can remain on top of the stack while the insertion
    // mode still belongs to the table below it. Fragments also have a context.
    fn tableMode(self: *const Builder) bool {
        var i = self.stack.items.len;
        while (i > 1) {
            i -= 1;
            const frame = self.stack.items[i];
            if (frame.template_mode) |mode|
                return mode == .table or mode == .section or mode == .row;
            const node = self.tree.nodes.items[frame.index];
            // At integration points the HTML insertion mode still applies
            // to characters even with foreign elements on the stack.
            if (node.namespace != .html) {
                if (i + 1 == self.stack.items.len and self.childNamespace() != .html)
                    return false;
                continue;
            }
            switch (node.kindTag()) {
                .table, .thead, .tbody, .tfoot, .tr => return true,
                .td, .th, .caption, .colgroup => return false,
                else => {},
            }
        }
        return switch (self.contextTag()) {
            .table, .thead, .tbody, .tfoot, .tr => true,
            else => false,
        };
    }

    // Report a forced close only if implied end tags leave a descendant
    // open. Stay inside the same scope as the corresponding recovery step.
    fn checkImpliedClose(self: *Builder, tag: Tag, at: usize) !void {
        var pos = self.stack.items.len;
        var unclosed = false;
        while (pos > 1) {
            pos -= 1;
            const frame = self.stack.items[pos];
            if (frame.template_mode != null) break;
            const node = self.tree.nodes.items[frame.index];
            const name = node.kindTag();
            if (node.namespace != .html) {
                if (!tablePart(tag)) break;
                unclosed = true;
                continue;
            }
            if (name == .table or name == .object or name == .marquee or name == .applet) break;
            if (tablePart(tag)) {
                if (name == .td or name == .th or name == .caption) {
                    if (unclosed) try self.issue(at, "unexpected-cell-end-tag");
                    break;
                }
            } else {
                if (name == .button or name == .td or name == .th) break;
                if (tag == .li and (name == .ol or name == .ul or name == .menu)) break;
                if (name == .p or (tag == .li and name == .li) or
                    ((tag == .dd or tag == .dt) and (name == .dd or name == .dt)))
                {
                    if (unclosed) {
                        try self.issue(at, "misnested-implied-end-tag");
                        break;
                    }
                    if (name == .p and (tag == .li or tag == .dt or tag == .dd)) continue;
                    break;
                }
            }
            if (!name.optionalEnd()) unclosed = true;
        }
    }

    fn checkStart(self: *Builder, token: TagToken) !void {
        const at = token.span.start;
        const tag = token.element.tag;
        if (self.after_body and tag != .html and !self.frameset)
            try self.issue(at, "start-tag-after-body");
        if (self.childNamespace() != .html) return;
        if (tag == .table and self.contextTag() == .table and self.stack.items.len == 1) return;
        if (tag == .image) try self.issue(at, "image-in-html");
        if (tablePart(tag) or (tag.isBlock() and tag != .body and tag != .html and
            !(tag == .table and self.quirks and self.context == null)))
            try self.checkImpliedClose(tag, at);
        if (tag == .frameset and self.phase == .body and self.frameset_ok and
            !self.frameset and self.context == null and self.templates == 0)
            try self.issue(at, "frameset-replacing-body");
        if (self.inHeadNoscript() and tag != .noscript and tag != .head) switch (tag) {
            .html, .basefont, .bgsound, .link, .meta, .noframes, .style => {},
            else => try self.issue(at, "unexpected-start-tag-in-noscript"),
        };
        if (tag == .rp or tag == .rt or tag == .rb or tag == .rtc) {
            var matched = false;
            for (self.stack.items[1..]) |frame| {
                const ancestor = self.tree.nodes.items[frame.index].kindTag();
                if (ancestor == .ruby)
                    matched = true
                else if (matched and !ancestor.optionalEnd()) {
                    try self.issue(at, "misnested-ruby");
                    break;
                }
            }
        }
        if (tag.headingLevel() != null and self.topTag().headingLevel() != null)
            try self.issue(at, "nested-heading");
        if (tag == .button or tag == .a or tag == .nobr) {
            if (tag == .a) {
                for (self.pending[0..self.pending_len]) |id| {
                    if (self.tree.nodes.items[id].kindTag() == .a) {
                        try self.issue(at, "nested-interactive-element");
                        break;
                    }
                }
            }
            var beyond_table = false;
            var i = self.stack.items.len;
            while (i > 1) {
                i -= 1;
                const f = self.stack.items[i];
                const ancestor = self.tree.nodes.items[f.index].kindTag();
                if (ancestor == .table and tag == .a) {
                    beyond_table = true;
                    continue;
                }
                if (ancestor == .table or ancestor == .td or ancestor == .th or
                    ancestor == .caption or f.template_mode != null or
                    ancestor == .marquee or ancestor == .applet or ancestor == .object) break;
                if (ancestor == tag) {
                    try self.issue(at, "nested-interactive-element");
                    if (beyond_table) {
                        try self.issue(at, "formatting-element-not-in-scope");
                        break;
                    }
                    // Block descendants are reported by the adoption agency loop.
                    if (tag != .button and i + 1 < self.stack.items.len) {
                        for (self.stack.items[i + 1 ..]) |inner| {
                            const name = self.tree.nodes.items[inner.index].kindTag();
                            if (name.isBlock() or name == .button) break;
                        } else try self.issue(at, "misnested-formatting");
                    }
                    break;
                }
            }
        }
        if (self.phase == .after_head and self.templates == 0) switch (tag) {
            .base,
            .basefont,
            .bgsound,
            .link,
            .meta,
            .noframes,
            .script,
            .style,
            .title,
            .template,
            => try self.issue(
                at,
                "head-element-after-head",
            ),
            else => {},
        };
        if (self.tableMode() or (self.topTag() == .colgroup and
            tag != .html and self.tablePosition() != null))
        {
            const hidden = tag == .input and
                std.ascii.eqlIgnoreCase(self.tree.attr(token.element, "type") orelse "", "hidden");
            if (hidden or tag == .form or tag == .table)
                try self.issue(at, "unexpected-start-tag-in-table")
            else if (!tablePart(tag) and tag != .style and tag != .script and tag != .template)
                try self.issue(at, "foster-parenting-start-tag");
        }
    }

    fn sameFormatting(self: *const Builder, left: Element, right: Element) bool {
        if (left.tag != right.tag) return false;
        const attrs = self.tree.attrs.items;
        const a = attrs[left.attrs_start..left.attrs_end];
        const b = attrs[right.attrs_start..right.attrs_end];
        if (a.len != b.len) return false;
        if (a.ptr == b.ptr) return true;
        for (a, b) |x, y| {
            if (!std.ascii.eqlIgnoreCase(x.name, y.name) or !std.mem.eql(u8, x.value, y.value))
                return false;
        }
        return true;
    }

    // Save formatting across an implicit close. Delay reconstruction until
    // phrasing content follows so a block boundary alone emits no empty tags.
    fn rememberFormatting(self: *Builder, start: usize) void {
        for (self.stack.items[start..]) |frame| {
            const node = self.tree.nodes.items[frame.index];
            if (node.namespace != .html or !formatting(node.kindTag())) continue;
            // The active list keeps the three most recent matching entries.
            var count: usize = 0;
            var first: usize = 0;
            for (self.pending[0..self.pending_len], 0..) |id, i| {
                const prev = self.tree.nodes.items[id].kind.element;
                if (!self.sameFormatting(node.kind.element, prev)) continue;
                if (count == 0) first = i;
                count += 1;
            }
            if (count >= 3) self.removePending(first);
            if (self.pending_len == self.pending.len) break;
            self.pending[self.pending_len] = frame.index;
            self.pending_len += 1;
        }
    }

    fn reconstruct(self: *Builder, at: usize) !void {
        for (self.pending[0..self.pending_len]) |id| {
            const el = self.tree.nodes.items[id].kind.element;
            if (self.document) self.foster = self.tablePosition();
            try self.openImplicit(el.tag, at);
            const index = self.stack.getLast().index;
            self.tree.nodes.items[index].kind = .{ .element = el };
        }
        self.pending_len = 0;
    }

    fn removePending(self: *Builder, index: usize) void {
        const rest = self.pending[index + 1 .. self.pending_len];
        self.pending_len -= 1;
        std.mem.copyForwards(usize, self.pending[index..self.pending_len], rest);
    }

    fn forgetFormatting(self: *Builder, tag: Tag) void {
        var i = self.pending_len;
        while (i > 0) {
            i -= 1;
            if (self.tree.nodes.items[self.pending[i]].kindTag() != tag) continue;
            self.removePending(i);
            return;
        }
    }

    fn openImplicit(self: *Builder, tag: Tag, at: usize) !void {
        if (self.stack.items.len > @min(self.doc.options.limits.max_depth, ast.depth_ceiling))
            return error.DepthLimit;
        const previous = self.stack.getLast().last;
        const id = try self.append(.{
            .kind = .{ .element = .{
                .tag = tag,
                .leading_newline = false,
                .attrs_start = 0,
                .attrs_end = 0,
            } },
            .span = .{ .start = at, .end = at },
            .implied = true,
        });
        self.stack.appendAssumeCapacity(.{
            .index = id,
            .name = @tagName(tag),
            .previous = previous,
        });
    }

    // A document needs the three structural elements even at EOF. Fragment
    // consumers keep the original root, without invented document wrappers.
    fn structure(self: *Builder, tag: Tag, at: usize) !bool {
        if (!self.document) return true;
        if (self.templates != 0) return tag != .html and tag != .head and tag != .body;
        if (self.context != null and self.phase == .body)
            return tag != .html and tag != .head and tag != .body and tag != .frameset;
        if (self.phase == .initial) {
            self.phase = .before_head;
            if (tag == .html) return true;
            try self.openImplicit(.html, at);
        }
        if (tag == .html) return false;
        if (self.phase == .before_head) {
            self.phase = .in_head;
            if (tag == .head) return true;
            try self.openImplicit(.head, at);
        }
        if (tag == .head) return false;
        if (self.phase == .in_head) {
            if (self.topTag() != .head) return true;
            switch (tag) {
                .basefont, .bgsound, .noframes => return true,
                .base, .link, .meta, .title, .style, .script, .template, .noscript => return true,
                else => {},
            }
            self.closeTop(at);
            self.phase = .after_head;
        }
        if (self.phase == .after_head) {
            self.phase = .body;
            if (tag == .body or tag == .frameset) return true;
            try self.openImplicit(.body, at);
        }
        return tag != .body;
    }

    fn tablePosition(self: *const Builder) ?usize {
        switch (self.topTag()) {
            .table, .tbody, .tfoot, .thead, .tr, .colgroup => {},
            else => return null,
        }
        var pos = self.stack.items.len;
        while (pos > 1) {
            pos -= 1;
            const frame = self.stack.items[pos];
            const node = self.tree.nodes.items[frame.index];
            if (node.namespace != .html) return null;
            if (frame.template_mode != null) return pos;
            if (node.kindTag() == .table) return pos;
        }
        return null;
    }

    fn append(self: *Builder, node: Node) !usize {
        try self.doc.charge(1);
        if (self.tree.nodes.items.len >= self.doc.options.limits.max_nodes) return error.NodeLimit;
        const max_depth = @min(ast.depth_ceiling, self.doc.options.limits.max_depth);
        if (self.document and self.stack.items.len > max_depth) return error.DepthLimit;
        const index = self.tree.nodes.items.len;
        try self.tree.nodes.append(self.allocator, node);
        if (self.foster) |pos| {
            if (self.stack.items[pos].template_mode != null) {
                self.linkChild(pos, index);
                self.foster = null;
                return index;
            }
            // Source ranges overlap after foster parenting. Do not preserve
            // an enclosing raw slice a second time during semantic conversion.
            self.tree.nodes.items[self.stack.items[pos].index].unsafe_slice = true;
            // Insert before the nearest open table without walking its siblings.
            const table = &self.stack.items[pos];
            const owner = self.stack.items[pos - 1].index;
            if (table.previous == none) {
                self.tree.nodes.items[owner].first = index;
            } else {
                self.tree.nodes.items[table.previous].next = index;
            }
            self.tree.nodes.items[index].next = table.index;
            table.previous = index;
            self.foster = null;
        } else if (self.stack.items.len != 0) {
            self.linkChild(self.stack.items.len - 1, index);
        }
        return index;
    }

    fn linkChild(self: *Builder, pos: usize, index: usize) void {
        const parent = &self.stack.items[pos];
        if (parent.last == none) {
            self.tree.nodes.items[parent.index].first = index;
        } else {
            self.tree.nodes.items[parent.last].next = index;
        }
        parent.last = index;
    }

    fn appendComment(self: *Builder, node: Node) !void {
        // Trailing comments belong to the html element after </body>, and
        // to the document after </html>. Keep the stack for trailing text.
        const frames = self.stack.items;
        defer self.stack.items = frames;
        if (self.document and frames.len > 1) {
            if (self.after_html) {
                self.stack.items = frames[0..1];
            } else if (self.after_body) {
                self.stack.items = frames[0..2];
            }
        }
        _ = try self.append(node);
    }

    // In table text mode each decoded character has its own recovery
    // location. A CRLF pair or a character reference has one source range.
    fn tableCharacters(self: *Builder, span: ast.Span, mode: TextMode) !void {
        var cursor = span.start;
        while (cursor < span.end) {
            const bytes = self.doc.source[cursor..span.end];
            var buf: [4]u8 = undefined;
            const entity = if (mode == .normal and bytes[0] == '&')
                decodeReference(bytes, &buf, false)
            else
                null;
            const width = if (entity) |v| v.len else if (std.mem.startsWith(u8, bytes, "\r\n"))
                2
            else
                lex.width(bytes);
            if (bytes[0] != 0 or mode == .literal) {
                // A named reference may expand to two character tokens.
                const count = if (entity) |v|
                    std.unicode.utf8CountCodepoints(v.bytes) catch 1
                else
                    1;
                for (0..count) |_|
                    try self.textIssue(cursor, cursor + width, "non-space-character-in-table");
            }
            cursor += width;
        }
    }

    fn appendText(self: *Builder, span: ast.Span, mode: TextMode) !void {
        if (span.start == span.end) return;
        var range = span;
        if (self.recovery != null and mode == .literal and self.topTag() == .plaintext and
            self.tableMode()) try self.tableCharacters(span, mode);
        if (self.document and mode == .normal) {
            const blank = self.whitespace(span);
            if (blank and self.recovery != null and self.textMode(self.topTag()) == null and
                self.topTag() != .colgroup and self.stack.items.len > 1 and
                self.stack.getLast().template_mode == null and
                self.tablePosition() == null and self.tableMode())
                try self.tableCharacters(span, mode);
            if (!blank and self.recovery != null) {
                var at = span.start;
                while (at < span.end and isSpace(self.doc.source[at])) at += 1;
                if (!self.checked_doctype and self.context == null and !self.has_doctype) {
                    // The first character token ends at a reference or NUL.
                    const bytes = self.doc.source[at..span.end];
                    var buf: [4]u8 = undefined;
                    const end = switch (bytes[0]) {
                        0 => at + 1,
                        '&' => if (decodeReference(bytes, &buf, false)) |ref|
                            at + ref.len
                        else
                            at + 1,
                        else => at + (std.mem.findAny(u8, bytes, "&\x00") orelse bytes.len),
                    };
                    self.checked_doctype = true;
                    try self.textIssue(at, end, "missing-doctype");
                }
                if (self.after_body and !self.frameset) {
                    try self.textIssue(at, span.end, "text-after-body");
                }
                if (self.inHeadNoscript()) {
                    try self.textIssue(at, span.end, "unexpected-text-in-noscript");
                }
                if (self.textMode(self.topTag()) == null) {
                    if (self.tableMode()) {
                        try self.tableCharacters(span, mode);
                    } else if (self.topTag() == .colgroup and self.tablePosition() != null) {
                        try self.tableCharacters(.{ .start = at, .end = span.end }, mode);
                    } else if (self.stack.getLast().template_mode == .columns or
                        (self.contextTag() == .colgroup and self.stack.items.len == 1))
                    {
                        var offset = at;
                        while (offset < span.end) {
                            const width = lex.width(self.doc.source[offset..span.end]);
                            if (!isSpace(self.doc.source[offset]))
                                try self.textIssue(
                                    offset,
                                    offset + width,
                                    "unexpected-text-in-column-group",
                                );
                            offset += width;
                        }
                    }
                }
                if (self.frameset) {
                    for (self.doc.source[at..span.end], at..) |c, i| {
                        if (!isSpace(c) and c & 0xc0 != 0x80)
                            try self.textIssue(
                                i,
                                i + lex.width(self.doc.source[i..span.end]),
                                "unexpected-text-in-frameset",
                            );
                    }
                }
                const foreign = self.childNamespace() != .html;
                if (foreign or
                    (self.textMode(self.topTag()) == null and self.contextTag().textMode() == null))
                {
                    const code = if (foreign) "null-in-foreign-content" else "null-in-html";
                    for (self.doc.source[at..span.end], at..) |c, i| {
                        if (c == 0) try self.textIssue(i, i + 1, code);
                    }
                }
            }
            if (self.contextTag() == .colgroup and self.stack.items.len == 1 and
                !blank) return;
            if (!blank) {
                self.after_body = false;
                self.after_html = false;
            }
            if (self.stack.getLast().template_mode == .columns and !blank) return;
            if (self.frameset_ok and !blank and self.topTag().textMode() == null) {
                for (self.doc.source[span.start..span.end]) |c| {
                    if (c != 0 and !isSpace(c)) {
                        self.frameset_ok = false;
                        break;
                    }
                }
            }
            if (self.inHeadNoscript() and !blank) self.closeTop(span.start);
        }
        if (self.document and self.templates == 0 and self.phase != .body and mode == .normal and
            self.topTag().textMode() == null)
        {
            if (self.phase == .in_head and self.topTag() == .head or self.phase == .after_head) {
                while (range.start < span.end and isSpace(self.doc.source[range.start]))
                    range.start += 1;
                if (range.start != span.start) {
                    _ = try self.append(.{
                        .kind = .{ .text = mode },
                        .span = .{ .start = span.start, .end = range.start },
                    });
                    if (range.start == span.end) return;
                }
            } else if (self.phase != .in_head) {
                while (range.start < span.end and isSpace(self.doc.source[range.start]))
                    range.start += 1;
                if (range.start == span.end) return;
            }
            if (self.topTag() != .head or !self.whitespace(range))
                _ = try self.structure(.unknown, range.start);
        } else try self.maybeCloseHead(span);
        if (self.tablePosition()) |pos| {
            if (!self.whitespace(range)) {
                if (self.topTag() == .colgroup) {
                    const start = range.start;
                    while (range.start < range.end and isSpace(self.doc.source[range.start]))
                        range.start += 1;
                    if (range.start != start)
                        _ = try self.append(.{
                            .kind = .{ .text = mode },
                            .span = .{ .start = start, .end = range.start },
                        });
                    self.closeTop(range.start);
                }
                self.foster = pos;
            }
        }
        if (self.foster) |table_pos| {
            const table = &self.stack.items[table_pos];
            if (table.deferred_formatting != none and self.pending_len < self.pending.len) {
                self.pending[self.pending_len] = table.deferred_formatting;
                self.pending_len += 1;
                table.deferred_formatting = none;
            }
        }
        if (self.pending_len != 0 and (self.tablePosition() == null or self.foster != null) and
            (mode == .normal or self.topTag() == .plaintext))
            try self.reconstruct(range.start);
        const ignore = self.document and mode == .normal and self.childNamespace() == .html and
            self.topTag().textMode() == null and self.contextTag().textMode() == null;
        _ = try self.append(.{
            .kind = .{ .text = mode },
            .span = range,
            .ignore_nulls = ignore,
            .spaces_only = self.frameset and mode == .normal,
        });
    }

    fn whitespace(self: *Builder, span: ast.Span) bool {
        var pos = span.start;
        while (pos < span.end) {
            const rest = self.doc.source[pos..span.end];
            if (isSpace(rest[0])) {
                pos += 1;
                continue;
            }
            if (rest[0] != '&' or self.textMode(self.topTag()) != null) return false;
            var buf: [4]u8 = undefined;
            const ref = decodeReference(rest, &buf, false) orelse return false;
            for (ref.bytes) |byte| if (!isSpace(byte)) return false;
            pos += ref.len;
        }
        return true;
    }

    fn maybeCloseHead(self: *Builder, span: ast.Span) !void {
        if (self.topTag() != .head) return;
        for (self.doc.source[span.start..span.end]) |byte| {
            if (!isSpace(byte)) {
                self.closeTop(span.start);
                return;
            }
        }
    }

    fn topTag(self: *const Builder) Tag {
        return self.tree.nodes.items[self.stack.getLast().index].kindTag();
    }

    fn closeTop(self: *Builder, end: usize) void {
        const frame = self.stack.pop().?;
        const node = frame.index;
        if (self.document and self.tree.nodes.items[node].kindTag() == .head and
            self.tree.nodes.items[node].namespace == .html and self.templates == 0)
            self.saved_head = frame;
        if (frame.template_mode != null) {
            self.templates -= 1;
            self.pending_len = 0;
        }
        self.tree.nodes.items[node].span.end = frame.explicit_end orelse end;
        if (self.tree.nodes.items[node].unsafe_slice) {
            self.tree.nodes.items[self.stack.getLast().index].unsafe_slice = true;
        }
    }

    fn closeThrough(self: *Builder, position: usize, end: usize) void {
        while (self.stack.items.len > position) self.closeTop(end);
    }

    fn closeInScope(self: *Builder, tags: []const Tag, boundaries: []const Tag, end: usize) void {
        var index = self.stack.items.len;
        while (index > 1) {
            index -= 1;
            if (self.stack.items[index].template_mode != null) return;
            const node = self.tree.nodes.items[self.stack.items[index].index];
            if (node.namespace != .html) {
                if (std.mem.indexOfScalar(Tag, tags, .p) != null) return;
                continue;
            }
            const tag = node.kindTag();
            if (std.mem.indexOfScalar(Tag, tags, tag) != null) {
                if ((tag == .p or tag == .dt or tag == .dd or tag == .li or
                    (self.document and tag == .table)) and
                    index + 1 < self.stack.items.len)
                    self.rememberFormatting(index + 1);
                self.closeThrough(index, end);
                return;
            }
            if (std.mem.indexOfScalar(Tag, boundaries, tag) != null or
                tag == .object or tag == .marquee or tag == .applet) return;
        }
    }

    fn impliedEnds(self: *Builder, tag: Tag, start: usize) void {
        if (self.topTag() == .head) switch (tag) {
            .basefont, .bgsound, .noframes => {},
            .base, .link, .meta, .title, .style, .script, .template, .noscript => {},
            else => self.closeTop(start),
        };
        const quirks_table = tag == .table and self.document and self.quirks and
            self.context == null;
        if (tag.isBlock() and !quirks_table) self.closeInScope(
            &.{.p},
            &.{ .button, .table, .td, .th },
            start,
        );
        switch (tag) {
            .rb, .rtc => {
                self.closeInScope(&.{ .rt, .rp, .rb }, &.{.ruby}, start);
                if (self.topTag() == .rtc) self.closeTop(start);
            },
            .rt, .rp => self.closeInScope(&.{ .rb, .rt, .rp, .p }, &.{ .rtc, .ruby }, start),
            .li => self.closeInScope(&.{.li}, &.{ .ul, .ol, .menu, .table }, start),
            .dt, .dd => self.closeInScope(&.{ .dt, .dd }, &.{ .dl, .table }, start),
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (self.topTag().headingLevel() != null) self.closeTop(start);
            },
            .nobr => self.closeInScope(&.{.nobr}, &.{ .table, .td, .th }, start),
            .a => self.closeInScope(&.{.a}, &.{ .table, .td, .th }, start),
            .button => self.closeInScope(&.{.button}, &.{ .table, .td, .th }, start),
            .option => if (self.topTag() == .option) self.closeTop(start),
            .optgroup => {
                if (self.topTag() == .option) self.closeTop(start);
                if (self.topTag() == .optgroup) self.closeTop(start);
            },
            .td, .th => self.closeInScope(&.{ .td, .th }, &.{ .tr, .table }, start),
            .tr => self.closeInScope(
                &.{.tr},
                &.{ .table, .thead, .tbody, .tfoot },
                start,
            ),
            .col => {
                if (self.document and self.topTag() != .colgroup) {
                    self.closeInScope(&.{.tr}, &.{.table}, start);
                    self.closeInScope(&.{ .thead, .tbody, .tfoot, .caption }, &.{.table}, start);
                }
            },
            .thead, .tbody, .tfoot, .caption, .colgroup => {
                self.closeInScope(&.{.tr}, &.{.table}, start);
                self.closeInScope(
                    &.{ .thead, .tbody, .tfoot, .caption, .colgroup },
                    &.{.table},
                    start,
                );
            },
            else => {},
        }
    }

    fn inHeadNoscript(self: *const Builder) bool {
        return self.phase == .in_head and self.templates == 0 and
            self.topTag() == .noscript and !self.doc.options.scripting;
    }

    // A frameset may replace a provisional body only until ordinary body
    // content is seen. No node indices have escaped the builder at this point.
    fn beginFrameset(self: *Builder, at: usize) bool {
        if (!self.frameset_ok or self.templates != 0) return false;
        const base: usize = if (self.context != null) 1 else 2;
        if (self.stack.items.len < base) return false;
        if (self.stack.items.len > base) {
            const body = self.stack.items[base].index;
            if (self.tree.nodes.items[body].kindTag() != .body) return false;
            self.closeThrough(base, at);
            // Comments after </body> or </html> are siblings of the discarded
            // body or its parent. Keep those nodes and relocate their links.
            var tails: [2]usize = .{ none, none };
            for (self.stack.items, 0..) |*parent, i| {
                var link = &self.tree.nodes.items[parent.index].first;
                parent.last = none;
                while (link.* < body) {
                    parent.last = link.*;
                    link = &self.tree.nodes.items[link.*].next;
                }
                tails[i] = if (link.* == body) self.tree.nodes.items[body].next else link.*;
                link.* = none;
            }
            self.tree.nodes.items.len = body;
            while (tails[0] != none or tails[1] != none) {
                const i: usize = @intFromBool(tails[1] < tails[0]);
                const old = self.tree.nodes.allocatedSlice()[tails[i]];
                tails[i] = old.next;
                const id = self.tree.nodes.items.len;
                self.tree.nodes.appendAssumeCapacity(old);
                self.tree.nodes.items[id].next = none;
                self.linkChild(i, id);
            }
            self.pending_len = 0;
            self.form = none;
        }
        self.frameset = true;
        return true;
    }

    fn contextTag(self: *const Builder) Tag {
        const ctx = self.context orelse return .unknown;
        return if (ctx.namespace == .html) Tag.fromName(ctx.name) else .unknown;
    }

    fn mergeWrapper(self: *Builder, tag: Tag, el: Element) !void {
        if (self.context != null or self.templates != 0) return;
        const pos: usize = if (tag == .html) 1 else 2;
        if (pos >= self.stack.items.len) return;
        const node = self.tree.nodes.items[self.stack.items[pos].index];
        if (node.kindTag() != tag) return;
        const extra = if (tag == .html) &self.html_attrs else &self.body_attrs;
        const attrs = self.tree.attrs.items[el.attrs_start..el.attrs_end];
        try extra.appendSlice(self.allocator, attrs);
    }

    fn finishWrapper(self: *Builder, pos: usize, extra: []const Attribute) !void {
        if (extra.len == 0 or pos >= self.stack.items.len) return;
        const wrapper = &self.tree.nodes.items[self.stack.items[pos].index];
        const tag: Tag = if (pos == 1) .html else .body;
        if (wrapper.kindTag() != tag or wrapper.namespace != .html) return;
        wrapper.merged_attributes = true;
        const el = &wrapper.kind.element;
        const len = el.attrs_end - el.attrs_start;
        try self.tree.attrs.ensureUnusedCapacity(self.allocator, len + extra.len);
        const start = self.tree.attrs.items.len;
        const original = self.tree.attrs.items[el.attrs_start..el.attrs_end];
        self.tree.attrs.appendSliceAssumeCapacity(original);
        self.tree.attrs.appendSliceAssumeCapacity(extra);
        el.attrs_start = start;
        el.attrs_end = self.tree.attrs.items.len;
    }

    fn documentStart(self: *Builder, token: TagToken) !bool {
        const tag = token.element.tag;
        const at = token.span.start;
        if (tag == .html and self.phase != .initial or tag == .body and self.phase == .body)
            try self.mergeWrapper(tag, token.element);
        if (self.frameset) {
            if (tag == .noframes) return true;
            return self.topTag() == .frameset and (tag == .frame or tag == .frameset);
        }
        if (tag != .html and tag != .body) {
            self.after_body = false;
            self.after_html = false;
        }
        if (tag == .frame) {
            if (self.contextTag() == .frameset) return true;
            // An ignored frame is still a body token. Close an implicit
            // head before processing a subsequent frameset.
            if (self.phase != .body and self.templates == 0) _ = try self.structure(.unknown, at);
            return false;
        }
        if (self.contextTag() == .colgroup and self.stack.items.len == 1 and tag != .col)
            return false;
        if (tag == .table and self.contextTag() == .table and self.stack.items.len == 1)
            return false;
        if (self.contextTag() == .select and (tag == .input or tag == .select))
            return false;
        if (self.phase == .after_head and self.templates == 0 and self.saved_head != null) {
            switch (tag) {
                .base,
                .basefont,
                .bgsound,
                .link,
                .meta,
                .noframes,
                .script,
                .style,
                .title,
                .template,
                => {
                    if (self.stack.items.len >= self.stack.capacity) return error.DepthLimit;
                    self.stack.appendAssumeCapacity(self.saved_head.?);
                    return true;
                },
                else => {},
            }
        }
        if (self.inHeadNoscript()) switch (tag) {
            .basefont, .bgsound, .link, .meta, .noframes, .style, .html => {},
            .head, .noscript => return false,
            else => self.closeTop(at),
        };
        // Anything other than col, template or html ends the column group
        // before the token is reprocessed in table mode.
        if (self.topTag() == .colgroup and tag != .col and tag != .template and
            tag != .html) self.closeTop(at);
        if (tag == .body) self.frameset_ok = false;
        if (!try self.structure(tag, at)) return false;
        if (tag == .frameset) return self.beginFrameset(at);
        if (self.frameset_ok) switch (tag) {
            .pre, .listing, .li, .dt, .dd, .button, .applet, .marquee => self.frameset_ok = false,
            .object, .table, .area, .br, .embed, .img, .image, .keygen => self.frameset_ok = false,
            .wbr, .hr, .template, .textarea, .xmp, .iframe, .select => self.frameset_ok = false,
            .input => {
                const kind = self.tree.attr(token.element, "type") orelse "";
                if (!std.ascii.eqlIgnoreCase(kind, "hidden")) self.frameset_ok = false;
            },
            else => {},
        };
        const top = self.stack.lastPtr().?;
        if (top.template_mode) |mode| {
            if (mode == .columns and tag != .col and tag != .template) return false;
            if (mode == .initial) switch (tag) {
                .base,
                .basefont,
                .bgsound,
                .link,
                .meta,
                .noframes,
                .script,
                .style,
                .template,
                => {},
                .caption, .colgroup, .thead, .tbody, .tfoot => top.template_mode = .table,
                .col => top.template_mode = .columns,
                .tr => top.template_mode = .section,
                .td, .th => top.template_mode = .row,
                else => top.template_mode = .body,
            };
        }
        return true;
    }

    fn textMode(self: *const Builder, tag: Tag) ?TextMode {
        if (tag == .noscript and self.doc.options.scripting) return .literal;
        return tag.textMode();
    }

    fn startTag(self: *Builder, token: TagToken) !void {
        var element = token.element;
        if (element.tag == .image and self.childNamespace() == .html) element.tag = .img;
        const tag = element.tag;
        var ns = self.childNamespace();
        if (self.document and (ns == .html or breakout(tag))) {
            if (!try self.documentStart(token)) {
                if (ns != .html) try self.issue(token.span.start, "html-in-foreign-content");
                return self.issue(token.span.start, "unexpected-start-tag");
            }
            ns = self.childNamespace();
        }
        if (ns == .html and self.tree.nodes.items[self.stack.getLast().index].namespace == .math and
            (std.ascii.eqlIgnoreCase(token.name, "mglyph") or
                std.ascii.eqlIgnoreCase(token.name, "malignmark"))) ns = .math;
        if (ns == .math and tag == .svg and
            std.ascii.eqlIgnoreCase(self.stack.getLast().name, "annotation-xml")) ns = .svg;
        if (ns != .html and (breakout(tag) or (tag == .font and
            (self.tree.attr(token.element, "color") != null or
                self.tree.attr(token.element, "face") != null or
                self.tree.attr(token.element, "size") != null))))
        {
            if (!token.closing) try self.issue(token.span.start, "html-in-foreign-content");
            self.leaveForeign(token.span.start);
            if (self.recovery != null and !token.closing) try self.checkStart(token);
            ns = .html;
        }
        if (ns == .html) {
            if (tag == .svg) ns = .svg;
            if (tag == .math) ns = .math;
        }
        const foreign = ns != .html;
        if (!foreign) {
            if (self.document and tag == .form and self.templates == 0 and self.form != none) {
                if (self.tableMode()) return;
                return self.issue(token.span.start, "nested-form");
            }
            if (self.document and (tag == .a or tag == .nobr))
                try self.closeFormatting(tag, token.span.start);
            if (self.document and (tag == .select or tag == .input or
                tag == .textarea or tag == .hr))
            {
                var pos = self.stack.items.len;
                while (pos > 1) {
                    pos -= 1;
                    if (self.stack.items[pos].template_mode != null) break;
                    const ancestor = self.tree.nodes.items[self.stack.items[pos].index].kindTag();
                    if (ancestor == .table or ancestor == .td or ancestor == .th) break;
                    if (ancestor != .select) continue;
                    if (tag == .hr) {
                        if (self.topTag() == .option) self.closeTop(token.span.start);
                        if (self.topTag() == .optgroup) self.closeTop(token.span.start);
                    } else {
                        try self.issue(token.span.start, "unexpected-start-tag-in-select");
                        self.rememberFormatting(pos + 1);
                        self.closeThrough(pos, token.span.start);
                        if (tag == .select) return;
                    }
                    break;
                }
            }
            self.impliedEnds(tag, token.span.start);
            if (tag == .table or tablePart(tag)) {
                if (!self.document)
                    self.closeInScope(&.{.select}, &.{ .table, .td, .th }, token.span.start);
                if (tag == .table) {
                    self.closeInScope(&.{.table}, &.{ .td, .th, .caption }, token.span.start);
                } else if (!try self.prepareTable(tag, token.span.start))
                    return self.issue(token.span.start, "unexpected-table-tag");
            }
        }
        if (self.pending_len != 0) {
            if (tag == .a) self.forgetFormatting(.a);
            if (tag.discarded() or tag == .td or tag == .th or
                (!self.document and (tablePart(tag) or tag == .table)))
            {
                self.pending_len = 0;
            } else if (!tag.isBlock() and !foreign and tag != .basefont and tag != .bgsound)
                try self.reconstruct(token.span.start);
        }
        const hidden = tag == .input and
            std.ascii.eqlIgnoreCase(self.tree.attr(element, "type") orelse "", "hidden");
        const table_form = self.document and tag == .form and !foreign and
            self.tablePosition() != null;
        if (!tablePart(tag) and tag != .table and tag != .style and tag != .script and
            tag != .template and !hidden and !table_form)
            self.foster = self.tablePosition();
        const previous = self.stack.getLast().last;
        const leaf = (!foreign and tag.isVoid()) or (foreign and token.self_closing);
        const depth_limit = @min(self.doc.options.limits.max_depth, ast.depth_ceiling);
        if (!leaf and self.stack.items.len > depth_limit) return error.DepthLimit;
        const index = try self.append(.{
            .kind = .{ .element = element },
            .span = token.span,
            .unsafe_slice = tag.discarded() and !(foreign and tag == .title),
            .namespace = ns,
        });
        if (self.document and tag == .form and !foreign and self.templates == 0) {
            self.form = index;
            if (table_form) return;
        }
        if (leaf) {
            if (self.tree.nodes.items[index].unsafe_slice) {
                self.tree.nodes.items[self.stack.getLast().index].unsafe_slice = true;
            }
            return;
        }
        if (token.self_closing) {
            try self.issue(
                token.span.start,
                "non-void-html-element-start-tag-with-trailing-solidus",
            );
            try self.doc.warn(.malformed_html, token.span);
        }
        self.stack.appendAssumeCapacity(.{
            .index = index,
            .name = token.name,
            .previous = previous,
            .html_encoding = ns == .math and
                std.ascii.eqlIgnoreCase(token.name, "annotation-xml") and
                self.htmlEncoding(token.element),
        });
        if (foreign) return;
        if (tag == .template and self.document) {
            // A separate fragment owns the contents and bounds table and end-tag scope.
            if (self.stack.items.len > depth_limit) return error.DepthLimit;
            const at = token.span.end;
            const content = try self.append(.{
                .kind = .root,
                .span = .{ .start = at, .end = at },
                .implied = true,
            });
            self.stack.appendAssumeCapacity(.{
                .index = content,
                .name = "",
                .template_mode = .initial,
            });
            self.templates += 1;
            return;
        }
        if (self.textMode(tag)) |mode| {
            const start = self.tokenizer.index;
            self.tokenizer.index = if (tag == .plaintext)
                self.doc.source.len
            else if (tag == .script)
                try self.tokenizer.scriptEnd("script")
            else
                self.tokenizer.rawEnd(token.name);
            if (self.tokenizer.report) |r|
                try r.characters(
                    start,
                    self.tokenizer.index,
                    if (mode == .normal) .rcdata else .literal,
                );
            try self.appendText(.{ .start = start, .end = self.tokenizer.index }, mode);
        }
    }

    fn leaveForeign(self: *Builder, at: usize) void {
        while (self.stack.items.len > 1 and self.childNamespace() != .html)
            self.closeTop(at);
    }

    fn htmlEncoding(self: *const Builder, el: Element) bool {
        const encoding = self.tree.attr(el, "encoding") orelse return false;
        return std.ascii.eqlIgnoreCase(encoding, "text/html") or
            std.ascii.eqlIgnoreCase(encoding, "application/xhtml+xml");
    }

    fn childNamespace(self: *const Builder) Namespace {
        const frame = self.stack.getLast();
        const ns = self.tree.nodes.items[frame.index].namespace;
        const eql = std.ascii.eqlIgnoreCase;
        if (ns == .svg and (eql(frame.name, "foreignObject") or
            eql(frame.name, "title") or eql(frame.name, "desc"))) return .html;
        if (frame.html_encoding) return .html;
        if (ns == .math and (eql(frame.name, "mi") or eql(frame.name, "mo") or
            eql(frame.name, "mn") or eql(frame.name, "ms") or eql(frame.name, "mtext")))
            return .html;
        return ns;
    }

    fn prepareTable(self: *Builder, tag: Tag, at: usize) !bool {
        if (self.document) {
            var pos = self.stack.items.len;
            while (pos > 1) {
                const frame = self.stack.items[pos - 1];
                const node = self.tree.nodes.items[frame.index];
                if (node.namespace != .html) return false;
                if (frame.template_mode != null or node.kindTag() == .table or
                    tablePart(node.kindTag())) break;
                pos -= 1;
            }
            if (pos > 1 and pos < self.stack.items.len and
                self.stack.items[pos - 1].template_mode == null)
            {
                var table = pos;
                while (table > 1) {
                    table -= 1;
                    const owner = &self.stack.items[table];
                    if (owner.template_mode != null) break;
                    if (self.tree.nodes.items[owner.index].kindTag() != .table) continue;
                    for (self.stack.items[pos..]) |frame| {
                        if (formatting(self.tree.nodes.items[frame.index].kindTag()))
                            owner.deferred_formatting = frame.index;
                    }
                    break;
                }
            }
            if (pos > 1 and self.stack.items[pos - 1].template_mode == .body)
                return false;
            if (pos > 1 or (tablePart(self.contextTag()) and self.contextTag() != .caption) or
                self.contextTag() == .table)
                self.closeThrough(pos, at);
        }
        if (self.topTag() == .caption) self.closeTop(at);
        if (self.topTag() == .colgroup and tag != .col) self.closeTop(at);
        var current = self.topTag();
        if (self.tablePosition() == null) {
            if (!self.document) return true;
            if (self.stack.getLast().template_mode) |mode| switch (mode) {
                .columns => return tag == .col,
                .table => current = .table,
                .section => current = .tbody,
                .row => current = .tr,
                else => return false,
            } else if (self.context == null and self.templates == 0) {
                return false;
            } else if (self.stack.items.len == 1) {
                if (self.context.?.namespace != .html) return false;
                current = Tag.fromName(self.context.?.name);
            } else if (self.tree.nodes.items[self.stack.getLast().index].namespace != .html)
                return false;
            switch (current) {
                .table => {},
                .tbody,
                .thead,
                .tfoot,
                => if (tag != .tr and tag != .td and tag != .th) return false,
                .tr => if (tag != .td and tag != .th) return false,
                .colgroup => if (tag != .col) return false,
                else => return false,
            }
        }
        if (current == .table) switch (tag) {
            .tr, .td, .th => try self.openImplicit(.tbody, at),
            .col => try self.openImplicit(.colgroup, at),
            else => {},
        };
        if ((tag == .td or tag == .th) and current != .tr) {
            try self.issue(at, "unexpected-cell-in-table-body");
            try self.openImplicit(.tr, at);
        }
        return true;
    }

    fn copyChildren(self: *Builder, from: usize, to: usize, depth: usize) anyerror!void {
        const limit = @min(self.doc.options.limits.max_depth, ast.depth_ceiling);
        var child = self.tree.nodes.items[from].first;
        var previous: usize = none;
        while (child != none) {
            if (depth >= limit) return error.DepthLimit;
            const id = self.tree.nodes.items.len;
            if (id >= self.doc.options.limits.max_nodes) return error.NodeLimit;
            var copy = self.tree.nodes.items[child];
            const next = copy.next;
            copy.next = none;
            copy.first = none;
            copy.cloned = true;
            try self.tree.nodes.append(self.allocator, copy);
            if (previous == none) {
                self.tree.nodes.items[to].first = id;
            } else self.tree.nodes.items[previous].next = id;
            previous = id;
            try self.copyChildren(child, id, depth + 1);
            child = next;
        }
    }

    // Populate an empty selectedcontent in the first button of a single select.
    // The generated subtree has independent node indices and no editable ranges.
    fn selectedContent(self: *Builder) !void {
        const count = self.tree.nodes.items.len;
        for (0..count) |index| {
            const select = self.tree.nodes.items[index];
            if (select.kindTag() != .select or select.namespace != .html or
                self.tree.attr(select.kind.element, "multiple") != null) continue;
            var target: usize = none;
            var choice: usize = none;
            var child = select.first;
            while (child != none) : (child = self.tree.nodes.items[child].next) {
                const node = self.tree.nodes.items[child];
                if (node.kindTag() == .button and target == none) {
                    var part = node.first;
                    while (part != none) : (part = self.tree.nodes.items[part].next) {
                        if (self.tree.nodes.items[part].kindTag() != .selectedcontent) continue;
                        target = part;
                        break;
                    }
                }
                if (node.kindTag() == .option and (choice == none or
                    self.tree.attr(node.kind.element, "selected") != null)) choice = child;
            }
            if (choice != none and target != none and self.tree.nodes.items[target].first == none)
                try self.copyChildren(choice, target, 0);
        }
    }

    fn formattingPosition(self: *const Builder, tag: Tag) ?usize {
        var pos = self.stack.items.len;
        while (pos > 1) {
            pos -= 1;
            const frame = self.stack.items[pos];
            const node = self.tree.nodes.items[frame.index];
            if (frame.template_mode != null or node.namespace != .html) return null;
            if (node.kindTag() == tag) return pos;
            switch (node.kindTag()) {
                .table, .td, .th, .caption, .marquee, .applet, .object => return null,
                else => {},
            }
        }
        return null;
    }

    fn closeFormatting(self: *Builder, tag: Tag, at: usize) !void {
        const span = ast.Span{ .start = at, .end = at };
        if (try self.adoptFormatting(tag, span)) return;
        const pos = self.formattingPosition(tag) orelse return;
        self.rememberFormatting(pos + 1);
        self.closeThrough(pos, at);
    }

    fn cloneFormatting(self: *Builder, frame: Frame, at: usize) !Frame {
        if (self.tree.nodes.items.len >= self.doc.options.limits.max_nodes)
            return error.NodeLimit;
        const id = self.tree.nodes.items.len;
        const kind = self.tree.nodes.items[frame.index].kind;
        try self.tree.nodes.append(self.allocator, .{
            .kind = kind,
            .implied = true,
            .span = .{ .start = at, .end = at },
        });
        return .{ .index = id, .name = frame.name };
    }

    // Bound the outer and inner loops as in HTML's adoption agency algorithm.
    // Move the first special block out of the formatting element, keeping the
    // old children under a clone. Never borrow a node across a pool append.
    fn adoptFormatting(self: *Builder, tag: Tag, span: ast.Span) !bool {
        var pending = self.pending_len;
        while (pending > 0) {
            pending -= 1;
            if (self.tree.nodes.items[self.pending[pending]].kindTag() == tag) {
                try self.issue(span.start, "formatting-element-not-open");
                self.removePending(pending);
                return true;
            }
        }
        var pos = self.formattingPosition(tag) orelse return false;
        for (0..8) |pass| {
            var block = pos + 1;
            while (block < self.stack.items.len) : (block += 1) {
                const candidate = self.tree.nodes.items[self.stack.items[block].index].kindTag();
                if (candidate.isBlock() or candidate == .button) break;
            }
            if (block == self.stack.items.len) {
                if (pass == 0) return false;
                if (pos + 1 < self.stack.items.len)
                    try self.issue(span.start, "misnested-formatting");
                self.rememberFormatting(pos + 1);
                self.closeThrough(pos, span.end);
                return true;
            }
            const frames = self.stack.items;
            try self.issue(span.start, "misnested-formatting");
            const formatting_frame = frames[pos];
            var moved = frames[block];
            const old_parent = &frames[block - 1];
            if (old_parent.last != moved.index or self.tree.nodes.items[moved.index].next != none)
                return false;
            const nodes = self.tree.nodes.items;
            const link = if (moved.previous == none)
                &nodes[old_parent.index].first
            else
                &nodes[moved.previous].next;
            if (link.* != moved.index) return false;
            link.* = none;
            old_parent.last = moved.previous;

            var chain: [3]Frame = undefined;
            var len: usize = 0;
            var outer = moved.index;
            var inner = block;
            while (inner > pos + 1) {
                inner -= 1;
                const frame = frames[inner];
                self.tree.nodes.items[frame.index].span.end = span.start;
                if (block - inner > 3 or
                    !formatting(self.tree.nodes.items[frame.index].kindTag())) continue;
                var clone = try self.cloneFormatting(frame, span.start);
                self.tree.nodes.items[clone.index].first = outer;
                clone.last = outer;
                chain[len] = clone;
                len += 1;
                outer = clone.index;
            }
            self.tree.nodes.items[formatting_frame.index].span.end = span.end;
            const parent = &frames[pos - 1];
            const parent_tag = self.tree.nodes.items[parent.index].kindTag();
            var previous = parent.last;
            if (parent_tag == .table or parent_tag == .tbody or parent_tag == .tr or
                parent_tag == .thead or parent_tag == .tfoot)
            {
                var table_pos = pos - 1;
                while (table_pos > 0 and
                    self.tree.nodes.items[frames[table_pos].index].kindTag() != .table and
                    frames[table_pos].template_mode == null) table_pos -= 1;
                if (table_pos != 0 and frames[table_pos].template_mode == null) {
                    const table = &frames[table_pos];
                    previous = table.previous;
                    if (previous == none) {
                        self.tree.nodes.items[frames[table_pos - 1].index].first = outer;
                    } else self.tree.nodes.items[previous].next = outer;
                    self.tree.nodes.items[outer].next = table.index;
                    table.previous = outer;
                } else self.linkChild(table_pos, outer);
            } else self.linkChild(pos - 1, outer);

            var wrapper = try self.cloneFormatting(formatting_frame, span.start);
            self.tree.nodes.items[wrapper.index].first = self.tree.nodes.items[moved.index].first;
            wrapper.last = moved.last;
            moved.last = wrapper.index;
            self.tree.nodes.items[moved.index].first = wrapper.index;
            // Clones were linked from the block outward. Rebuild stack frames
            // in the opposite order and keep the open descendants above them.
            var cursor = pos;
            while (len > 0) {
                len -= 1;
                frames[cursor] = chain[len];
                frames[cursor].previous = previous;
                previous = none;
                cursor += 1;
            }
            moved.previous = previous;
            frames[cursor] = moved;
            pos = cursor + 1;
            frames[pos] = wrapper;
            const tail = frames[block + 1 ..];
            std.mem.copyForwards(Frame, frames[pos + 1 ..][0..tail.len], tail);
            self.stack.items.len = pos + 1 + tail.len;
        }
        return true;
    }

    fn endTag(self: *Builder, token: TagToken) !void {
        const tag = token.element.tag;
        if (self.document) {
            if (self.after_body and !self.frameset and tag != .html and tag != .body) {
                try self.issue(token.span.start, "end-tag-after-body");
                self.after_body = false;
                self.after_html = false;
            }
            if (self.tableMode() and
                self.tree.nodes.items[self.stack.getLast().index].namespace == .html and
                self.textMode(self.topTag()) == null)
            {
                if (tag == .body or tag == .html)
                    return self.issue(token.span.start, "unexpected-document-end-tag-in-table");
                if (!tablePart(tag) and tag != .table and tag != .template)
                    try self.issue(token.span.start, "foster-parenting-end-tag");
            }
            // Integration points change how start tags and characters are
            // parsed. End tags still match against the current foreign node.
            if (self.tree.nodes.items[self.stack.getLast().index].namespace != .html and
                (tag == .p or tag == .br or (self.stack.items.len > 1 and
                    !std.ascii.eqlIgnoreCase(token.name, self.stack.getLast().name))))
                try self.issue(token.span.start, "mismatched-foreign-end-tag");
            if (self.frameset and tag != .frameset and tag != .html and tag != .noframes)
                return self.issue(token.span.start, "unexpected-end-tag-in-frameset");
            if (self.inHeadNoscript() and tag != .noscript) {
                try self.issue(token.span.start, "unexpected-end-tag-in-noscript");
                if (tag != .br) return;
                self.closeTop(token.span.start);
            }
            if (tag == .head and (self.phase == .initial or self.phase == .before_head)) {
                _ = try self.structure(.meta, token.span.start);
                self.closeTop(token.span.start);
                self.phase = .after_head;
                return;
            }
            if (self.templates == 0 and self.phase != .body and
                (self.topTag() == .head or self.topTag() == .html or self.stack.items.len == 1) and
                tag != .head and tag != .body and tag != .html and tag != .br)
                return self.issue(token.span.start, "unexpected-end-tag-before-body");
            if (self.templates != 0 and (tag == .body or tag == .html or tag == .head))
                return self.issue(token.span.start, "unexpected-end-tag-in-template");
        }
        if (tag == .br or tag == .p) self.leaveForeign(token.span.start);
        if (self.document) {
            if (tag == .form and self.templates == 0 and self.childNamespace() == .html) {
                const form = self.form;
                if (form == none or self.stack.getLast().index != form) {
                    try self.issue(token.span.start, "unexpected-form-end-tag");
                }
                self.form = none;
                var pos = self.stack.items.len;
                while (pos > 1) {
                    pos -= 1;
                    const id = self.stack.items[pos].index;
                    if (self.tree.nodes.items[id].kindTag() == .table) break;
                    if (id != form) continue;
                    self.tree.nodes.items[id].span.end = token.span.end;
                    _ = self.stack.orderedRemove(pos);
                    break;
                }
                return;
            }
            if (formatting(tag) and self.childNamespace() == .html and
                try self.adoptFormatting(tag, token.span)) return;
            // Keep document wrappers on the stack for trailing content,
            // but exclude following siblings from their editable source.
            if (tag == .html or tag == .body) {
                if (self.phase != .body) _ = try self.structure(.unknown, token.span.start);
                if (self.context != null and self.contextTag() != .html)
                    return self.issue(token.span.start, "unexpected-document-end-tag");
                if (!self.frameset and !self.after_body) {
                    for (self.stack.items[1..]) |frame| {
                        const item = self.tree.nodes.items[frame.index];
                        if (item.namespace != .html and
                            integrationPoint(frame.name, item.namespace))
                            return self.issue(token.span.start, "body-not-in-scope");
                        switch (item.kindTag()) {
                            .applet,
                            .caption,
                            .marquee,
                            .object,
                            .td,
                            .th,
                            .table,
                            .template,
                            => return self.issue(
                                token.span.start,
                                "body-not-in-scope",
                            ),
                            else => {},
                        }
                    }
                }
                if ((self.context != null and tag == .html) or
                    (self.after_body and tag == .body) or
                    (!self.after_body and self.openAtEnd() and !self.frameset))
                    try self.issue(token.span.start, "unexpected-document-end-tag");
                self.after_html = tag == .html;
                self.after_body = true;
                for (self.stack.items) |*frame| {
                    const node = self.tree.nodes.items[frame.index];
                    if (node.namespace == .html and node.kindTag() == tag and
                        frame.explicit_end == null)
                    {
                        frame.explicit_end = token.span.end;
                        break;
                    }
                }
                return;
            }
            if (tag == .head and self.phase == .in_head) self.phase = .after_head;
        }
        var position = self.stack.items.len;
        while (position > 1) {
            position -= 1;
            const candidate = self.stack.items[position];
            const current = self.tree.nodes.items[candidate.index];
            if (current.namespace != .html and tablePart(tag) and
                self.childNamespace() == .html) continue;
            if (candidate.template_mode != null and tag != .template) break;
            if (current.namespace != .html and tag.isBlock() and tag != .template and
                tag != .table and integrationPoint(candidate.name, current.namespace)) break;
            if (current.kindTag() == .marquee and tag != .marquee and tag != .table) break;
            if (current.kindTag() == .button and !tag.isBlock() and !tag.discarded() and
                !formatting(tag) and tag != .button and tag != .select) break;
            if (formatting(tag) and (current.kindTag() == .table or current.kindTag() == .td or
                current.kindTag() == .th or current.kindTag() == .marquee)) break;
            if (tag == .template and current.namespace != .html and
                self.childNamespace() == .html) continue;
            if (std.ascii.eqlIgnoreCase(candidate.name, token.name) or
                (tag.headingLevel() != null and current.kindTag().headingLevel() != null))
            {
                if ((formatting(tag) or tag == .p or (self.document and
                    !tag.discarded() and tag != .marquee and tag != .applet and
                    tag != .table and !tablePart(tag))) and current.namespace == .html)
                    self.rememberFormatting(position + 1);
                if (tag == .table and self.document) {
                    var inner = position + 1;
                    while (inner < self.stack.items.len) : (inner += 1) {
                        const nested = self.tree.nodes.items[self.stack.items[inner].index];
                        if (nested.kindTag() == .td or nested.kindTag() == .th) break;
                        if (!formatting(nested.kindTag())) continue;
                        if (nested.kindTag() == .a) {
                            var previous = position;
                            while (previous > 1) {
                                previous -= 1;
                                const id = self.stack.items[previous].index;
                                if (self.tree.nodes.items[id].kindTag() == .a) {
                                    self.tree.nodes.items[id].span.end = token.span.end;
                                    _ = self.stack.orderedRemove(previous);
                                    position -= 1;
                                    inner -= 1;
                                    break;
                                }
                            }
                        }
                        self.rememberFormatting(inner);
                        break;
                    }
                }
                if (tag == .td or tag == .th or tag.discarded()) self.pending_len = 0;
                var mismatch = tag.headingLevel() != null and tag != current.kindTag();
                const clearing_table = tag == .table and self.tableMode();
                for (self.stack.items[position + 1 ..]) |frame| {
                    const nested = self.tree.nodes.items[frame.index];
                    // Closing the table clears the stack to the table, even
                    // if elements fostered before it are still open.
                    if (tag == .table and clearing_table) {
                        switch (nested.kindTag()) {
                            .applet, .marquee, .object => mismatch = true,
                            else => {},
                        }
                        continue;
                    }
                    if (tag == .table and nested.kindTag() == .caption) continue;
                    if (nested.kind != .root and !nested.kindTag().optionalEnd()) mismatch = true;
                }
                if (mismatch and current.namespace == .html)
                    try self.issue(token.span.start, "misnested-end-tag");
                while (self.stack.items.len > position + 1) {
                    const unclosed = self.tree.nodes.items[self.stack.getLast().index];
                    if (unclosed.kind != .root and !unclosed.kindTag().optionalEnd()) {
                        try self.doc.warn(.malformed_html, unclosed.span);
                    }
                    self.closeTop(token.span.start);
                }
                self.closeTop(token.span.end);
                return;
            }
            if (self.document and tag == .unknown and current.namespace == .html and
                current.kindTag().isBlock()) break;
            if (endBoundary(tag, current.kindTag())) break;
        }
        // In a foreign fragment there may be no HTML ancestor to
        // reprocess the end tag. The mismatch was already reported above.
        if (self.recovery != null) {
            for (self.stack.items[1..]) |frame| {
                if (self.tree.nodes.items[frame.index].namespace == .html) {
                    try self.issue(token.span.start, "unexpected-end-tag");
                    break;
                }
            } else if (self.stack.items.len == 1 or self.context == null)
                try self.issue(token.span.start, "unexpected-end-tag");
        }
        try self.doc.warn(.malformed_html, token.span);
        if (formatting(tag)) self.forgetFormatting(tag);
        if (tag == .br) try self.startTag(token);
        if (self.document and tag == .p) {
            _ = try self.structure(.p, token.span.start);
            self.foster = self.tablePosition();
            try self.openImplicit(.p, token.span.start);
            self.closeTop(token.span.end);
        }
    }
};

fn integrationPoint(name: []const u8, ns: Namespace) bool {
    const eql = std.ascii.eqlIgnoreCase;
    if (ns == .svg)
        return eql(name, "foreignObject") or eql(name, "title") or eql(name, "desc");
    return ns == .math and (eql(name, "mi") or eql(name, "mo") or eql(name, "mn") or
        eql(name, "ms") or eql(name, "mtext") or eql(name, "annotation-xml"));
}

fn quirksDoctype(bytes: []const u8) bool {
    const data = std.mem.trim(u8, bytes[9..], " \n\t\r\x0c>");
    const end = std.mem.findAny(u8, data, " \n\t\r\x0c") orelse data.len;
    if (!std.ascii.eqlIgnoreCase(data[0..end], "html")) return true;
    const start = std.mem.findAny(u8, data, "\"'") orelse return false;
    const rest = data[start + 1 ..];
    const id = rest[0 .. std.mem.findScalar(u8, rest, data[start]) orelse rest.len];
    return std.ascii.eqlIgnoreCase(id, "html") or
        std.ascii.eqlIgnoreCase(id, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd") or
        std.ascii.startsWithIgnoreCase(id, "-//W3C//DTD HTML 3") or
        std.ascii.startsWithIgnoreCase(id, "-//W3C//DTD HTML 4.0 Transitional");
}

fn formatting(tag: Tag) bool {
    return switch (tag) {
        .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => true,
        else => false,
    };
}

fn tablePart(tag: Tag) bool {
    return switch (tag) {
        .caption, .col, .colgroup, .thead, .tbody, .tfoot, .tr, .th, .td => true,
        else => false,
    };
}

fn breakout(tag: Tag) bool {
    return switch (tag) {
        .big, .nobr, .small, .tt, .u => true,
        .b, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em => true,
        .h1, .h2, .h3, .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing => true,
        .menu, .meta, .ol, .p, .pre, .s, .span, .strike, .strong, .sub, .sup, .table, .ul => true,
        else => false,
    };
}

fn endBoundary(tag: Tag, candidate: Tag) bool {
    return switch (tag) {
        .p => switch (candidate) {
            .button, .table, .td, .th => true,
            else => false,
        },
        .li => candidate == .ul or candidate == .ol or candidate == .menu,
        .dd, .dt => candidate == .dl,
        .td, .th, .tr, .thead, .tbody, .tfoot => candidate == .table,
        else => false,
    };
}

/// The caller owns the tree. Open elements only live during tokenization.
pub fn build(doc: *ast.Document, allocator: std.mem.Allocator) !Tree {
    return buildTree(
        doc,
        allocator,
        false,
        null,
        null,
        null,
    );
}

pub fn buildTree(
    doc: *ast.Document,
    allocator: std.mem.Allocator,
    document: bool,
    context: ?Context,
    report: ?*lex.Report,
    recovery: ?*lex.Report,
) !Tree {
    try doc.charge(doc.source.len);
    var frames: [ast.depth_ceiling + 1]Frame = undefined;
    var builder: Builder = .{
        .doc = doc,
        .document = document,
        .context = context,
        .recovery = recovery,
        .allocator = allocator,
        .stack = .initBuffer(&frames),
        .tokenizer = .{ .source = doc.source, .report = report },
    };
    errdefer builder.tree.deinit(allocator);
    defer builder.html_attrs.deinit(allocator);
    defer builder.body_attrs.deinit(allocator);
    // Both reservations fit in the fragment buffer, even on 64-bit targets.
    const initial_nodes = @min(32, doc.options.limits.max_nodes);
    try builder.tree.nodes.ensureTotalCapacityPrecise(allocator, initial_nodes);
    try builder.tree.attrs.ensureTotalCapacityPrecise(allocator, 8);
    _ = try builder.append(.{
        .kind = .root,
        .span = .{ .start = 0, .end = doc.source.len },
    });
    builder.stack.appendAssumeCapacity(.{ .index = 0, .name = "" });
    // The context influences tokenization and insertion mode, but is never
    // emitted or popped by an end tag in the fragment itself.
    if (context) |ctx| {
        builder.tree.nodes.items[0].namespace = ctx.namespace;
        builder.stack.items[0].name = ctx.name;
        const tag = Tag.fromName(ctx.name);
        builder.phase = if (ctx.namespace == .html and tag == .html) .before_head else .body;
        if (ctx.namespace == .html) {
            if (builder.textMode(tag)) |mode| {
                if (report) |r| try r.characters(
                    0,
                    doc.source.len,
                    if (mode == .normal) .rcdata else .literal,
                );
                try builder.appendText(.{ .start = 0, .end = doc.source.len }, mode);
                builder.tokenizer.index = doc.source.len;
            }
        }
    }
    while (builder.tokenizer.index < doc.source.len) {
        try doc.charge(1);
        const cursor = builder.tokenizer.index;
        if (builder.childNamespace() != .html and
            std.mem.startsWith(u8, doc.source[cursor..], "<![CDATA["))
        {
            const start = cursor + 9;
            const end = std.mem.indexOfPos(u8, doc.source, start, "]]>") orelse doc.source.len;
            if (report) |r| {
                if (end == doc.source.len) try r.add(end, "eof-in-cdata");
            }
            if (recovery != null) {
                for (doc.source[start..end], start..) |byte, i| {
                    if (byte == 0) try builder.textIssue(i, i + 1, "null-in-foreign-content");
                }
            }
            try builder.appendText(.{ .start = start, .end = end }, .literal);
            builder.tokenizer.index = if (end < doc.source.len) end + 3 else end;
            continue;
        }
        const token = try builder.tokenizer.next(&builder.tree, allocator) orelse break;
        builder.current_token = switch (token) {
            .tag => |t| t.span,
            .ignored => |v| v.span,
            .text => null,
        };
        switch (token) {
            .text => |span| {
                if (report) |r| try r.characters(span.start, span.end, .data);
                try builder.appendText(span, .normal);
            },
            .ignored => |ignored| {
                if (ignored.malformed) try doc.warn(.malformed_html, ignored.span);
                if (document or doc.options.retain_html) {
                    const bytes = doc.source[ignored.span.start..ignored.span.end];
                    const doctype = std.ascii.startsWithIgnoreCase(bytes, "<!doctype");
                    if (report) |r| {
                        if (doctype) {
                            _ = try lex.doctype(bytes, ignored.span.start, r);
                        } else if (bytes[1] == '!' or bytes[1] == '?' or
                            (bytes[1] == '/' and bytes.len > 2 and
                                !std.ascii.isAlphabetic(bytes[2])))
                        {
                            try r.comment(ignored.span.start, ignored.span.end);
                        }
                    }
                    if (doctype) {
                        if (context != null or builder.phase != .initial or
                            builder.has_doctype or builder.checked_doctype)
                        {
                            try builder.issue(cursor, "unexpected-doctype");
                            continue;
                        }
                        const dt = try lex.doctype(bytes, cursor, null);
                        if (!std.ascii.eqlIgnoreCase(dt.name orelse "", "html") or
                            dt.public_id != null or
                            !std.mem.eql(
                                u8,
                                dt.system_id orelse "about:legacy-compat",
                                "about:legacy-compat",
                            ))
                            try builder.issue(cursor, "invalid-doctype");
                        builder.has_doctype = true;
                        builder.quirks = (try lex.doctype(
                            bytes,
                            ignored.span.start,
                            null,
                        )).force_quirks or quirksDoctype(bytes);
                    }
                    if (!doctype and !std.mem.startsWith(u8, bytes, "<!") and
                        !std.mem.startsWith(u8, bytes, "<?") and
                        !(bytes.len > 2 and bytes[1] == '/' and bytes[2] != '>' and
                            !std.ascii.isAlphabetic(bytes[2]))) continue;
                    try builder.appendComment(.{
                        .kind = if (doctype) .doctype else .comment,
                        .span = ignored.span,
                    });
                }
            },
            .tag => |tag| {
                if (tag.malformed) try doc.warn(.malformed_html, tag.span);
                if (recovery != null) {
                    try builder.requireDoctype(cursor);
                    if (!tag.closing) try builder.checkStart(tag);
                }
                if (tag.closing) try builder.endTag(tag) else try builder.startTag(tag);
                // Late head-only tokens use the saved head for the insertion itself.
                if (builder.phase == .after_head and builder.saved_head != null) {
                    const pos: usize = if (context != null) 1 else 2;
                    if (builder.stack.items.len > pos and
                        builder.stack.items[pos].index == builder.saved_head.?.index)
                        builder.saved_head = builder.stack.orderedRemove(pos);
                }
            },
        }
    }
    builder.current_token = null;
    if (recovery != null) {
        try builder.requireDoctype(doc.source.len);
        for (0..builder.templates) |_| try builder.issue(doc.source.len, "eof-in-template");
        const top = builder.topTag();
        const text_eof = builder.textMode(top) != null and top != .plaintext and
            builder.tree.nodes.items[builder.stack.getLast().index].namespace == .html;
        if (text_eof) {
            try builder.issue(doc.source.len, "unexpected-eof-in-text-mode");
            const open = builder.stack.items;
            builder.stack.items = open[0 .. open.len - 1];
            defer builder.stack.items = open;
            if (builder.openAtEnd() and !builder.after_body)
                try builder.issue(doc.source.len, "eof-with-open-elements");
        } else if (builder.openAtEnd() and !builder.after_body)
            try builder.issue(doc.source.len, "eof-with-open-elements");
    }
    if (document and builder.phase == .after_head) {
        const base: usize = if (context == null) 2 else 1;
        if (builder.stack.items.len > base) builder.closeThrough(base, doc.source.len);
    }
    if (document and builder.phase != .body) {
        if (builder.phase == .in_head) {
            while (builder.stack.items.len > 1 and builder.topTag() != .head)
                builder.closeTop(doc.source.len);
        }
        _ = try builder.structure(.unknown, doc.source.len);
    }
    try builder.finishWrapper(1, builder.html_attrs.items);
    try builder.finishWrapper(2, builder.body_attrs.items);
    while (builder.stack.items.len > 1) {
        const unclosed = builder.tree.nodes.items[builder.stack.getLast().index];
        if (unclosed.kind != .root and !unclosed.kindTag().optionalEnd()) {
            try doc.warn(.malformed_html, unclosed.span);
        }
        builder.closeTop(doc.source.len);
    }
    if (document) try builder.selectedContent();
    return builder.tree;
}
