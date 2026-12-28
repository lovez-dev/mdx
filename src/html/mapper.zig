//! Convert an HTML fragment to the shared document AST without a browser or I/O.

const std = @import("std");
const ast = @import("../ast/document.zig");
const html = @import("tree.zig");
const safeUrl = @import("../options.zig").safeUrl;
const fidelity = @import("fidelity.zig");
const Dom = @import("document.zig").HtmlDocument;
const decode = @import("decode.zig").decode;

/// Map a fragment using caller-owned scratch. Discard doc on failure.
/// Tree links and decoding buffers expire before the document does, so
/// stabilize any payload that points outside doc.source or document storage.
pub fn parse(doc: *ast.Document, scratch: std.mem.Allocator) !void {
    if (doc.source.len > doc.options.limits.max_input_bytes) return error.InputLimit;
    // Small fragments fit here. Larger arrays spill to the metered allocator
    // so a growth that moves a buffer can release the previous allocation.
    var buffer: [4096]u8 align(@alignOf(html.Node)) = undefined;
    var storage = std.heap.BufferFirstAllocator.init(&buffer, doc.allocator);
    var tree = try @import("builder.zig").build(doc, storage.allocator());
    defer tree.deinit(storage.allocator());
    var mapper: Mapper = .{ .doc = doc, .tree = tree, .scratch = scratch };
    if (doc.options.retain_html) _ = fidelity.flagLosses(&mapper.tree, 0);
    var flow: Flow = .{ .parent = .root };
    try mapper.mapChildren(0, &flow, .none);
}

/// The caller supplies an independent copy of dom.source in doc. Mirror
/// the DOM indices in scratch so the mapper can reuse decoded text and
/// attributes during this call without retaining pointers into the DOM.
pub fn mapDocument(doc: *ast.Document, scratch: std.mem.Allocator, dom: *const Dom) !void {
    var tree: html.Tree = .{};
    if (dom.nodes.len > doc.options.limits.max_nodes) return error.NodeLimit;
    try dom.validateDepth(doc.options.limits.max_depth);
    try doc.charge(dom.nodes.len);
    try tree.nodes.ensureTotalCapacityPrecise(scratch, dom.nodes.len);
    for (dom.nodes) |n| {
        try doc.options.limits.check();
        const kind: html.Node.Kind = switch (n.kind) {
            .document, .template_content => .root,
            .doctype => .doctype,
            .comment => .comment,
            .text => .{ .text = .normal },
            .element => blk: {
                const start = tree.attrs.items.len;
                try tree.attrs.appendSlice(scratch, n.attributes);
                break :blk .{ .element = .{
                    .tag = html.Tag.fromName(n.name),
                    .leading_newline = false,
                    .attrs_start = start,
                    .attrs_end = tree.attrs.items.len,
                } };
            },
        };
        tree.nodes.appendAssumeCapacity(.{
            .kind = kind,
            .first = n.first_child,
            .next = n.next_sibling,
            .namespace = n.namespace,
            .span = n.span orelse .{ .start = 0, .end = 0 },
            .implied = n.span == null,
            .unsafe_slice = n.unsafe_slice,
        });
    }
    var mapper: Mapper = .{ .doc = doc, .scratch = scratch, .tree = tree, .dom = dom };
    if (doc.options.retain_html) _ = fidelity.flagLosses(&mapper.tree, 0);
    var flow: Flow = .{ .parent = .root };
    try mapper.mapChildren(0, &flow, .none);
    // No source range can be inferred for generated or merged text.
    for (doc.nodes.items) |*node| {
        if (node.span) |s| if (s.start >= s.end) {
            node.span = null;
        };
    }
}

const Flow = struct {
    parent: ast.NodeId,
    direct: bool = false,
    paragraph: ast.NodeId = .none,
    last_owner: ast.NodeId = .none,
    pending: ?Pending = null,
    skip_input: usize = html.none,

    const Pending = ast.Span;

    fn boundary(self: *Flow) void {
        self.paragraph = .none;
        self.last_owner = .none;
        self.pending = null;
    }
};

