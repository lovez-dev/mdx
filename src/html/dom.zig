//! Read-only traversal and normalized serialization over a source-backed tree.

const std = @import("std");
const ast = @import("../ast/document.zig");
const tree = @import("tree.zig");
const Output = @import("../render/output.zig").Output;
const Writer = std.Io.Writer;
const Slice = []const u8;
const none = tree.none;

pub const Node = struct {
    kind: enum { document, template_content, doctype, comment, element, text },
    name: Slice = "",
    value: Slice = "",
    namespace: tree.Namespace = .html,
    attributes: []const tree.Attribute = &.{},
    parent: usize = none,
    first_child: usize = none,
    next_sibling: usize = none,
    /// Source order can differ from tree order after recovery. A span
    /// covers original bytes and need not serialize the current subtree.
    span: ?ast.Span = null,
    /// Script, raw text and CDATA require context-specific escaping.
    literal_text: bool = false,
    /// Attributes came from multiple start tags and cannot be edited as one.
    merged_attributes: bool = false,
    /// Retaining this range could duplicate content moved during recovery.
    unsafe_slice: bool = false,

    /// Borrow the decoded value. HTML names ignore ASCII case. Foreign
    /// names must match their adjusted spelling, including case.
    pub fn attribute(self: Node, name: Slice) ?Slice {
        for (self.attributes) |item| {
            const matches = if (self.namespace == .html)
                std.ascii.eqlIgnoreCase(item.name, name)
            else
                std.mem.eql(u8, item.name, name);
            if (matches) return item.value;
        }
        return null;
    }
};

/// Borrow the recovered nodes and the metadata needed to serialize them.
/// A fragment may inherit a foreign namespace from its context.
pub const View = struct {
    nodes: []const Node,
    public_id: ?Slice,
    system_id: ?Slice,
    context: ?tree.Context,
};

fn equal(a: Slice, b: Slice) bool {
    return std.mem.eql(u8, a, b);
}

/// Every supplied condition must match. Class matches one whitespace-separated
/// token. An attribute with a null value tests presence, including empty values.
pub const Query = struct {
    id: ?Slice = null,
    tag: ?Slice = null,
    class: ?Slice = null,
    namespace: ?tree.Namespace = null,
    attribute: ?struct { name: Slice, value: ?Slice = null } = null,

    fn matches(q: Query, n: Node) bool {
        if (n.kind != .element) return false;
        if (q.namespace) |ns| if (ns != n.namespace) return false;
        if (q.tag) |name| {
            if (n.namespace == .html) {
                if (!std.ascii.eqlIgnoreCase(n.name, name)) return false;
            } else if (!equal(n.name, name)) return false;
        }
        if (q.id) |id| if (!equal(n.attribute("id") orelse return false, id)) return false;
        if (q.class) |class| {
            var words = std.mem.tokenizeAny(
                u8,
                n.attribute("class") orelse return false,
                " \t\r\n\x0c",
            );
            while (words.next()) |word| {
                if (equal(class, word)) break;
            } else return false;
        }
        if (q.attribute) |a| {
            const actual = n.attribute(a.name) orelse return false;
            if (a.value) |v| if (!equal(actual, v)) return false;
        }
        return true;
    }
};

/// Borrows nodes and filter strings. Discard the iterator after a successful
/// document reparse, even if all previous node indices are still in bounds.
pub const Iterator = struct {
    nodes: []const Node,
    root: usize,
    cursor: usize,
    filter: Query,

    pub fn next(self: *Iterator) ?usize {
        while (self.cursor != none) {
            const id = self.cursor;
            var current = id;
            self.cursor = self.nodes[id].first_child;
            while (self.cursor == none and current != self.root) {
                self.cursor = self.nodes[current].next_sibling;
                current = self.nodes[current].parent;
            }
            if (self.filter.matches(self.nodes[id])) return id;
        }
        return null;
    }
};

pub const Mode = enum { text, inner, outer };

pub fn collect(
    doc: *const View,
    alloc: std.mem.Allocator,
    id: usize,
    mode: Mode,
    limit: usize,
) ![]u8 {
    if (id >= doc.nodes.len) return error.InvalidNode;
    var out = Writer.Allocating.init(alloc);
    defer out.deinit();
    var buf: [1024]u8 = undefined;
    var bounded = Output.init(&out.writer, &buf, limit);
    write(doc, id, mode, &bounded.writer, 0) catch |err| {
        if (bounded.exceeded) return error.OutputLimit;
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
    bounded.writer.flush() catch {
        return if (bounded.exceeded) error.OutputLimit else error.OutOfMemory;
    };
    return out.toOwnedSlice();
}

fn quoted(w: *Writer, value: Slice) !void {
    const quote: u8 = if (std.mem.findScalar(u8, value, '"') == null) '"' else '\'';
    if (std.mem.findScalar(u8, value, quote) != null) return error.InvalidDoctype;
    try w.writeByte(quote);
    try w.writeAll(value);
    try w.writeByte(quote);
}

fn write(doc: *const View, id: usize, mode: Mode, w: *Writer, depth: usize) !void {
    if (depth > ast.depth_ceiling) return error.DepthLimit;
    const n = doc.nodes[id];
    const outer = mode == .outer;
    switch (n.kind) {
        .document, .template_content => {},
        .doctype => {
            if (!outer) return;
            try w.print("<!DOCTYPE {s}", .{n.name});
            if (doc.public_id) |pub_id| {
                try w.writeAll(" PUBLIC ");
                try quoted(w, pub_id);
            }
            if (doc.system_id) |system| {
                try w.writeAll(if (doc.public_id == null) " SYSTEM " else " ");
                try quoted(w, system);
            }
            try w.writeByte('>');
            return;
        },
        .comment => {
            if (outer)
                try w.print("<!--{s}-->", .{n.value})
            else if (mode == .text and depth == 0) try w.writeAll(n.value);
            return;
        },
        .text => {
            if (mode == .inner) return;
            // Foreign CDATA becomes normal text in normalized HTML.
            const raw = n.literal_text and (if (n.parent == 0 and doc.context != null)
                doc.context.?.namespace == .html
            else
                doc.nodes[n.parent].namespace == .html);
            if (mode == .text or raw) try w.writeAll(n.value) else try escape(w, n.value, false);
            return;
        },
        .element => if (outer) {
            try w.print("<{s}", .{n.name});
            for (n.attributes) |attr| {
                try w.print(" {s}=\"", .{attr.name});
                try escape(w, attr.value, true);
                try w.writeByte('"');
            }
            try w.writeByte('>');
            if (n.namespace == .html) {
                const tag = tree.Tag.fromName(n.name);
                if (tag.isVoid()) return;
                if ((tag == .pre or tag == .listing or
                    tag == .textarea) and n.first_child != none and
                    doc.nodes[n.first_child].kind == .text and
                    std.mem.startsWith(u8, doc.nodes[n.first_child].value, "\n"))
                {
                    try w.writeByte('\n');
                }
            }
        },
    }
    var child = n.first_child;
    while (child != none) : (child = doc.nodes[child].next_sibling)
        try write(doc, child, if (mode == .text) .text else .outer, w, depth + 1);
    if (outer and n.kind == .element) try w.print("</{s}>", .{n.name});
}

fn escape(w: *Writer, input: Slice, attr: bool) !void {
    var start: usize = 0;
    for (input, 0..) |c, i| {
        const value: Slice = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '\r' => "&#13;",
            '"' => if (attr) "&quot;" else continue,
            else => continue,
        };
        try w.writeAll(input[start..i]);
        try w.writeAll(value);
        start = i + 1;
    }
    try w.writeAll(input[start..]);
}
