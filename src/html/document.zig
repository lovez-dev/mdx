//! Source-backed HTML document tree. Semantic Markdown conversion is separate.

const std = @import("std");
const ast = @import("../ast/document.zig");
const html = @import("tree.zig");
const lex = @import("lex.zig");
const Options = ast.Options;
const traversal = @import("dom.zig");
const Budget = @import("../parse_budget.zig");
const Allocator = std.mem.Allocator;
const Slice = []const u8;

/// Owns the source, nodes and diagnostics. Call deinit once. Even a copied
/// Node borrows this storage. A successful reparse invalidates every index,
/// iterator and borrowed slice. A failed edit preserves them all.
pub const HtmlDocument = struct {
    pub const Namespace = html.Namespace;
    pub const Context = html.Context;
    pub const Attribute = html.Attribute;
    pub const none = html.none;
    pub const Node = traversal.Node;

    pool: std.heap.ArenaAllocator,
    source: Slice,
    nodes: []const Node,
    diagnostics: []const ast.Diagnostic,
    token_errors: []const lex.Issue,
    tree_errors: []const lex.Issue = &.{},
    public_id: ?Slice = null,
    system_id: ?Slice = null,
    context: ?html.Context = null,

    /// Check the recovered links and depth, capped at the library ceiling.
    pub fn validateDepth(self: *const HtmlDocument, limit: usize) !void {
        try validateTree(self.nodes, @min(limit, ast.depth_ceiling));
    }

    pub const Query = traversal.Query;
    pub const Iterator = traversal.Iterator;

    fn view(self: *const HtmlDocument) traversal.View {
        return .{
            .nodes = self.nodes,
            .public_id = self.public_id,
            .system_id = self.system_id,
            .context = self.context,
        };
    }

    /// Visit matching descendant elements in tree order, excluding root.
    /// Keep the document and filter strings alive and unchanged during iteration.
    pub fn query(self: *const HtmlDocument, root: usize, filter: Query) !Iterator {
        if (root >= self.nodes.len) return error.InvalidNode;
        return .{
            .nodes = self.nodes,
            .root = root,
            .cursor = self.nodes[root].first_child,
            .filter = filter,
        };
    }

    pub fn find(self: *const HtmlDocument, filter: Query) ?usize {
        var it = self.query(0, filter) catch return null;
        return it.next();
    }

    /// Collect decoded text up to limit bytes. Free the result with a.free.
    pub fn textContent(self: *const HtmlDocument, a: Allocator, id: usize, limit: usize) ![]u8 {
        return traversal.collect(&self.view(), a, id, .text, limit);
    }

    /// Serialize children up to limit bytes. Free with a.free. Markup is unsanitized.
    pub fn innerHTML(self: *const HtmlDocument, a: Allocator, id: usize, limit: usize) ![]u8 {
        return traversal.collect(&self.view(), a, id, .inner, limit);
    }

    /// Serialize the subtree up to limit bytes. Free with a.free. Markup is unsanitized.
    pub fn outerHTML(self: *const HtmlDocument, a: Allocator, id: usize, limit: usize) ![]u8 {
        return traversal.collect(&self.view(), a, id, .outer, limit);
    }

    /// Replace an explicit source range with trusted markup. The replacement
    /// may borrow the current document. Implicit nodes have no editable source.
    pub fn replaceRaw(self: *HtmlDocument, id: usize, replacement: Slice, options: Options) !void {
        if (id >= self.nodes.len) return error.InvalidNode;
        const span = self.nodes[id].span orelse return error.ImpliedElement;
        try self.splice(span, replacement, options);
    }

    fn splice(self: *HtmlDocument, span: ast.Span, replacement: Slice, options: Options) !void {
        const updated = try parseParts(self.pool.child_allocator, .{
            self.source[0..span.start], replacement, self.source[span.end..],
        }, self.context, options);
        self.deinit();
        self.* = updated;
    }

    pub fn remove(self: *HtmlDocument, id: usize, options: Options) !void {
        return self.replaceRaw(id, "", options);
    }

    /// Insert trusted markup at an explicit node's source boundary.
    pub fn insertRaw(
        self: *HtmlDocument,
        id: usize,
        side: enum { before, after },
        markup: Slice,
        options: Options,
    ) !void {
        if (id >= self.nodes.len) return error.InvalidNode;
        const span = self.nodes[id].span orelse return error.ImpliedElement;
        const at = if (side == .before) span.start else span.end;
        try self.splice(.{ .start = at, .end = at }, markup, options);
    }

    /// Positions refer to original byte ranges. Copy and move transfer raw
    /// bytes into the destination's parsing context. Use trusted markup for
    /// insert and replace. Create escapes text and values but applies no URL policy.
    pub const Change = union(enum) {
        replace: struct { id: usize, markup: Slice },
        remove: usize,
        text: struct { id: usize, value: Slice },
        attribute: struct { id: usize, name: Slice, value: ?Slice },
        insert: struct { at: Position, markup: Slice },
        create: struct {
            at: Position,
            name: Slice,
            text: Slice = "",
            attributes: []const Attribute = &.{},
        },
        copy: Transfer,
        move: Transfer,

        pub const Position = struct { id: usize, side: enum { before, after } = .before };
        pub const Transfer = struct { id: usize, at: Position };
    };

    /// Resolve changes against the original tree. Slices may borrow its storage.
    /// Attribute changes on a tag compose in order. Overlapping patches fail
    /// atomically. An empty batch skips reparsing and preserves all indices.
    pub fn apply(self: *HtmlDocument, changes: []const Change, options: Options) !void {
        if (changes.len == 0) return;
        var edit = Edit.init(self, options);
        defer edit.deinit();
        edit.batch(self, changes, options) catch |err| {
            if (err == error.OutOfMemory and edit.budget.exceeded) return error.MemoryLimit;
            return err;
        };
    }

    fn range(self: *const HtmlDocument, id: usize) !ast.Span {
        if (id >= self.nodes.len or id == 0) return error.InvalidNode;
        return self.nodes[id].span orelse error.ImpliedElement;
    }

    fn point(self: *const HtmlDocument, pos: Change.Position) !ast.Span {
        const s = try self.range(pos.id);
        const at = if (pos.side == .before) s.start else s.end;
        return .{ .start = at, .end = at };
    }

    /// Escape character data for a text node with an explicit range.
    /// Literal text contexts return RawTextContext. A NUL returns NullCharacter.
    pub fn setText(self: *HtmlDocument, id: usize, text: Slice, options: Options) !void {
        var edit = Edit.init(self, options);
        defer edit.deinit();
        const span = try self.prepareText(id, text, &edit);
        try edit.commit(self, span, options);
    }

    fn prepareText(self: *const HtmlDocument, id: usize, text: Slice, edit: *Edit) !ast.Span {
        if (id >= self.nodes.len or self.nodes[id].kind != .text) return error.InvalidNode;
        const node = self.nodes[id];
        const span = node.span orelse return error.ImpliedElement;
        if (node.literal_text) return error.RawTextContext;
        if (text.len > edit.limit) return error.InputLimit;
        // The first LF of these HTML elements is consumed by tree construction.
        if (text.len != 0 and text[0] == '\n' and node.parent != none) {
            const parent = self.nodes[node.parent];
            if (parent.namespace == .html and parent.first_child == id and
                (std.mem.eql(u8, parent.name, "pre") or std.mem.eql(u8, parent.name, "listing") or
                    std.mem.eql(u8, parent.name, "textarea")))
                try edit.put("\n");
        }
        try edit.escape(text, false);
        return span;
    }

    /// Rewrite the original start tag. Null removes all spellings of the
    /// attribute. Values are escaped. The caller must vet names and URLs.
    /// Attributes merged from multiple tags return MergedAttributes.
    pub fn setAttribute(
        self: *HtmlDocument,
        id: usize,
        name: Slice,
        value: ?Slice,
        options: Options,
    ) !void {
        if (id >= self.nodes.len or self.nodes[id].kind != .element) return error.InvalidNode;
        const span = self.nodes[id].span orelse return error.ImpliedElement;
        try validAttribute(name);
        if (self.nodes[id].merged_attributes) return error.MergedAttributes;
        const limit = options.limits.max_input_bytes;
        if (name.len > limit or (value != null and value.?.len > limit))
            return error.InputLimit;
        var edit = Edit.init(self, options);
        defer edit.deinit();
        const end = edit.opening(self.source[span.start..span.end], name, value) catch |err| {
            if (err == error.OutOfMemory and edit.budget.exceeded) return error.MemoryLimit;
            return err;
        };
        try edit.commit(self, .{ .start = span.start, .end = span.start + end }, options);
    }

    /// Write the current source verbatim without escaping or sanitizing.
    /// OutputLimit occurs before writing. The caller flushes the writer.
    pub fn writeSource(self: HtmlDocument, writer: *std.Io.Writer, limit: usize) !void {
        if (self.source.len > limit) return error.OutputLimit;
        try writer.writeAll(self.source);
    }

    pub fn deinit(self: *HtmlDocument) void {
        self.pool.deinit();
        self.* = undefined;
    }

    /// Borrow the original bytes until reparse or deinit. Invalid indices,
    /// generated nodes and merged text without a single range return null.
    pub fn raw(self: HtmlDocument, id: usize) ?Slice {
        if (id >= self.nodes.len) return null;
        const span = self.nodes[id].span orelse return null;
        return self.source[span.start..span.end];
    }
};

