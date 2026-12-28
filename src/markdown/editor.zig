//! Transactional incremental Markdown edits. A successful edit replaces the
//! snapshot and all its IDs. The old snapshot stays valid on any failure.

const std = @import("std");
const parser = @import("../parser.zig");
const Options = ast.Options;
const ast = @import("../ast/document.zig");
const hooks = @import("../hooks.zig");
const Budget = @import("../parse_budget.zig");
const Self = @This();
const Slice = []const u8;
const Id = ast.NodeId;

/// The parsed range refers to the new source. Reused top-level blocks are
/// copied into the new snapshot and may receive different IDs.
pub const Change = struct {
    parsed: ast.Span,
    reused_blocks: usize,
};

snapshot: ast.Document,

/// Copy source into the initial snapshot. Keep borrowed option data alive until deinit.
pub fn init(a: std.mem.Allocator, source: Slice, opts: Options) !Self {
    return .{ .snapshot = try parser.parseMarkdownCopy(a, source, opts) };
}

pub fn deinit(self: *Self) void {
    self.snapshot.deinit();
    self.* = undefined;
}

/// Borrow the current snapshot until a successful edit or editor deinit.
pub fn document(self: *const Self) *const ast.Document {
    return &self.snapshot;
}

/// Insert at EOF with the same atomicity and invalidation rules as replace.
pub fn append(self: *Self, bytes: Slice) !Change {
    const end = self.snapshot.source.len;
    return self.replace(.{ .start = end, .end = end }, bytes);
}

/// Replace a half-open byte range. The replacement may borrow the old snapshot,
/// which stays live outside the new parse budget until the new tree is ready.
/// A full reparse reports the entire new source as parsed.
pub fn replace(self: *Self, edit: ast.Span, bytes: Slice) !Change {
    const old = &self.snapshot;
    const limits = old.options.limits;
    try limits.check();
    if (edit.start > edit.end or edit.end > old.source.len) return error.InvalidRange;
    const keep = old.source.len - (edit.end - edit.start);
    if (bytes.len > limits.max_input_bytes - keep) return error.InputLimit;
    const len = keep + bytes.len;
    if (len > limits.max_work) return error.WorkLimit;

    var budget = Budget{ .backing = old.allocator, .remaining = limits.max_parse_bytes };
    var change = Change{
        .parsed = .{ .start = 0, .end = len },
        .reused_blocks = 0,
    };
    var next = build(old, budget.allocator(), edit, bytes, &change) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryLimit;
        return err;
    };
    // Both allocator handles must outlive the stack-local budget. Commit
    // only after all source and payload slices are independent of old.
    next.allocator = old.allocator;
    next.pool.child_allocator = old.allocator;
    self.snapshot.deinit();
    self.snapshot = next;
    return change;
}

