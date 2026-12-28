//! Compare source and replayed trees in sibling order. Ignore attribute order
//! and whitespace-only children of selected structural containers. Compare
//! all other text exactly, including spacing within paragraphs and code.

const std = @import("std");
const ast = @import("ast/document.zig");
const dom = @import("html/document.zig");
const HtmlDocument = dom.HtmlDocument;
const Node = HtmlDocument.Node;
const none = HtmlDocument.none;
const Slice = []const u8;

pub fn compare(doc: *ast.Document, replayed: Slice) !void {
    const options = doc.options;
    var source = try dom.parse(doc.allocator, doc.source, options);
    defer source.deinit();
    return compareTree(doc, &source, replayed);
}

pub fn compareTree(doc: *ast.Document, source: *const HtmlDocument, replayed: Slice) !void {
    var output = if (source.context) |context|
        try dom.parseFragment(doc.allocator, replayed, context, doc.options)
    else
        try dom.parse(doc.allocator, replayed, doc.options);
    defer output.deinit();
    if ((source.public_id == null) != (output.public_id == null) or
        (source.public_id != null and !std.mem.eql(u8, source.public_id.?, output.public_id.?)) or
        (source.system_id == null) != (output.system_id == null) or
        (source.system_id != null and !std.mem.eql(u8, source.system_id.?, output.system_id.?)))
        try doc.loss(.changed_attributes, doc.root.span);
    var audit: Audit = .{ .doc = doc, .source = source.nodes, .output = output.nodes };
    try audit.children(0, 0);
}

fn layout(parent: Node) bool {
    if (parent.namespace != .html) return false;
    const tags = comptime std.StaticStringMap(void).initComptime(.{
        .{"html"},  .{"head"},  .{"body"}, .{"ul"},         .{"ol"}, .{"table"}, .{"thead"},
        .{"tbody"}, .{"tfoot"}, .{"tr"},   .{"blockquote"}, .{"dl"},
    });
    return parent.kind == .document or tags.has(parent.name);
}

fn skip(nodes: []const Node, id: usize, structural: bool) usize {
    var cursor = id;
    if (structural) {
        while (cursor != none) {
            const n = nodes[cursor];
            if (n.kind != .text or std.mem.trim(u8, n.value, " \t\n\r\x0c").len != 0) break;
            cursor = n.next_sibling;
        }
    }
    return cursor;
}

const Audit = struct {
    doc: *ast.Document,
    source: []const Node,
    output: []const Node,

    fn sameAttributes(self: *Audit, a: Node, b: Node) !bool {
        if (a.attributes.len != b.attributes.len) return false;
        if (a.attributes.len == 0) return true;
        var names: std.StringHashMapUnmanaged(Slice) = .empty;
        defer names.deinit(self.doc.allocator);
        for (a.attributes) |attr| try names.put(self.doc.allocator, attr.name, attr.value);
        for (b.attributes) |attr| {
            const value = names.get(attr.name) orelse return false;
            if (!std.mem.eql(u8, value, attr.value)) return false;
        }
        return true;
    }

    fn children(self: *Audit, a: usize, b: usize) !void {
        const structural = layout(self.source[a]);
        var left = skip(self.source, self.source[a].first_child, structural);
        var right = skip(self.output, self.output[b].first_child, structural);
        // Pair siblings by position. A mismatched element represents one
        // structural loss, so descending into unrelated children would
        // produce misleading text and attribute reports.
        while (left != none or right != none) {
            if (left == none) {
                try self.doc.loss(.extra_node, self.source[a].span);
                right = skip(self.output, self.output[right].next_sibling, structural);
                continue;
            }
            const original = left;
            const node = self.source[left];
            left = skip(self.source, node.next_sibling, structural);
            if (right == none) {
                try self.doc.loss(.missing_node, node.span);
                continue;
            }
            const actual = self.output[right];
            const target = right;
            right = skip(self.output, actual.next_sibling, structural);
            if (node.kind != actual.kind or node.namespace != actual.namespace or
                !std.mem.eql(u8, node.name, actual.name))
            {
                try self.doc.loss(.changed_structure, node.span);
                continue;
            }
            if (!try self.sameAttributes(node, actual))
                try self.doc.loss(.changed_attributes, node.span);
            if (!std.mem.eql(u8, node.value, actual.value))
                try self.doc.loss(.changed_text, node.span);
            if (node.first_child != none or actual.first_child != none)
                try self.children(original, target);
        }
    }
};