fn validAttribute(name: Slice) !void {
    if (name.len == 0 or std.mem.findAny(u8, name, spaces ++ "\x00=/>\"'<") != null)
        return error.InvalidAttributeName;
}

const Patch = struct {
    range: ast.Span,
    offset: usize,
    length: usize,

    fn before(_: void, a: Patch, b: Patch) bool {
        if (a.range.start != b.range.start) return a.range.start < b.range.start;
        return a.range.end < b.range.end;
    }
};

// Keep the edit scratch and replacement document within one new parse budget.
// The original document stays live until parsing succeeds, so arguments may alias it.
const Edit = struct {
    budget: Budget,
    limit: usize,
    batch_work: ?usize = null,
    bytes: std.ArrayList(u8) = .empty,

    fn init(doc: *const HtmlDocument, options: Options) Edit {
        return .{
            .budget = .{
                .backing = doc.pool.child_allocator,
                .remaining = options.limits.max_parse_bytes,
            },
            .limit = options.limits.max_input_bytes,
        };
    }

    fn deinit(self: *Edit) void {
        self.bytes.deinit(self.budget.allocator());
    }

    fn commit(self: *Edit, doc: *HtmlDocument, span: ast.Span, options: Options) !void {
        var remaining = options;
        remaining.limits.max_parse_bytes = self.budget.remaining;
        try doc.splice(span, self.bytes.items, remaining);
    }

    fn put(self: *Edit, bytes: Slice) !void {
        // A batch may keep superseded tags in scratch. Only the assembled
        // source counts towards the input limit. Bound scratch by work and memory.
        if (self.batch_work) |available| {
            if (bytes.len > available - self.bytes.items.len) return error.WorkLimit;
        } else if (bytes.len > self.limit - self.bytes.items.len) {
            return error.InputLimit;
        }
        self.bytes.appendSlice(self.budget.allocator(), bytes) catch |err| {
            if (self.budget.exceeded) return error.MemoryLimit;
            return err;
        };
    }

    fn escape(self: *Edit, bytes: Slice, attr: bool) !void {
        var start: usize = 0;
        for (bytes, 0..) |c, i| {
            const escaped: Slice = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '\r' => "&#13;",
                '"' => if (attr) "&quot;" else continue,
                0 => return error.NullCharacter,
                else => continue,
            };
            try self.put(bytes[start..i]);
            try self.put(escaped);
            start = i + 1;
        }
        try self.put(bytes[start..]);
    }

    fn attribute(self: *Edit, name: Slice, value: Slice) !void {
        try self.put(name);
        try self.put("=\"");
        try self.escape(value, true);
        try self.put("\"");
    }

    fn batch(
        self: *Edit,
        doc: *HtmlDocument,
        changes: []const HtmlDocument.Change,
        options: Options,
    ) !void {
        const a = self.budget.allocator();
        var patches: std.ArrayList(Patch) = .empty;
        defer patches.deinit(a);
        var tags: std.AutoHashMapUnmanaged(usize, usize) = .empty;
        defer tags.deinit(a);
        var spent: usize = 0;
        const limits = options.limits;
        try limits.charge(&spent, changes.len);
        if (changes.len > limits.max_nodes) return error.NodeLimit;
        self.batch_work = limits.max_work - spent;
        // Offsets into bytes stay valid when the edit buffer grows.
        for (changes) |change| {
            try limits.check();
            const offset = self.bytes.items.len;
            const span: ast.Span = switch (change) {
                .remove => |id| try doc.range(id),
                .replace => |r| blk: {
                    try self.put(r.markup);
                    break :blk try doc.range(r.id);
                },
                .text => |t| try doc.prepareText(t.id, t.value, self),
                .attribute => |attr| blk: {
                    const s = try doc.range(attr.id);
                    const n = doc.nodes[attr.id];
                    if (n.kind != .element) return error.InvalidNode;
                    if (n.merged_attributes) return error.MergedAttributes;
                    try validAttribute(attr.name);
                    const entry = try tags.getOrPut(a, attr.id);
                    const previous = if (entry.found_existing)
                        &patches.items[entry.value_ptr.*]
                    else
                        null;
                    // An earlier tag rewrite may alias our growing output buffer.
                    const copy = if (previous) |p| try a.dupe(
                        u8,
                        self.bytes.items[p.offset..][0..p.length],
                    ) else null;
                    defer if (copy) |bytes| a.free(bytes);
                    const input = copy orelse doc.source[s.start..s.end];
                    const end = try self.opening(input, attr.name, attr.value);
                    try limits.charge(&spent, end);
                    if (previous) |p| {
                        p.offset = offset;
                        p.length = self.bytes.items.len - offset;
                        continue;
                    }
                    entry.value_ptr.* = patches.items.len;
                    break :blk .{ .start = s.start, .end = s.start + end };
                },
                .insert => |v| blk: {
                    try self.put(v.markup);
                    break :blk try doc.point(v.at);
                },
                .create => |v| blk: {
                    if (v.name.len == 0 or !std.ascii.isAlphabetic(v.name[0]))
                        return error.InvalidTag;
                    for (v.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != ':')
                        return error.InvalidTag;
                    const tag = html.Tag.fromName(v.name);
                    if (tag.discarded() or tag == .plaintext or tag == .xmp)
                        return error.RawTextContext;
                    try self.put("<");
                    try self.put(v.name);
                    for (v.attributes) |attr| {
                        try validAttribute(attr.name);
                        try self.put(" ");
                        try self.attribute(attr.name, attr.value);
                    }
                    try self.put(">");
                    if (tag.isVoid()) {
                        if (v.text.len != 0) return error.VoidContent;
                    } else {
                        if ((tag == .textarea or tag == .listing or tag == .pre) and
                            std.mem.startsWith(u8, v.text, "\n")) try self.put("\n");
                        try self.escape(v.text, false);
                        try self.put("</");
                        try self.put(v.name);
                        try self.put(">");
                    }
                    break :blk try doc.point(v.at);
                },
                .copy, .move => |v| blk: {
                    const source = try doc.range(v.id);
                    const dest = try doc.point(v.at);
                    if (change == .move) {
                        if (v.id == v.at.id or
                            (source.start < dest.start and dest.start < source.end))
                            return error.ConflictingEdits;
                        try patches.append(a, .{ .range = source, .offset = 0, .length = 0 });
                    }
                    try self.put(doc.source[source.start..source.end]);
                    break :blk dest;
                },
            };
            try patches.append(
                a,
                .{ .range = span, .offset = offset, .length = self.bytes.items.len - offset },
            );
        }
        try limits.charge(&spent, self.bytes.items.len);
        std.mem.sort(Patch, patches.items, {}, Patch.before);
        var cursor: usize = 0;
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(a);
        for (patches.items) |p| {
            if (p.range.start < cursor) return error.ConflictingEdits;
            if (p.range.start - cursor > self.limit - result.items.len) return error.InputLimit;
            try result.appendSlice(a, doc.source[cursor..p.range.start]);
            if (p.length > self.limit - result.items.len) return error.InputLimit;
            try result.appendSlice(a, self.bytes.items[p.offset..][0..p.length]);
            cursor = p.range.end;
        }
        var remaining = options;
        remaining.limits.max_parse_bytes = self.budget.remaining;
        remaining.limits.max_work -= spent;
        try doc.splice(.{ .start = 0, .end = cursor }, result.items, remaining);
    }

    fn opening(self: *Edit, source: Slice, key: Slice, value: ?Slice) !usize {
        const allocator = self.budget.allocator();
        var tree: html.Tree = .{};
        defer tree.deinit(allocator);
        var spans: std.ArrayList(ast.Span) = .empty;
        defer spans.deinit(allocator);
        var reader = @import("scanner.zig").Tokenizer{
            .source = source,
            .attribute_spans = &spans,
        };
        const token = try reader.next(&tree, allocator) orelse return error.InvalidNode;
        if (token != .tag or token.tag.closing) return error.InvalidNode;
        const end = token.tag.span.end;
        var cursor: usize = 0;
        var found = false;
        for (tree.attrs.items, spans.items) |item, span| {
            if (!std.ascii.eqlIgnoreCase(key, item.name)) continue;
            if (!found and value != null) {
                try self.put(source[cursor..span.start]);
                try self.attribute(item.name, value.?);
            } else {
                var start = span.start;
                if (start > cursor and html.isSpace(source[start - 1]) and
                    (span.end == end - 1 or html.isSpace(source[span.end]) or
                        source[span.end] == '/'))
                    start -= 1;
                try self.put(source[cursor..start]);
            }
            found = true;
            cursor = span.end;
        }
        if (!found and value != null) {
            // Insert immediately after the name, before any unquoted value or '/>'.
            const pos = 1 + token.tag.name.len;
            try self.put(source[0..pos]);
            try self.put(" ");
            try self.attribute(key, value.?);
            cursor = pos;
        }
        try self.put(source[cursor..end]);
        return end;
    }
};

