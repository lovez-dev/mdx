//! Text and TOC renderers share visible literals. Only the plain-text path
//! dispatches custom text renderers. The TOC uses the HTML anchor generator.

const std = @import("std");
const ast = @import("../ast/document.zig");
const Options = ast.Options;
const Writer = std.Io.Writer;

fn literal(data: ast.Data) ?[]const u8 {
    return switch (data) {
        .text, .code_span, .math, .math_block, .footnote_ref => |s| s,
        .code_block => |code| code.literal,
        .custom => |c| c.literal,
        .alert => |v| v.title,
        .emoji => |v| v.value,
        .citation => |v| v,
        .soft_break, .hard_break => "\n",
        else => null,
    };
}

pub fn render(doc: *const ast.Document, writer: *Writer, options: Options) !void {
    var it = doc.walk();
    // Defer separators until the next visible item so hidden or empty
    // blocks do not leave trailing line breaks.
    var separator: []const u8 = "";
    var skip: ast.NodeId = .none;
    while (it.next()) |event| {
        if (event.depth > options.limits.max_depth) return error.DepthLimit;
        const data = doc.node(event.id).data;
        if (skip != .none) {
            if (event.id == skip and event.phase == .leave) skip = .none;
            continue;
        }
        if (event.phase == .leave) {
            switch (data) {
                .custom => if (doc.node(event.id).parent == .root) {
                    separator = "\n";
                },
                .paragraph,
                .heading,
                .term,
                .definition,
                .table_row,
                .math_block,
                => separator = "\n",
                .code_block => |code| {
                    separator = if (std.mem.endsWith(u8, code.literal, "\n")) "" else "\n";
                },
                else => {},
            }
        } else if (data == .table_row) {
            // A row boundary exists even if its first or last cells are empty.
            try writer.writeAll(separator);
            separator = "";
        } else if (data == .table_cell) {
            if (doc.node(event.id).prev != .none) try writer.writeByte('\t');
        } else if (literal(data)) |s| {
            try writer.writeAll(separator);
            separator = "";
            if (!try @import("../hooks.zig").render(options, .text, doc, event.id, writer)) {
                try writer.writeAll(s);
                if (data == .alert) separator = "\n";
            } else skip = event.id;
        }
    }
}

pub fn toc(doc: *const ast.Document, writer: *Writer, options: Options) !void {
    var it = doc.walk();
    var anchors = try @import("anchors.zig").init(doc, options);
    defer anchors.deinit();
    var number: usize = 0;
    var in_heading = false;
    while (it.next()) |event| {
        if (event.depth > options.limits.max_depth) return error.DepthLimit;
        const data = doc.node(event.id).data;
        if (data == .heading) {
            in_heading = event.phase == .enter;
            if (in_heading) {
                number += 1;
                try writer.splatByteAll(' ', 2 * @as(usize, data.heading -| 1));
                try writer.writeAll("- [");
            } else if (try anchors.heading(options, doc, event.id, number)) |name| {
                try writer.print("](#{s})\n", .{name});
            } else try writer.print("](#heading-{d})\n", .{number});
        } else if (in_heading and event.phase == .enter) {
            const s = literal(data) orelse continue;
            for (s) |c| {
                if (std.mem.findScalar(u8, "\\[]*_<>&", c) != null or c == 96)
                    try writer.writeByte('\\');
                try writer.writeByte(if (c == '\n') ' ' else c);
            }
        }
    }
}
