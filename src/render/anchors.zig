//! Per-render state keeps generated anchors independent of immutable documents.

const std = @import("std");
const ast = @import("../ast/document.zig");
const Options = ast.Options;
const unicode = @import("../text/unicode_data.zig");
const Slice = []const u8;
const Allocator = std.mem.Allocator;
const Note = struct { count: usize = 0, seen: usize = 0, definition: ast.NodeId = .none };
const Self = @This();

names: std.StringHashMapUnmanaged(usize) = .empty,
notes: std.StringHashMapUnmanaged(Note) = .empty,
storage: std.heap.ArenaAllocator,

pub fn init(doc: *const ast.Document, opts: Options) !Self {
    var result = Self{ .storage = .init(doc.allocator) };
    errdefer result.deinit();
    if (!opts.html.github_ids and !opts.html.footnote_backlinks) return result;
    const a = result.storage.allocator();
    // Reserve even later explicit IDs before assigning any generated slug.
    // Keys borrow explicit names from doc and custom names from plugins.
    // Only generated slugs and their suffixes live in storage.
    var walker = doc.walk();
    while (walker.next()) |event| {
        if (event.phase == .leave) continue;
        try opts.limits.check();
        switch (doc.node(event.id).data) {
            .heading => if (opts.html.github_ids) {
                if (doc.attributes(event.id).id) |name| try result.names.put(a, name, 1);
            },
            .footnote, .footnote_ref => |label| if (opts.html.footnote_backlinks) {
                const entry = try result.notes.getOrPut(a, label);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                if (doc.node(event.id).data == .footnote_ref) {
                    entry.value_ptr.count += 1;
                } else if (entry.value_ptr.definition == .none) {
                    entry.value_ptr.definition = event.id;
                }
            },
            else => {},
        }
    }
    return result;
}

pub fn deinit(self: *Self) void {
    self.storage.deinit();
}

pub fn occurrence(self: *Self, label: Slice) ?usize {
    const note = self.notes.getPtr(label) orelse return null;
    if (note.definition == .none) return null;
    note.seen += 1;
    return note.seen;
}

pub fn references(self: *Self, id: ast.NodeId, label: Slice) usize {
    const note = self.notes.get(label) orelse return 0;
    return if (note.definition == id) note.count else 0;
}

pub fn heading(
    self: *Self,
    opts: Options,
    doc: *const ast.Document,
    id: ast.NodeId,
    number: usize,
) !?Slice {
    if (try @import("../hooks.zig").heading(opts, doc, id, number)) |name| {
        if (opts.html.github_ids) try self.names.put(self.storage.allocator(), name, 1);
        return name;
    }
    if (!opts.html.github_ids) return null;
    const a = self.storage.allocator();
    var slug: std.ArrayList(u8) = .empty;
    var it = doc.walkFrom(id);
    while (it.next()) |e| {
        if (e.phase == .leave) continue;
        const s = switch (doc.node(e.id).data) {
            .text, .code_span, .math, .math_block, .footnote_ref => |s| s,
            .custom => |v| v.literal,
            .emoji => |v| v.value,
            .citation => |v| v,
            .soft_break, .hard_break => " ",
            else => continue,
        };
        try appendSlug(a, &slug, s);
        if (slug.items.len > opts.limits.max_output_bytes) return error.OutputLimit;
    }
    const base: Slice = if (slug.items.len == 0) "section" else slug.items;
    const entry = try self.names.getOrPut(a, base);
    if (!entry.found_existing) {
        entry.value_ptr.* = 1;
        return base;
    }
    // An explicit or independently generated name may already use a suffix.
    // Only advance the base counter before put can invalidate the entry pointer.
    while (true) {
        const suffix = entry.value_ptr.*;
        entry.value_ptr.* += 1;
        const unique = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, suffix });
        if (self.names.contains(unique)) continue;
        try self.names.put(a, unique, 1);
        return unique;
    }
}

fn appendSlug(a: Allocator, slug: *std.ArrayList(u8), s: Slice) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 128) {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_')
                try slug.append(a, std.ascii.toLower(c))
            else if (std.ascii.isWhitespace(c)) try slug.append(a, '-');
            i += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(c) catch {
            i += 1;
            continue;
        };
        if (width > s.len - i) break;
        const bytes = s[i..][0..width];
        i += width;
        const cp = std.unicode.utf8Decode(bytes) catch continue;
        if (!unicode.punctuation(cp) and cp != 0xa0 and cp != 0x3000 and
            !(cp >= 0x2000 and cp <= 0x200f))
            try slug.appendSlice(a, unicode.fold(cp, bytes));
    }
}