/// Parse a copy of source. Call deinit once after use. Start at node zero
/// and follow first_child and next_sibling, since recovery can reorder nodes.
pub fn parse(allocator: Allocator, source: Slice, options: Options) !HtmlDocument {
    return parseParts(
        allocator,
        .{ source, "", "" },
        null,
        options,
    );
}

/// Parse children without a wrapper. The returned document owns copies of the
/// input and context name. Call deinit once after the last traversal or edit.
pub fn parseFragment(
    allocator: Allocator,
    source: Slice,
    context: html.Context,
    options: Options,
) !HtmlDocument {
    if (context.name.len == 0 or std.mem.findAny(u8, context.name, spaces ++ "/>") != null)
        return error.InvalidContext;
    return parseParts(
        allocator,
        .{ source, "", "" },
        context,
        options,
    );
}

fn parseParts(
    allocator: Allocator,
    parts: [3]Slice,
    context: ?html.Context,
    options: Options,
) !HtmlDocument {
    var len: usize = 0;
    for (parts) |part| {
        if (part.len > options.limits.max_input_bytes - len) return error.InputLimit;
        len += part.len;
    }
    try options.limits.check();
    if (len > options.limits.max_work) return error.WorkLimit;
    if (options.limits.max_nodes == 0) return error.NodeLimit;
    var budget = Budget{ .backing = allocator, .remaining = options.limits.max_parse_bytes };
    var result = build(budget.allocator(), parts, len, context, options) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryLimit;
        return err;
    };
    result.pool.child_allocator = allocator;
    return result;
}

