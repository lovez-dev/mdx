//! Decide which original elements must survive conversion and report
//! attributes that have no representation in the selected Markdown dialect.

const std = @import("std");
const ast = @import("../ast/document.zig");
const html = @import("tree.zig");

// Attribute-bearing descendants of lists and tables may never visit
// mapNode. Retain their enclosing source as a unit in that case.
pub fn flagLosses(tree: *const html.Tree, index: usize) bool {
    const node = &tree.nodes.items[index];
    var loss = switch (node.kind) {
        .element => |el| el.attrs_start != el.attrs_end or el.tag == .unknown or
            node.namespace != .html or switch (el.tag) {
            .span,
            .div,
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
            .details,
            .summary,
            .dialog,
            .menu,
            .a,
            => true,
            else => false,
        },
        .comment, .doctype => true,
        else => false,
    };
    var child = node.first;
    var previous: ?html.Tag = null;
    while (child != html.none) : (child = tree.nodes.items[child].next) {
        const tag = tree.nodes.items[child].kindTag();
        // Keep a parent wrapper when Markdown lacks a second delimiter.
        if (previous == tag) switch (tag) {
            .code, .mark, .sup, .sub, .s, .strike, .del => loss = true,
            else => {},
        };
        previous = tag;
        if (flagLosses(tree, child)) loss = true;
    }
    node.retain = loss;
    return loss;
}

pub fn checkAttributes(
    doc: *ast.Document,
    tree: *const html.Tree,
    el: html.Element,
    span: ast.Span,
) !void {
    const ext = doc.options.extensions;
    for (tree.attrs.items[el.attrs_start..el.attrs_end]) |attribute| {
        const eq = std.ascii.eqlIgnoreCase;
        const name = attribute.name;
        const represented = switch (el.tag) {
            .a => eq(name, "href") or eq(name, "title") or (ext.wiki_links and
                eq(name, "class") and std.mem.eql(u8, attribute.value, "wiki-link")),
            .img => eq(name, "src") or eq(name, "title") or eq(name, "alt"),
            .ol => eq(name, "start") or eq(name, "reversed"),
            .div => ext.containers and eq(name, "class") and validContainer(attribute.value),
            .pre,
            .code,
            => eq(name, "class") and std.mem.startsWith(u8, attribute.value, "language-"),
            else => el.tag.headingLevel() != null and ext.attributes and
                (eq(name, "id") or eq(name, "class")),
        };
        if (!represented) try doc.loss(.attribute, span);
    }
}

pub fn validContainer(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}