const Mapper = struct {
    doc: *ast.Document,
    tree: html.Tree,
    dom: ?*const Dom = null,
    scratch: std.mem.Allocator,
    text_buffer: std.ArrayList(u8) = .empty,
    inline_buffer: std.ArrayList(u8) = .empty,

    fn add(self: *Mapper, parent: ast.NodeId, data: ast.Data, span: ast.Span) !ast.NodeId {
        if (data == .code_span) {
            const previous = self.doc.node(parent).last_child;
            if (previous != .none and self.doc.node(previous).data == .code_span)
                try self.doc.loss(.merged_boundary, span);
        }
        return ast.addSpanned(self.doc, parent, data, span);
    }

    fn inlineParent(
        self: *Mapper,
        flow: *Flow,
        container: ast.NodeId,
        span: ast.Span,
    ) !ast.NodeId {
        if (container != .none) return container;
        if (flow.direct) return flow.parent;
        if (flow.paragraph == .none) {
            flow.paragraph = try self.add(flow.parent, .paragraph, span);
        } else {
            self.doc.nodeMut(flow.paragraph).span.?.end = span.end;
        }
        return flow.paragraph;
    }

    fn noteParagraphEnd(self: *Mapper, flow: *const Flow, span: ast.Span) void {
        if (flow.paragraph != .none) self.doc.nodeMut(flow.paragraph).span.?.end = span.end;
    }

    // Collapsed spaces belong where both neighboring characters are visible, not necessarily in
    // the formatting element that contained the source whitespace. This avoids trailing spaces
    // inside emphasis and leading spaces inside links when serializing back to Markdown.
    fn flushSpace(self: *Mapper, flow: *Flow, parent: ast.NodeId) !void {
        const pending = flow.pending orelse return;
        flow.pending = null;
        var previous = flow.last_owner;
        if (previous == .none) return;
        var ancestor = parent;
        var before: ast.NodeId = .none;
        // Inline owners precede their children in allocation order, even when a space is
        // inserted before a wrapper. Ascend the two paths to their common parent.
        while (ancestor != previous) {
            if (ancestor.index() > previous.index()) {
                before = ancestor;
                ancestor = self.doc.node(ancestor).parent;
            } else {
                previous = self.doc.node(previous).parent;
            }
        }
        const id = try self.doc.create(.{ .text = " " });
        self.doc.nodeMut(id).span = pending;
        if (before == .none) {
            try self.doc.appendChild(ancestor, id);
        } else {
            try self.doc.insertBefore(before, id);
        }
    }

    fn chars(self: *Mapper, index: usize) ![]const u8 {
        if (self.dom) |dom| return dom.nodes[index].value;
        const node = self.tree.nodes.items[index];
        return self.decoded(self.doc.source[node.span.start..node.span.end], node.kind.text, false);
    }

    fn writeText(
        self: *Mapper,
        index: usize,
        flow: *Flow,
        container: ast.NodeId,
    ) !void {
        const span = self.tree.nodes.items[index].span;
        const bytes = try self.chars(index);
        const normalized = std.mem.trim(u8, bytes, spaces);
        if (normalized.len == 0) {
            if (flow.last_owner != .none and bytes.len != 0 and flow.pending == null) {
                flow.pending = span;
            }
            return;
        }
        const parent = try self.inlineParent(flow, container, span);
        if (normalized.ptr != bytes.ptr and flow.last_owner != .none and flow.pending == null) {
            flow.pending = span;
        }
        try self.flushSpace(flow, parent);
        const compact = try self.collapse(normalized);
        _ = try self.add(parent, .{ .text = try self.doc.text(compact) }, span);
        flow.last_owner = parent;
        if (normalized.ptr + normalized.len != bytes.ptr + bytes.len) {
            flow.pending = span;
        }
    }

    fn collapse(self: *Mapper, bytes: []const u8) ![]const u8 {
        for (bytes, 0..) |byte, index| {
            if (!html.isSpace(byte)) continue;
            if (byte == ' ' and (index + 1 == bytes.len or !html.isSpace(bytes[index + 1]))) {
                continue;
            }
            self.inline_buffer.clearRetainingCapacity();
            try self.inline_buffer.appendSlice(self.scratch, bytes[0..index]);
            var pending = false;
            for (bytes[index..]) |current| {
                if (html.isSpace(current)) {
                    pending = true;
                    continue;
                }
                if (pending) try self.inline_buffer.append(self.scratch, ' ');
                pending = false;
                try self.inline_buffer.append(self.scratch, current);
            }
            return self.inline_buffer.items;
        }
        return bytes;
    }

    fn decoded(
        self: *Mapper,
        bytes: []const u8,
        mode: html.TextMode,
        attribute: bool,
    ) ![]const u8 {
        return decode(self.scratch, &self.text_buffer, bytes, mode, attribute);
    }

    fn attr(self: *Mapper, el: html.Element, name: []const u8) !?[]const u8 {
        const value = self.tree.attr(el, name) orelse return null;
        if (self.dom != null) return value;
        return try self.decoded(value, .normal, true);
    }

    fn alertTitle(self: *Mapper, index: usize) !?[]const u8 {
        const node = self.tree.nodes.items[index];
        if (node.kindTag() != .p or node.first == html.none) return null;
        const el = node.kind.element;
        if (el.attrs_end - el.attrs_start != 1 or
            !std.mem.eql(u8, self.tree.attr(el, "class") orelse "", "alert-title")) return null;
        const child = self.tree.nodes.items[node.first];
        if (child.kind != .text or child.next != html.none) return null;
        const title = try self.chars(node.first);
        if (title.len == 0 or std.mem.findAny(u8, title, "\r\n") != null) return null;
        return try self.doc.text(title);
    }

    fn mapChildren(
        self: *Mapper,
        index: usize,
        flow: *Flow,
        container: ast.NodeId,
    ) anyerror!void {
        var child = self.tree.nodes.items[index].first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            try self.mapNode(child, flow, container);
        }
    }

    fn mapNode(self: *Mapper, index: usize, flow: *Flow, container: ast.NodeId) anyerror!void {
        if (index == flow.skip_input) return;
        const node = self.tree.nodes.items[index];
        switch (node.kind) {
            .root => unreachable,
            .comment, .doctype => return self.unsupported(index, flow, container),
            .text => return self.writeText(index, flow, container),
            .element => |el| {
                const tag = el.tag;
                if (tag.discarded()) {
                    if (self.doc.options.conversion != .semantic and !node.implied)
                        try self.doc.loss(.discarded, node.span);
                    return;
                }
                if (!node.implied and !node.unsafe_slice and node.namespace == .html) {
                    for (self.doc.options.plugins) |p| {
                        const map = p.map_html orelse continue;
                        const mapped = try map(p.context, .{
                            .name = node.name(self.doc.source),
                            .attributes = self.tree.attrs.items[el.attrs_start..el.attrs_end],
                            .source = self.doc.source[node.span.start..node.span.end],
                        }) orelse continue;
                        const data = try @import("../hooks.zig").stable(self.doc, mapped.data);
                        if (mapped.block) {
                            if (container != .none or flow.direct) return error.InvalidMapping;
                            flow.boundary();
                            const id = try self.add(flow.parent, data, node.span);
                            if (mapped.children) {
                                var body: Flow = .{
                                    .parent = id,
                                    .direct = data == .paragraph or data == .heading,
                                };
                                try self.mapChildren(index, &body, .none);
                            }
                        } else if (mapped.children) {
                            try self.wrapInline(index, flow, container, data);
                        } else {
                            _ = try self.inlineAtom(flow, container, data, node.span);
                        }
                        return;
                    }
                }
                if (node.namespace != .html or (node.retain and !node.implied and
                    tag != .html and tag != .body and !node.unsafe_slice))
                    return self.unsupported(index, flow, container);
                try fidelity.checkAttributes(self.doc, &self.tree, el, node.span);
                switch (tag) {
                    .dl => {
                        if (!self.doc.options.extensions.definition_lists or flow.direct or
                            container != .none or !try self.definitionList(index, flow))
                            return self.unsupported(index, flow, container);
                    },
                    .div => {
                        if (self.doc.options.extensions.containers and !flow.direct and
                            container == .none)
                        {
                            if (try self.attr(el, "class")) |name| {
                                if (fidelity.validContainer(name)) {
                                    flow.boundary();
                                    const stable = try self.doc.text(name);
                                    var kind = ast.Data{ .container = stable };
                                    var first = node.first;
                                    while (first != html.none and try self.ignorable(first))
                                        first = self.tree.nodes.items[first].next;
                                    var skip: usize = html.none;
                                    if (first != html.none) {
                                        if (try self.alertTitle(first)) |title| {
                                            kind = .{ .alert = .{
                                                .name = stable,
                                                .title = title,
                                            } };
                                            skip = first;
                                        }
                                    }
                                    const id = try self.add(flow.parent, kind, node.span);
                                    var nested = Flow{ .parent = id, .skip_input = skip };
                                    return self.mapChildren(index, &nested, .none);
                                }
                            }
                        }
                        if (!flow.direct and container == .none) flow.boundary();
                        try self.mapChildren(index, flow, container);
                        if (!flow.direct and container == .none) flow.boundary();
                    },
                    .html,
                    .body,
                    .address,
                    .article,
                    .aside,
                    .figcaption,
                    .figure,
                    .footer,
                    .header,
                    .hgroup,
                    .main,
                    .nav,
                    .search,
                    .section,
                    => {
                        if (tag == .figure or tag == .figcaption)
                            try self.doc.loss(.element, node.span);
                        if (container == .none and !flow.direct) flow.boundary();
                        try self.mapChildren(index, flow, container);
                        if (container == .none and !flow.direct) flow.boundary();
                    },
                    .span => try self.mapChildren(index, flow, container),
                    .p,
                    .h1,
                    .h2,
                    .h3,
                    .h4,
                    .h5,
                    .h6,
                    .blockquote,
                    .pre,
                    .hr,
                    .ol,
                    .ul,
                    .menu,
                    .table,
                    .xmp,
                    .plaintext,
                    => {
                        if (container != .none or flow.direct) {
                            return self.unsupported(index, flow, container);
                        }
                        try self.mapBlock(index, el, flow);
                    },
                    .a => {
                        const href = (try self.attr(el, "href")) orelse
                            return self.mapChildren(index, flow, container);
                        const destination = try self.doc.text(std.mem.trim(u8, href, spaces));
                        const opts = &self.doc.options;
                        if (!safeUrl(opts.url_policy, opts.html.unsafe_urls, destination))
                            try self.doc.loss(.unsafe_url, node.span);
                        const title = if (try self.attr(el, "title")) |value|
                            try self.doc.text(value)
                        else
                            null;
                        if (self.doc.options.extensions.wiki_links and title == null and
                            std.mem.eql(u8, self.tree.attr(el, "class") orelse "", "wiki-link"))
                        {
                            const data = ast.Data{ .wiki_link = destination };
                            return self.wrapInline(index, flow, container, data);
                        }
                        try self.wrapInline(index, flow, container, .{ .link = .{
                            .destination = destination,
                            .title = title,
                        } });
                    },
                    .img => {
                        const src = (try self.attr(el, "src")) orelse
                            return self.unsupported(index, flow, container);
                        const destination = try self.doc.text(std.mem.trim(u8, src, spaces));
                        const opts = &self.doc.options;
                        if (!safeUrl(opts.url_policy, opts.html.unsafe_urls, destination))
                            try self.doc.loss(.unsafe_url, node.span);
                        const title = if (try self.attr(el, "title")) |value|
                            try self.doc.text(value)
                        else
                            null;
                        const id = try self.inlineAtom(flow, container, .{ .image = .{
                            .destination = destination,
                            .title = title,
                        } }, node.span);
                        if (try self.attr(el, "alt")) |value| {
                            if (value.len != 0) {
                                const alt = try self.collapse(std.mem.trim(u8, value, spaces));
                                _ = try self.add(
                                    id,
                                    .{ .text = try self.doc.text(alt) },
                                    node.span,
                                );
                            }
                        }
                    },
                    .mark, .sup, .sub => {
                        const ext = self.doc.options.extensions;
                        const kind: ?ast.Data = switch (tag) {
                            .mark => if (ext.highlight) .highlight else null,
                            .sup => if (ext.superscript) .superscript else null,
                            else => if (ext.subscript) .subscript else null,
                        };
                        if (kind == null) return self.unsupported(index, flow, container);
                        try self.wrapInline(index, flow, container, kind.?);
                    },
                    .b, .strong => try self.wrapInline(index, flow, container, .strong),
                    .em, .i => try self.wrapInline(index, flow, container, .emphasis),
                    .s, .strike, .del => {
                        if (!self.doc.options.extensions.strikethrough) {
                            return self.unsupported(index, flow, container);
                        }
                        try self.wrapInline(index, flow, container, .strikethrough);
                    },
                    .code => try self.inlineCode(index, el, flow, container),
                    .br => {
                        const owner = self.doc.node(flow.parent).data;
                        if (owner == .heading and owner.heading > 2) {
                            // Setext headings support breaks, ATX-only levels do not.
                            try self.doc.warn(.lossy_conversion, node.span);
                            if (flow.last_owner != .none) flow.pending = node.span;
                            return;
                        }
                        flow.pending = null;
                        const parent = try self.inlineParent(flow, container, node.span);
                        _ = try self.add(parent, .hard_break, node.span);
                        flow.last_owner = .none;
                    },
                    else => try self.unsupported(index, flow, container),
                }
            },
        }
    }

    fn inlineCode(
        self: *Mapper,
        index: usize,
        el: html.Element,
        flow: *Flow,
        container: ast.NodeId,
    ) !void {
        var literal: std.ArrayList(u8) = .empty;
        try self.collectLiteral(index, &literal);
        if (literal.items.len == 0) return;

        const span = self.tree.nodes.items[index].span;
        if (self.doc.options.extensions.math) {
            const classes = self.tree.attr(el, "class") orelse "";
            const display = std.mem.eql(u8, classes, "language-math math-display");
            if (display or std.mem.eql(u8, classes, "language-math math-inline")) {
                const value = try self.doc.text(literal.items);
                const math: ast.Data = if (display)
                    .{ .math_block = value }
                else
                    .{ .math = value };
                _ = try self.inlineAtom(flow, container, math, span);
                return;
            }
        }

        // A physical line break would split a table row or terminate an ATX heading.
        if (std.mem.findAny(u8, literal.items, "\r\n") != null) {
            try self.doc.warn(.lossy_conversion, span);
            for (literal.items) |*c| {
                if (c.* == '\n' or c.* == '\r') c.* = ' ';
            }
        }
        const value = try self.doc.text(literal.items);
        _ = try self.inlineAtom(flow, container, .{ .code_span = value }, span);
    }

    fn inlineAtom(
        self: *Mapper,
        flow: *Flow,
        container: ast.NodeId,
        data: ast.Data,
        span: ast.Span,
    ) !ast.NodeId {
        const parent = try self.inlineParent(flow, container, span);
        try self.flushSpace(flow, parent);
        flow.last_owner = parent;
        return self.add(parent, data, span);
    }

    fn wrapInline(
        self: *Mapper,
        index: usize,
        flow: *Flow,
        container: ast.NodeId,
        data: ast.Data,
    ) anyerror!void {
        const span = self.tree.nodes.items[index].span;
        const old_paragraph = flow.paragraph;
        const parent = try self.inlineParent(flow, container, span);
        const id = try self.add(parent, data, span);
        try self.mapChildren(index, flow, id);
        self.noteParagraphEnd(flow, span);
        const previous = self.doc.node(id).prev;
        if (previous != .none and data != .link and data != .wiki_link and
            data != .emphasis and data != .strong and
            std.meta.activeTag(self.doc.node(previous).data) == std.meta.activeTag(data))
            try self.doc.loss(.merged_boundary, span);
        if (self.doc.node(id).first_child == .none) {
            // An empty link is representable. Empty formatting is not.
            if (data == .link) {
                try self.flushSpace(flow, id);
                flow.last_owner = parent;
                return;
            }
            self.doc.detach(id);
            if (old_paragraph == .none and flow.paragraph != .none and
                self.doc.node(flow.paragraph).first_child == .none)
            {
                self.doc.detach(flow.paragraph);
                flow.boundary();
            }
        }
    }

    fn mapBlock(self: *Mapper, index: usize, el: html.Element, flow: *Flow) anyerror!void {
        const span = self.tree.nodes.items[index].span;
        flow.boundary();
        if (el.tag.headingLevel()) |level| {
            const id = try self.add(flow.parent, .{ .heading = level }, span);
            if (self.doc.options.extensions.attributes) {
                var attrs: ast.Attributes = .{};
                if (try self.attr(el, "id")) |name| {
                    if (ast.Attributes.valid(name)) {
                        attrs.id = try self.doc.text(name);
                    } else try self.doc.loss(.attribute, span);
                }
                if (try self.attr(el, "class")) |class_list| {
                    var classes = std.mem.tokenizeAny(u8, class_list, spaces);
                    var names: std.ArrayList(u8) = .empty;
                    while (classes.next()) |name| {
                        if (!ast.Attributes.valid(name)) {
                            try self.doc.loss(.attribute, span);
                            continue;
                        }
                        if (names.items.len > 0) try names.append(self.scratch, ' ');
                        try names.appendSlice(self.scratch, name);
                    }
                    attrs.classes = names.items;
                }
                try self.doc.setAttributes(id, attrs);
            }
            var contents: Flow = .{ .parent = id, .direct = true };
            try self.mapChildren(index, &contents, .none);
            return;
        }
        switch (el.tag) {
            .p => {
                const id = try self.add(flow.parent, .paragraph, span);
                var contents: Flow = .{
                    .parent = id,
                    .direct = true,
                    .skip_input = flow.skip_input,
                };
                try self.mapChildren(index, &contents, .none);
            },
            .blockquote => {
                const id = try self.add(flow.parent, .block_quote, span);
                var contents: Flow = .{ .parent = id };
                try self.mapChildren(index, &contents, .none);
            },
            .pre, .xmp, .plaintext => try self.codeBlock(index, el, flow.parent),
            .hr => _ = try self.add(flow.parent, .thematic_break, span),
            .ol, .ul, .menu => try self.list(index, el, flow.parent),
            .table => {
                if (!self.doc.options.extensions.table or !(try self.table(index, flow.parent))) {
                    try self.unsupported(index, flow, .none);
                }
            },
            else => unreachable,
        }
    }

    fn unsupported(
        self: *Mapper,
        index: usize,
        flow: *Flow,
        container: ast.NodeId,
    ) anyerror!void {
        const node = self.tree.nodes.items[index];
        const block = (node.kindTag().isBlock() or node.kind == .doctype or
            (node.kind == .comment and flow.paragraph == .none)) and
            container == .none and !flow.direct;
        try self.doc.warn(.unsupported_html, node.span);
        const policy = self.doc.options.unsupported_html;
        switch (if (self.doc.options.retain_html and policy == .unwrap) .preserve else policy) {
            .reject => return error.UnsupportedHtml,
            .drop => return,
            .preserve => {
                // Preserving a surrounding source slice must not reintroduce a discarded subtree.
                if (!node.unsafe_slice and !node.implied) {
                    const source = self.doc.source[node.span.start..node.span.end];
                    const raw = if (self.doc.options.retain_html)
                        source
                    else
                        try self.doc.text(try self.decoded(source, .literal, false));
                    if (block) {
                        flow.boundary();
                        _ = try self.add(flow.parent, .{ .html_block = raw }, node.span);
                    } else {
                        _ = try self.inlineAtom(
                            flow,
                            container,
                            .{ .html_inline = raw },
                            node.span,
                        );
                    }
                    return;
                }
                try self.doc.warn(.lossy_conversion, node.span);
            },
            .unwrap => {},
        }
        if (block) flow.boundary();
        try self.mapChildren(index, flow, container);
        if (block) flow.boundary();
    }

    fn collectLiteral(self: *Mapper, index: usize, out: *std.ArrayList(u8)) anyerror!void {
        const node = self.tree.nodes.items[index];
        switch (node.kind) {
            .text => {
                const text = try self.chars(index);
                try out.appendSlice(self.scratch, text);
            },
            .comment, .doctype => {},
            .element, .root => {
                if (node.kindTag().discarded()) return;
                if (node.kindTag() == .br) try out.append(self.scratch, '\n');
                var child = node.first;
                while (child != html.none) : (child = self.tree.nodes.items[child].next) {
                    try self.collectLiteral(child, out);
                }
            },
        }
    }

    fn codeBlock(self: *Mapper, index: usize, el: html.Element, parent: ast.NodeId) !void {
        const node = self.tree.nodes.items[index];
        var literal: std.ArrayList(u8) = .empty;
        try self.collectLiteral(index, &literal);
        var bytes = literal.items;
        if (el.tag == .pre and el.leading_newline and bytes.len != 0 and bytes[0] == '\n') {
            bytes = bytes[1..];
        }
        var info: ?[]const u8 = null;
        var child = node.first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const candidate = self.tree.nodes.items[child];
            if (try self.ignorable(child)) continue;
            if (candidate.kindTag() == .code) {
                const classes = self.tree.attr(candidate.kind.element, "class") orelse "";
                if (self.doc.options.extensions.math and
                    std.mem.eql(u8, classes, "language-math math-display"))
                {
                    _ = try self.add(
                        parent,
                        .{ .math_block = try self.doc.text(bytes) },
                        node.span,
                    );
                    return;
                }
                info = try self.language(candidate.kind.element);
            }
            break;
        }
        if (info == null) info = try self.language(el);
        _ = try self.add(parent, .{ .code_block = .{
            .info = info orelse "",
            .literal = try self.doc.text(bytes),
        } }, node.span);
    }

    fn language(self: *Mapper, el: html.Element) !?[]const u8 {
        const classes = (try self.attr(el, "class")) orelse return null;
        var tokens = std.mem.tokenizeAny(u8, classes, spaces);
        while (tokens.next()) |token| {
            for ([_][]const u8{ "language-", "lang-" }) |prefix| {
                if (std.mem.startsWith(u8, token, prefix) and token.len > prefix.len) {
                    const info = token[prefix.len..];
                    // Avoid creating a multi-token or syntactically unsafe fence info string.
                    for (info) |byte| {
                        if (!std.ascii.isAlphanumeric(byte) and
                            std.mem.findScalar(u8, "_+-.#", byte) == null)
                            break;
                    } else return try self.doc.text(info);
                }
            }
        }
        return null;
    }

    fn ignorable(self: *Mapper, index: usize) !bool {
        const node = self.tree.nodes.items[index];
        if (node.kindTag().discarded()) return true;
        return switch (node.kind) {
            .text => blk: {
                const text = try self.chars(index);
                break :blk std.mem.trim(u8, text, spaces).len == 0;
            },
            else => false,
        };
    }

    fn list(self: *Mapper, index: usize, el: html.Element, parent: ast.NodeId) anyerror!void {
        const source = self.tree.nodes.items[index];
        const ordered = el.tag == .ol;
        var start: u32 = 1;
        if (ordered) {
            if (try self.attr(el, "start")) |value| {
                const digits = std.mem.trim(u8, value, spaces);
                // Markdown ordered markers have at most nine decimal digits.
                start = htmlListStart(digits) orelse blk: {
                    try self.doc.warn(.lossy_conversion, source.span);
                    break :blk 1;
                };
            }
            if (self.tree.attr(el, "reversed") != null) {
                try self.doc.warn(.lossy_conversion, source.span);
            }
        }
        const id = try self.add(
            parent,
            .{ .list = .{ .ordered = ordered, .start = start } },
            source.span,
        );
        var loose = false;
        var child = source.first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const item_source = self.tree.nodes.items[child];
            if (try self.ignorable(child)) continue;
            var item: ast.Item = .{};
            var skip: usize = html.none;
            if (item_source.kindTag() == .li and self.doc.options.extensions.task_list) {
                if (try self.leadingCheckbox(child)) |checkbox| {
                    skip = checkbox;
                    item.checked = self.tree.attr(
                        self.tree.nodes.items[checkbox].kind.element,
                        "checked",
                    ) != null;
                }
            }
            const item_id = try self.add(id, .{ .list_item = item }, item_source.span);
            var contents: Flow = .{ .parent = item_id, .skip_input = skip };
            if (item_source.kindTag() == .li) {
                if (ordered) {
                    if (try self.attr(item_source.kind.element, "value")) |raw| {
                        const val = if (self.doc.options.extensions.attributes)
                            std.fmt.parseInt(i32, std.mem.trim(u8, raw, spaces), 10) catch null
                        else
                            null;
                        if (val == null) try self.doc.loss(.attribute, item_source.span);
                        self.doc.nodeMut(item_id).data.list_item.value = val;
                    }
                }
                if (!loose and self.hasDirectParagraph(child)) loose = true;
                try self.mapChildren(child, &contents, .none);
            } else {
                try self.doc.warn(.malformed_html, item_source.span);
                try self.mapNode(child, &contents, .none);
            }
            if (!loose and self.hasSeparatedItemParagraphs(item_id)) loose = true;
        }
        self.doc.nodeMut(id).data.list.tight = !loose;
    }

    fn hasDirectParagraph(self: *const Mapper, index: usize) bool {
        var child = self.tree.nodes.items[index].first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            if (self.tree.nodes.items[child].kindTag() == .p) return true;
        }
        return false;
    }

    fn hasSeparatedItemParagraphs(self: *const Mapper, item: ast.NodeId) bool {
        var child = self.doc.node(item).first_child;
        var seen = false;
        while (child != .none) : (child = self.doc.node(child).next) {
            if (self.doc.node(child).data != .paragraph) continue;
            if (seen) return true;
            seen = true;
        }
        return false;
    }

    fn leadingCheckbox(self: *Mapper, index: usize) anyerror!?usize {
        var child = self.tree.nodes.items[index].first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const node = self.tree.nodes.items[child];
            if (try self.ignorable(child)) continue;
            return switch (node.kindTag()) {
                .p, .span, .div => self.leadingCheckbox(child),
                .input => blk: {
                    const kind = (try self.attr(node.kind.element, "type")) orelse break :blk null;
                    break :blk if (std.ascii.eqlIgnoreCase(kind, "checkbox")) child else null;
                },
                else => null,
            };
        }
        return null;
    }

    fn table(self: *Mapper, index: usize, parent: ast.NodeId) anyerror!bool {
        var rows: std.ArrayList(usize) = .empty;
        var explicit_head = false;
        const node = self.tree.nodes.items[index];
        var child = node.first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const section = self.tree.nodes.items[child];
            switch (section.kindTag()) {
                .tr => try rows.append(self.scratch, child),
                .thead, .tbody, .tfoot => {
                    if (section.kindTag() == .thead) {
                        if (explicit_head or rows.items.len != 0) return false;
                        explicit_head = true;
                    }
                    const start = rows.items.len;
                    var row = section.first;
                    while (row != html.none) : (row = self.tree.nodes.items[row].next) {
                        const row_node = self.tree.nodes.items[row];
                        if (try self.ignorable(row)) continue;
                        if (row_node.kindTag() != .tr) return false;
                        try rows.append(self.scratch, row);
                    }
                    if (section.kindTag() == .thead and rows.items.len - start != 1) return false;
                },
                else => if (!(try self.ignorable(child))) return false,
            }
        }
        if (rows.items.len == 0) return false;
        var aligns: std.ArrayList(ast.Align) = .empty;
        var header_cells = true;
        var alignment_conflict = false;
        for (rows.items, 0..) |row, row_number| {
            var col: usize = 0;
            var cell_idx = self.tree.nodes.items[row].first;
            while (cell_idx != html.none) : (cell_idx = self.tree.nodes.items[cell_idx].next) {
                const cell = self.tree.nodes.items[cell_idx];
                if (try self.ignorable(cell_idx)) continue;
                if (cell.kindTag() != .td and cell.kindTag() != .th) return false;
                const el = cell.kind.element;
                if (try self.attr(el, "colspan")) |value| {
                    if (!std.mem.eql(u8, std.mem.trim(u8, value, spaces), "1")) return false;
                }
                if (try self.attr(el, "rowspan")) |value| {
                    if (!std.mem.eql(u8, std.mem.trim(u8, value, spaces), "1")) return false;
                }
                if (!self.tableInline(cell_idx)) return false;
                const alignment = try self.cellAlignment(el);
                if (row_number == 0) {
                    try aligns.append(self.scratch, alignment);
                    header_cells = header_cells and cell.kindTag() == .th;
                } else {
                    if (col >= aligns.items.len) return false;
                    if (cell.kindTag() == .th) return false;
                    if (aligns.items[col] == .none) {
                        aligns.items[col] = alignment;
                    } else if (alignment != .none and aligns.items[col] != alignment) {
                        alignment_conflict = true;
                    }
                }
                col += 1;
            }
            if (col == 0 or col != aligns.items.len) return false;
        }
        if ((!header_cells and !explicit_head) or alignment_conflict) {
            try self.doc.warn(.lossy_conversion, node.span);
        }
        const id = try self.add(parent, .table, node.span);
        for (rows.items) |row| {
            const row_node = self.tree.nodes.items[row];
            const row_id = try self.add(id, .table_row, row_node.span);
            var col: usize = 0;
            var cell_idx = row_node.first;
            while (cell_idx != html.none) : (cell_idx = self.tree.nodes.items[cell_idx].next) {
                const cell = self.tree.nodes.items[cell_idx];
                if (cell.kindTag() != .td and cell.kindTag() != .th) continue;
                const cell_id = try self.add(
                    row_id,
                    .{ .table_cell = aligns.items[col] },
                    cell.span,
                );
                var contents: Flow = .{ .parent = cell_id, .direct = true };
                try self.mapChildren(cell_idx, &contents, .none);
                col += 1;
            }
        }
        return true;
    }

    // Terms stay inline. A definition may contain nested block content.
    fn definitionList(self: *Mapper, index: usize, flow: *Flow) !bool {
        const node = self.tree.nodes.items[index];
        var child = node.first;
        var last: html.Tag = .unknown;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const entry = self.tree.nodes.items[child];
            if (try self.ignorable(child)) continue;
            switch (entry.kindTag()) {
                .dt => if (last == .dt) return false,
                .dd => if (last == .unknown) return false,
                else => return false,
            }
            if (entry.first == html.none or (entry.kindTag() == .dt and !self.tableInline(child)))
                return false;
            last = entry.kindTag();
        }
        if (last != .dd) return false;
        flow.boundary();
        const list_id = try self.add(flow.parent, .definition_list, node.span);
        child = node.first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const entry = self.tree.nodes.items[child];
            if (try self.ignorable(child)) continue;
            const kind: ast.Data = if (entry.kindTag() == .dt) .term else .definition;
            const id = try self.add(list_id, kind, entry.span);
            var nested = Flow{ .parent = id, .direct = self.tableInline(child) };
            try self.mapChildren(child, &nested, .none);
        }
        return true;
    }

    fn tableInline(self: *const Mapper, index: usize) bool {
        var child = self.tree.nodes.items[index].first;
        while (child != html.none) : (child = self.tree.nodes.items[child].next) {
            const node = self.tree.nodes.items[child];
            if (node.kindTag().discarded()) continue;
            // A hard break would write an actual line ending and break the table row.
            if (node.kindTag().isBlock() or node.kindTag() == .br or !self.tableInline(child)) {
                return false;
            }
        }
        return true;
    }

    fn cellAlignment(self: *Mapper, el: html.Element) !ast.Align {
        if (try self.attr(el, "style")) |style| {
            var declarations = std.mem.splitScalar(u8, style, ';');
            var alignment: ast.Align = .none;
            while (declarations.next()) |declaration| {
                const separator = std.mem.findScalar(u8, declaration, ':') orelse continue;
                const name = std.mem.trim(u8, declaration[0..separator], spaces);
                if (!std.ascii.eqlIgnoreCase(name, "text-align")) continue;
                const value = declaration[separator + 1 ..];
                const important = std.mem.findScalar(u8, value, '!') orelse value.len;
                const value_align = parseAlign(value[0..important]);
                if (value_align != .none) alignment = value_align;
            }
            if (alignment != .none) return alignment;
        }
        return if (try self.attr(el, "align")) |value| parseAlign(value) else .none;
    }
};

const spaces = " \t\n\r\x0c";

fn parseAlign(value: []const u8) ast.Align {
    const trimmed = std.mem.trim(u8, value, spaces);
    if (std.ascii.eqlIgnoreCase(trimmed, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(trimmed, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(trimmed, "right")) return .right;
    return .none;
}

fn htmlListStart(bytes: []const u8) ?u32 {
    var cursor: usize = 0;
    if (bytes.len != 0 and bytes[0] == '+') cursor += 1;
    const first = cursor;
    var start: u32 = 0;
    while (cursor < bytes.len and std.ascii.isDigit(bytes[cursor])) : (cursor += 1) {
        if (start >= 100_000_000) return null;
        start = start * 10 + (bytes[cursor] - '0');
    }
    return if (cursor == first) null else start;
}