fn build(
    allocator: Allocator,
    parts: [3]Slice,
    len: usize,
    context: ?html.Context,
    options: Options,
) !HtmlDocument {
    var pool = std.heap.ArenaAllocator.init(allocator);
    errdefer pool.deinit();
    const arena = pool.allocator();
    const source = try arena.alloc(u8, len);
    var offset: usize = 0;
    for (parts) |part| {
        @memcpy(source[offset..][0..part.len], part);
        offset += part.len;
    }
    if (options.strict_utf8 and !std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
    var public_id: ?Slice = null;
    var system_id: ?Slice = null;
    var doc = ast.Document.init(allocator, source, options);
    defer doc.deinit();
    const owned: ?html.Context = if (context) |ctx| .{
        .name = try arena.dupe(u8, ctx.name),
        .namespace = ctx.namespace,
    } else null;
    var report: lex.Report = .{
        .allocator = arena,
        .source = source,
        .limit = options.limits.max_nodes,
        .limits = options.limits,
    };
    // Tokenization and recovery keep separate issue lists but share the
    // same count and byte limits for their combined number of entries.
    var total: usize = 0;
    report.shared_count = &total;
    var recovery = report;
    try report.input();
    var tree = try @import("builder.zig").buildTree(
        &doc,
        allocator,
        true,
        owned,
        &report,
        &recovery,
    );
    defer tree.deinit(allocator);

    const nodes = try arena.alloc(HtmlDocument.Node, tree.nodes.items.len);
    const attributes = try arena.alloc(html.Attribute, tree.attrs.items.len);

    const counts = try allocator.alloc(usize, tree.attrs.items.len);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (tree.nodes.items, nodes) |item, *node| {
        const bytes = source[item.span.start..item.span.end];
        node.* = .{
            .kind = .document,
            .namespace = item.namespace,
            .unsafe_slice = item.unsafe_slice,
            .first_child = item.first,
            .next_sibling = item.next,
            .span = if (item.implied or item.cloned) null else item.span,
        };
        switch (item.kind) {
            .root => if (item.implied) {
                node.kind = .template_content;
            },
            .element => |el| {
                node.kind = .element;
                node.merged_attributes = item.merged_attributes;
                // Known HTML tags already have their canonical spelling,
                // including the legacy image-to-img adjustment.
                node.name = if (el.tag != .unknown and item.namespace == .html)
                    @tagName(el.tag)
                else
                    try adjustedName(
                        arena,
                        try decoded(arena, item.name(source), .literal),
                        item.namespace,
                    );
                if ((item.implied or item.cloned) and el.attrs_start < el.attrs_end and
                    el.tag != .body and el.tag != .html)
                {
                    // Reconstructed formatting refers to a single original token.
                    // Its attributes have already been decoded and deduplicated.
                    const end = counts[el.attrs_start];
                    if (end <= el.attrs_start or end > el.attrs_end) return error.InvalidNode;
                    node.attributes = attributes[el.attrs_start..end];
                    continue;
                }
                if (el.attrs_start == el.attrs_end) continue;
                var seen: html.AttributeNames = .{};
                defer seen.deinit(allocator);
                var end = el.attrs_start;
                for (tree.attrs.items[el.attrs_start..el.attrs_end]) |attr| {
                    const name = try lower(arena, try decoded(arena, attr.name, .literal));
                    if (try seen.duplicate(allocator, name)) {
                        try doc.warn(.malformed_html, item.span);
                        continue;
                    }
                    attributes[end] = .{
                        .name = adjustedAttribute(name, item.namespace),
                        .value = try decoded(arena, attr.value, .attribute),
                    };
                    end += 1;
                }
                counts[el.attrs_start] = end;
                node.attributes = attributes[el.attrs_start..end];
            },
            .text => |mode| {
                node.kind = .text;
                node.literal_text = mode == .literal;
                if (item.spaces_only or
                    (item.ignore_nulls and std.mem.findScalar(u8, bytes, 0) != null))
                {
                    const buffer = try arena.alloc(u8, bytes.len);
                    var used: usize = 0;
                    for (bytes) |c| {
                        if (c == 0 or (item.spaces_only and !html.isSpace(c))) continue;
                        buffer[used] = c;
                        used += 1;
                    }
                    node.value = try decoded(arena, buffer[0..used], .text);
                } else {
                    node.value = try decoded(
                        arena,
                        bytes,
                        if (mode == .normal) .text else .literal,
                    );
                }
            },
            .comment => {
                node.kind = .comment;
                node.value = try decoded(arena, lex.commentData(bytes), .literal);
            },
            .doctype => {
                node.kind = .doctype;
                const dt = try lex.doctype(bytes, item.span.start, null);
                node.name = try lower(arena, try decoded(arena, dt.name orelse "", .literal));
                node.value = std.mem.trim(u8, bytes[9..], " \t\r\n\x0c>");
                if (dt.public_id) |value| public_id = try decoded(arena, value, .literal);
                if (dt.system_id) |value| system_id = try decoded(arena, value, .literal);
            },
        }
    }
    // Derive parent links only after recovery has finished moving subtrees.
    // The ignored leading newline belongs to HTML elements only, even if
    // a foreign element has the same local name.
    var needs_merge = false;
    for (nodes, 0..) |*node, id| {
        var child = node.first_child;
        while (child != html.none) : (child = nodes[child].next_sibling) {
            if (child == 0 or nodes[child].parent != html.none) return error.InvalidNode;
            nodes[child].parent = id;
            if (nodes[child].kind != .text) continue;
            if (node.namespace == .html and child == node.first_child and
                std.mem.startsWith(u8, nodes[child].value, "\n") and
                (std.mem.eql(u8, node.name, "pre") or std.mem.eql(u8, node.name, "listing") or
                    std.mem.eql(u8, node.name, "textarea")))
                nodes[child].value = nodes[child].value[1..];
            const next = nodes[child].next_sibling;
            if (nodes[child].value.len == 0 or
                (next != html.none and nodes[next].kind == .text)) needs_merge = true;
        }
    }
    // Reparenting and generated descendants can change the final depth.
    try validateTree(nodes, @min(ast.depth_ceiling, options.limits.max_depth));
    const packed_nodes = if (needs_merge) try combineText(allocator, arena, nodes) else nodes;
    const warnings = try arena.dupe(ast.Diagnostic, doc.diagnostics.items);
    return .{
        .pool = pool,
        .source = source,
        .nodes = packed_nodes,
        .diagnostics = warnings,
        .token_errors = report.finish(),
        .tree_errors = recovery.finish(),
        .public_id = public_id,
        .system_id = system_id,
        .context = owned,
    };
}

const spaces = " \t\r\n\x0c";

fn validateTree(nodes: []const HtmlDocument.Node, limit: usize) !void {
    var id: usize = 0;
    var depth: usize = 0;
    var visited: usize = 0;
    while (true) {
        visited += 1;
        if (visited > nodes.len) return error.InvalidNode;
        if (nodes[id].first_child != html.none) {
            if (depth == limit) return error.DepthLimit;
            depth += 1;
            id = nodes[id].first_child;
            continue;
        }
        while (id != 0 and nodes[id].next_sibling == html.none) {
            if (depth == 0 or nodes[id].parent == html.none) return error.InvalidNode;
            depth -= 1;
            id = nodes[id].parent;
        }
        if (id == 0) break;
        id = nodes[id].next_sibling;
    }
    if (visited != nodes.len) return error.InvalidNode;
}

// Ignored tokens and foster parenting can make disjoint source ranges
// adjacent in the DOM. Coalesce each run once, without inventing an editable
// source range that would include unrelated markup.
fn combineText(
    allocator: Allocator,
    arena: Allocator,
    nodes: []HtmlDocument.Node,
) ![]HtmlDocument.Node {
    const none = html.none;
    const remap = try allocator.alloc(usize, nodes.len);
    defer allocator.free(remap);
    for (remap, 0..) |*index, i| index.* = i;
    var removed: usize = 0;
    for (nodes) |*parent| {
        var link = &parent.first_child;
        while (link.* != none) {
            const first = &nodes[link.*];
            if (first.kind == .text) {
                if (first.value.len == 0) {
                    remap[link.*] = none;
                    removed += 1;
                    link.* = first.next_sibling;
                    continue;
                }
                var size = first.value.len;
                var end = first.next_sibling;
                while (end != none and nodes[end].kind == .text) {
                    size += nodes[end].value.len;
                    remap[end] = none;
                    removed += 1;
                    end = nodes[end].next_sibling;
                }
                if (end != first.next_sibling) {
                    const joined = try arena.alloc(u8, size);
                    var offset: usize = 0;
                    var item = link.*;
                    while (item != end) : (item = nodes[item].next_sibling) {
                        const value = nodes[item].value;
                        @memcpy(joined[offset..][0..value.len], value);
                        offset += value.len;
                    }
                    first.value = joined;
                    first.span = null;
                    first.next_sibling = end;
                }
            }
            link = &first.next_sibling;
        }
    }
    if (removed == 0) return nodes;
    var count: usize = 0;
    for (nodes, remap) |node, *index| {
        if (index.* == none) continue;
        index.* = count;
        nodes[count] = node;
        count += 1;
    }
    for (nodes[0..count]) |*node| {
        if (node.parent != none) node.parent = remap[node.parent];
        if (node.first_child != none) node.first_child = remap[node.first_child];
        if (node.next_sibling != none) node.next_sibling = remap[node.next_sibling];
    }
    return nodes[0..count];
}

const lower = html.lowerName;
const adjustedName = @import("names.zig").adjustedName;
const adjustedAttribute = @import("names.zig").adjustedAttribute;

fn decoded(arena: Allocator, bytes: Slice, mode: enum { text, literal, attribute }) !Slice {
    var output: std.ArrayList(u8) = .empty;
    return @import("decode.zig").decode(
        arena,
        &output,
        bytes,
        if (mode == .literal) .literal else .normal,
        mode == .attribute,
    );
}

test "DOM queries stay in the subtree and serialization escapes decoded text" {
    const allocator = std.testing.allocator;
    const input =
        "<div><b class='a b'>x &amp; y</b></div><b class='b'>outside</b>";
    var doc = try parse(allocator, input, .{});
    defer doc.deinit();

    const div = doc.find(.{ .tag = "DIV" }).?;
    var matches = try doc.query(div, .{ .class = "b" });
    const bold = matches.next().?;
    try std.testing.expectEqual(null, matches.next());

    const text = try doc.textContent(allocator, bold, 5);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("x & y", text);

    const outer = try doc.outerHTML(allocator, bold, 64);
    defer allocator.free(outer);
    try std.testing.expectEqualStrings("<b class=\"a b\">x &amp; y</b>", outer);
    try std.testing.expectError(error.OutputLimit, doc.innerHTML(allocator, div, outer.len - 1));
}

test "DOM serialization carries doctype identifiers and fragment context" {
    const allocator = std.testing.allocator;
    const doctype = "<!DOCTYPE html PUBLIC \"example\" \"example.dtd\">";
    var doc = try parse(allocator, doctype, .{});
    defer doc.deinit();

    const markup = try doc.outerHTML(allocator, doc.nodes[0].first_child, 128);
    defer allocator.free(markup);
    try std.testing.expectEqualStrings(doctype, markup);

    var fragment = try parseFragment(
        allocator,
        "<![CDATA[x < y]]>",
        .{ .name = "svg", .namespace = .svg },
        .{},
    );
    defer fragment.deinit();

    const children = try fragment.innerHTML(allocator, 0, 128);
    defer allocator.free(children);
    try std.testing.expectEqualStrings("x &lt; y", children);
}

test "DOM regression: charge only the final document against the input limit" {
    const testing = std.testing;
    const a = std.testing.allocator;
    const expected = "<p id=\"z\">ok</p>";
    var doc = try parse(a, "<p>ok</p>", .{});
    defer doc.deinit();
    const p = doc.find(.{ .tag = "p" }).?;
    const changes = [_]HtmlDocument.Change{
        .{ .attribute = .{ .id = p, .name = "id", .value = "a" } },
        .{ .attribute = .{ .id = p, .name = "id", .value = "b" } },
        .{ .attribute = .{ .id = p, .name = "id", .value = "z" } },
    };
    var opts = Options{};
    opts.limits.max_input_bytes = expected.len;

    try doc.apply(&changes, opts);

    try testing.expectEqualStrings(expected, doc.source);

    opts.limits.max_input_bytes -= 1;
    try testing.expectError(error.InputLimit, doc.apply(&changes, opts));
    try testing.expectEqualStrings(expected, doc.source);
}

test "DOM regression: only HTML textarea consumes a leading newline" {
    const testing = std.testing;
    const a = std.testing.allocator;
    const source = "<textarea>\nx</textarea><svg><textarea>\ny</textarea></svg>";
    var doc = try parse(a, source, .{});
    defer doc.deinit();

    const html_id = doc.find(.{ .namespace = .html, .tag = "textarea" }).?;
    const svg = doc.find(.{ .namespace = .svg, .tag = "textarea" }).?;

    try testing.expectEqualStrings("x", doc.nodes[doc.nodes[html_id].first_child].value);
    try testing.expectEqualStrings("\ny", doc.nodes[doc.nodes[svg].first_child].value);

    try doc.setText(doc.nodes[svg].first_child, "\nnew", .{});
    const updated = doc.find(.{ .namespace = .svg, .tag = "textarea" }).?;

    try testing.expectEqualStrings("\nnew", doc.nodes[doc.nodes[updated].first_child].value);
}

fn checkBatchEdit(alloc: std.mem.Allocator) !void {
    const src = "<p id=x>old</p><b>B</b><i>I</i><u>U</u>";
    var d = try parseFragment(
        alloc,
        src,
        .{ .name = "div" },
        .{},
    );
    defer d.deinit();
    const p = d.find(.{ .id = "x" }).?;
    const old = d.nodes[p].first_child;
    const b = d.find(.{ .tag = "b" }).?;
    const i = d.find(.{ .tag = "i" }).?;
    const u = d.find(.{ .tag = "u" }).?;
    const identity = d.nodes.ptr;

    d.apply(&.{
        .{ .attribute = .{ .id = p, .name = "id", .value = "y" } },
        .{ .attribute = .{ .id = p, .name = "title", .value = "A & B" } },
        .{ .text = .{ .id = old, .value = "<safe>" } },
        .{ .copy = .{
            .id = i,
            .at = .{ .id = p },
        } },
        .{ .move = .{
            .id = b,
            .at = .{ .id = p },
        } },
        .{ .create = .{
            .at = .{ .id = u },
            .name = "em",
            .text = "<&",
            .attributes = &.{.{ .name = "lang", .value = "en" }},
        } },
        .{ .replace = .{ .id = i, .markup = "<q>new</q>" } },
        .{ .remove = u },
    }, .{}) catch |err| {
        try std.testing.expect(identity == d.nodes.ptr);
        try std.testing.expectEqualStrings(src, d.source);
        return err;
    };

    try std.testing.expectEqualStrings(
        "<i>I</i><b>B</b><p title=\"A &amp; B\" id=\"y\">&lt;safe&gt;</p>" ++
            "<q>new</q><em lang=\"en\">&lt;&amp;</em>",
        d.source,
    );
    try std.testing.expectEqualStrings("div", d.context.?.name);
}

test "DOM batch edits apply once and survive every allocation failure" {
    const testing = std.testing;
    const a = std.testing.allocator;
    try checkBatchEdit(a);
    try testing.checkAllAllocationFailures(a, checkBatchEdit, .{});
}

test "DOM conflicting edits and limits leave all old references valid" {
    const testing = std.testing;
    const a = std.testing.allocator;
    const source = "<p>orig</p>";
    var d = try parse(a, source, .{});
    defer d.deinit();
    const p = d.find(.{ .tag = "p" }).?;
    const t = d.nodes[p].first_child;

    try testing.expectError(error.ConflictingEdits, d.apply(&.{
        .{ .remove = p },
        .{ .text = .{ .id = t, .value = "new" } },
    }, .{}));
    try testing.expectError(error.ConflictingEdits, d.apply(&.{
        .{ .move = .{
            .id = p,
            .at = .{ .id = t },
        } },
    }, .{}));
    try testing.expectError(
        error.MemoryLimit,
        d.apply(
            &.{.{ .remove = p }},
            .{ .limits = .{ .max_parse_bytes = 1 } },
        ),
    );
    const insert = HtmlDocument.Change{ .insert = .{
        .at = .{ .id = p },
        .markup = "<b>x</b>",
    } };
    try testing.expectError(error.DepthLimit, d.apply(
        &.{insert},
        .{ .limits = .{ .max_depth = 1 } },
    ));

    try testing.expectEqualStrings("orig", d.nodes[t].value);
    try testing.expectEqualStrings(source, d.source);
}

fn editMarkup(allocator: std.mem.Allocator) !void {
    const testing = std.testing;
    const source = "<x-tag  DATA-k='old' a='>' data-K=unused disabled>old</x-tag>";
    var doc = try parseFragment(
        allocator,
        source,
        .{ .name = "div" },
        .{},
    );
    defer doc.deinit();
    const id = doc.find(.{ .tag = "x-tag" }).?;
    try doc.setAttribute(
        id,
        "data-k",
        "<&\"x",
        .{},
    );

    try testing.expectEqualStrings(
        "<x-tag  DATA-k=\"&lt;&amp;&quot;x\" a='>' disabled>old</x-tag>",
        doc.source,
    );
    const tag = doc.nodes[doc.find(.{ .tag = "x-tag" }).?];
    const text = tag.first_child;
    try doc.setText(text, tag.attribute("data-k").?, .{});

    const updated = doc.nodes[doc.find(.{ .tag = "x-tag" }).?];
    try testing.expectEqualStrings(
        "<&\"x",
        doc.nodes[updated.first_child].value,
    );
    try doc.setAttribute(
        doc.find(.{ .tag = "x-tag" }).?,
        "DISABLED",
        null,
        .{},
    );
    try doc.setAttribute(
        doc.find(.{ .tag = "x-tag" }).?,
        "title",
        "Hello",
        .{},
    );

    try testing.expectEqualStrings(
        "<x-tag title=\"Hello\"  DATA-k=\"&lt;&amp;&quot;x\" a='>'>&lt;&amp;\"x</x-tag>",
        doc.source,
    );
    try doc.insertRaw(
        doc.find(.{ .tag = "x-tag" }).?,
        .before,
        "<br>",
        .{},
    );
    try doc.insertRaw(
        doc.find(.{ .tag = "x-tag" }).?,
        .after,
        "<hr>",
        .{},
    );
    try doc.remove(doc.find(.{ .tag = "x-tag" }).?, .{});

    try testing.expectEqualStrings("<br><hr>", doc.source);
}

test "HTML escaped edits preserve unrelated spelling and handle allocator failures" {
    const testing = std.testing;
    const alloc = std.testing.allocator;
    try testing.checkAllAllocationFailures(alloc, editMarkup, .{});

    const source = "<script>x</script><p>y</p>";
    var dom = try parse(alloc, source, .{});
    defer dom.deinit();
    const p = dom.find(.{ .tag = "p" }).?;
    const script = dom.find(.{ .tag = "script" }).?;

    try testing.expectError(
        error.RawTextContext,
        dom.setText(dom.nodes[script].first_child, "x", .{}),
    );
    try testing.expectError(error.InvalidAttributeName, dom.setAttribute(
        p,
        "a b",
        "x",
        .{},
    ));
    try testing.expectError(
        error.MemoryLimit,
        dom.setAttribute(p, "a", "x", .{ .limits = .{ .max_parse_bytes = 1 } }),
    );
    try testing.expectError(
        error.InputLimit,
        dom.setText(dom.nodes[p].first_child, "<", .{ .limits = .{ .max_input_bytes = 3 } }),
    );
    try testing.expectError(
        error.InvalidUtf8,
        dom.setAttribute(p, "a", "\xff", .{ .strict_utf8 = true }),
    );
    try testing.expectEqualStrings(source, dom.source);
}

test "HTML edits keep leading line feeds and reject merged wrapper attributes" {
    const testing = std.testing;
    const alloc = std.testing.allocator;
    var dom = try parse(alloc, "<body><body id=x><textarea>old</textarea>", .{});
    defer dom.deinit();
    const body = dom.find(.{ .tag = "body" }).?;

    try testing.expectError(error.MergedAttributes, dom.setAttribute(
        body,
        "id",
        null,
        .{},
    ));
    const text = dom.nodes[dom.find(.{ .tag = "textarea" }).?].first_child;
    const value = "\n</textarea><p>\r";
    try dom.setText(text, value, .{});
    const updated = dom.nodes[dom.find(.{ .tag = "textarea" }).?].first_child;

    try testing.expectEqualStrings(value, dom.nodes[updated].value);
    const updated_body = dom.nodes[dom.find(.{ .tag = "body" }).?];
    try testing.expectEqualStrings("x", updated_body.attribute("id").?);
}

fn exerciseDom(allocator: std.mem.Allocator) !void {
    const testing = std.testing;
    const source = "<!DOCTYPE HTML><body><x-card DATA-a='&amp;' data-A='duplicate'>Hi</x-card>";
    var doc = try parse(allocator, source, .{});
    defer doc.deinit();
    const root = doc.nodes[0];
    const html_id = doc.nodes[root.first_child].next_sibling;
    const head = doc.nodes[html_id].first_child;
    const body = doc.nodes[head].next_sibling;
    const card = doc.nodes[body].first_child;

    try testing.expectEqualStrings("x-card", doc.nodes[card].name);
    try testing.expectEqualStrings("&", doc.nodes[card].attribute("Data-A").?);
    try testing.expectEqual(1, doc.nodes[card].attributes.len);
    try testing.expect(doc.diagnostics.len > 0);
    try testing.expectError(error.ImpliedElement, doc.replaceRaw(head, "", .{}));
    try testing.expectError(error.InvalidNode, doc.replaceRaw(HtmlDocument.none, "", .{}));
    try testing.expectError(
        error.InputLimit,
        doc.replaceRaw(card, "", .{ .limits = .{ .max_input_bytes = 1 } }),
    );
    try testing.expectEqualStrings(source, doc.source);
    try doc.replaceRaw(card, doc.raw(doc.nodes[card].first_child).?, .{});

    try testing.expectEqualStrings("<!DOCTYPE HTML><body>Hi", doc.source);
}

test "HTML document edits are atomic and own their storage" {
    const testing = std.testing;
    const alloc = std.testing.allocator;
    try testing.checkAllAllocationFailures(alloc, exerciseDom, .{});

    try testing.expectError(
        error.MemoryLimit,
        parse(alloc, "hello", .{ .limits = .{ .max_parse_bytes = 2 } }),
    );
    try testing.expectError(
        error.NodeLimit,
        parse(alloc, "", .{ .limits = .{ .max_nodes = 3 } }),
    );
    try testing.expectError(
        error.DepthLimit,
        parse(alloc, "<table><td>", .{ .limits = .{ .max_depth = 4 } }),
    );
    try testing.expectError(
        error.InvalidUtf8,
        parse(alloc, "\xff", .{ .strict_utf8 = true }),
    );
}