fn build(
    old: *const ast.Document,
    a: std.mem.Allocator,
    edit: ast.Span,
    bytes: Slice,
    change: *Change,
) !ast.Document {
    var doc = ast.Document.init(a, "", old.options);
    errdefer doc.deinit();
    const s = try doc.pool.allocator().alloc(u8, change.parsed.end);
    @memcpy(s[0..edit.start], old.source[0..edit.start]);
    @memcpy(s[edit.start..][0..bytes.len], bytes);
    @memcpy(s[edit.start + bytes.len ..], old.source[edit.end..]);
    doc.source = s;
    doc.root.span = change.parsed;
    if (old.options.strict_utf8 and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    if (window(old, edit, s)) |part| {
        if (try splice(&doc, old, part, change)) return doc;
    }
    // Reuse the source allocation. Only the full path runs plugin hooks.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try @import("block.zig").parse(&doc, scratch.allocator());
    try parser.finishMarkdown(&doc);
    return doc;
}

const Window = struct { first: Id, after: Id, range: ast.Span, old_end: usize };

// Only cross a blank line after a closed paragraph or heading. Block
// continuations in lists, raw HTML and fences can consume arbitrary suffixes.
fn window(old: *const ast.Document, edit: ast.Span, s: Slice) ?Window {
    // Inspect both versions. Adding or removing a definition can change links
    // before the edit. Plugins and front matter can affect unrelated blocks.
    const opts = old.options;
    if (opts.plugins.len != 0 or opts.retain_html or old.diagnostics.items.len != 0 or
        std.mem.find(u8, s, "]:") != null or std.mem.find(u8, old.source, "]:") != null or
        (opts.extensions.containers and
            (std.mem.find(u8, s, ":::") != null or std.mem.find(u8, old.source, ":::") != null)) or
        (opts.extensions.front_matter and
            (std.mem.startsWith(u8, s, "---") or
                std.mem.startsWith(u8, old.source, "---")))) return null;
    // Existing padded cells and link scans have document-wide budgets.
    // Re-run their accounting if a retained region could contribute.
    if (opts.extensions.table and std.mem.findScalar(u8, old.source, '|') != null) return null;
    if (std.mem.find(u8, old.source, "](") != null or
        (opts.extensions.math and std.mem.findScalar(u8, old.source, '$') != null)) return null;
    var first = old.root.first_child;
    var id = first;
    var start: usize = 0;
    while (id != .none) : (id = old.node(id).next) {
        const n = old.node(id);
        const span = n.span orelse return null;
        if (span.start > edit.start) break;
        if (n.prev != .none and closed(old, n.prev, span.start)) {
            first = id;
            start = span.start;
        }
        if (span.end >= edit.end and n.next != .none) {
            const next = old.node(n.next).span orelse return null;
            if (closed(old, id, next.start)) {
                const end = s.len - (old.source.len - next.start);
                return .{
                    .first = first,
                    .after = n.next,
                    .range = .{ .start = start, .end = end },
                    .old_end = next.start,
                };
            }
        }
    }
    if (start == 0) return null;
    return .{
        .first = first,
        .after = .none,
        .range = .{ .start = start, .end = s.len },
        .old_end = old.source.len,
    };
}

fn closed(doc: *const ast.Document, id: Id, end: usize) bool {
    const n = doc.node(id);
    if (n.data != .paragraph and n.data != .heading) return false;
    const span = n.span orelse return false;
    if (span.end > end) return false;
    return std.mem.countScalar(u8, doc.source[span.end..end], '\n') >= 2;
}

fn splice(doc: *ast.Document, old: *const ast.Document, w: Window, change: *Change) !bool {
    var opts = doc.options;
    if (w.range.start != 0) opts.extensions.front_matter = false;
    const part = doc.source[w.range.start..w.range.end];
    if (part.len == doc.source.len) return false;
    var local = parser.parseMarkdown(doc.allocator, part, opts) catch |err| switch (err) {
        error.MemoryLimit,
        error.WorkLimit,
        error.NodeLimit,
        error.DepthLimit,
        error.LinkScanLimit,
        error.TablePaddingLimit,
        => return false,
        else => return err,
    };
    defer local.deinit();
    if (w.after != .none) {
        const last = local.root.last_child;
        if (last == .none or !closed(&local, last, part.len)) return false;
    }
    // Account for scanning the edit and copying retained nodes. Local lookahead
    // and table padding are checked by the same parser used for full documents.
    try doc.charge(doc.source.len - part.len);
    try doc.charge(local.work);

    // Both snapshots are live during the splice. Count only reachable nodes
    // so detached delimiters and deleted blocks do not inflate the new pool.
    if (old.nodes.items.len >= 128) {
        const count = try countBlocks(old, old.root.first_child, w.first) +
            try countBlocks(&local, local.root.first_child, .none) +
            try countBlocks(old, w.after, .none);
        if (count >= opts.limits.max_nodes or count >= @backingInt(Id.none))
            return error.NodeLimit;
        try doc.nodes.ensureTotalCapacityPrecise(doc.allocator, count);
    }

    var id = old.root.first_child;
    while (id != w.first) : (id = old.node(id).next) {
        try copyBlock(doc, old, id, 0, 0);
        change.reused_blocks += 1;
    }

    id = local.root.first_child;
    while (id != .none) : (id = local.node(id).next) {
        try copyBlock(doc, &local, id, 0, w.range.start);
    }

    id = w.after;
    while (id != .none) : (id = old.node(id).next) {
        try copyBlock(doc, old, id, w.old_end, w.range.end);
        change.reused_blocks += 1;
    }

    change.parsed = w.range;
    try doc.validate(opts.limits);
    return true;
}

fn countBlocks(from: *const ast.Document, first: Id, end: Id) !usize {
    var count: usize = 0;
    var id = first;
    while (id != end) : (id = from.node(id).next) {
        var it = from.walkFrom(id);
        while (it.next()) |event| {
            if (event.phase == .leave) continue;
            if (count % 1024 == 0) try from.options.limits.check();
            count += 1;
        }
    }
    return count;
}

fn copyBlock(
    doc: *ast.Document,
    from: *const ast.Document,
    block: Id,
    before: usize,
    after: usize,
) !void {
    var it = from.walkFrom(block);
    var parent: Id = .root;
    while (it.next()) |e| {
        if (e.phase == .leave) {
            parent = doc.node(parent).parent;
            continue;
        }
        const n = from.node(e.id);
        const span: ?ast.Span = if (n.span) |v| .{
            .start = v.start - before + after,
            .end = v.end - before + after,
        } else null;
        const data = try hooks.stable(doc, n.data);
        parent = try ast.addSpanned(doc, parent, data, span);
        if (n.data == .heading) try doc.setAttributes(parent, from.attributes(e.id));
    }
}

fn checkEditTransaction(allocator: std.mem.Allocator) !void {
    var opts = Options.default;
    opts.strict_utf8 = true;
    const input = "A\n\nB\n\nC";
    var editor = try init(allocator, input, opts);
    defer editor.deinit();

    if (editor.append("\xff")) |_| return error.ExpectedInvalidUtf8 else |err| {
        try std.testing.expectEqualStrings(input, editor.document().source);
        if (err != error.InvalidUtf8) return err;
    }

    _ = editor.replace(.{ .start = 3, .end = 4 }, "**X**") catch |err| {
        try std.testing.expectEqualStrings(input, editor.document().source);
        return err;
    };
    try std.testing.expectEqualStrings("A\n\n**X**\n\nC", editor.document().source);
}

test "incremental: edits are atomic on validation and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkEditTransaction, .{});
}

test "incremental: reserve only attached nodes across a shrinking edit" {
    const t = std.testing;
    const paragraph = "A *word*.\n\n";
    var side: [paragraph.len * 40]u8 = undefined;
    for (0..40) |i| @memcpy(side[i * paragraph.len ..][0..paragraph.len], paragraph);
    const middle = "**old** phrase";
    const input = side ++ middle ++ "\n\n" ++ side;
    var editor = try init(t.allocator, input, .{});
    defer editor.deinit();

    const change = try editor.replace(
        .{ .start = side.len, .end = side.len + middle.len },
        "new",
    );
    const doc = editor.document();
    try t.expectEqual(80, change.reused_blocks);
    const expected = side ++ "new\n\n" ++ side;
    try t.expectEqualStrings(expected, doc.source);
    try t.expectEqual(doc.nodes.items.len, doc.nodes.capacity);
    try doc.validate(doc.options.limits);
}
