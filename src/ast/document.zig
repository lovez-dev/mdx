//! IDs belong to one document and survive node growth, moves and detachment.
//! The root lives outside the node array. Keep IDs across edits and look up
//! fresh pointers after allocating nodes or moving the document itself.

const std = @import("std");
pub const Callbacks = @import("../plugin.zig").Callbacks(@This());
pub const Options = @import("../options.zig").OptionsFor(Callbacks.Plugin);
const Limits = @import("../options.zig").Limits;
pub const depth_ceiling = Limits.depth_ceiling;
const Allocator = std.mem.Allocator;

pub const NodeId = enum(u32) {
    root = 0,
    none = 0xffffffff,
    _,

    /// Numeric ID. Non-root nodes occupy slot index() - 1 in the node array.
    pub fn index(self: NodeId) usize {
        return @backingInt(self);
    }
};

/// Half-open byte offsets in the original input, when known.
pub const Span = struct { start: usize, end: usize };
pub const List = struct { ordered: bool = false, start: u32 = 1, tight: bool = true };
pub const Item = struct { checked: ?bool = null, value: ?i32 = null };

/// IDs and space-separated classes share the same name syntax. The check
/// restricts ASCII punctuation but does not validate UTF-8.
pub const Attributes = struct {
    id: ?[]const u8 = null,
    classes: []const u8 = "",

    pub fn valid(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| {
            if (c < 128 and !std.ascii.isAlphanumeric(c) and
                std.mem.findScalar(u8, "_-:.", c) == null) return false;
        }
        return true;
    }
};
pub const CodeBlock = struct { info: []const u8 = "", literal: []const u8 };
pub const Link = struct { destination: []const u8, title: ?[]const u8 = null };
pub const Align = enum { none, left, center, right };

/// Slice fields borrow their bytes. For manually constructed nodes, keep
/// them immutable while the payload is in use or store them via Document.text.
pub const Data = union(enum) {
    document,
    paragraph,
    heading: u8,
    block_quote,
    list: List,
    list_item: Item,
    code_block: CodeBlock,
    thematic_break,
    html_block: []const u8,
    text: []const u8,
    soft_break,
    hard_break,
    emphasis,
    strong,
    code_span: []const u8,
    link: Link,
    image: Link,
    html_inline: []const u8,
    strikethrough,
    table,
    table_row,
    table_cell: Align,
    footnote: []const u8,
    footnote_ref: []const u8,
    math: []const u8,
    math_block: []const u8,
    front_matter: []const u8,
    container: []const u8,
    citation: []const u8,
    abbreviation: []const u8,
    abbreviation_definition: struct { name: []const u8, title: []const u8 },
    emoji: struct { name: []const u8, value: []const u8 },
    alert: struct { name: []const u8, title: []const u8 },
    definition_list,
    term,
    definition,
    wiki_link: []const u8,
    highlight,
    subscript,
    superscript,
    custom: struct { name: []const u8, literal: []const u8 },
};

pub const Node = struct {
    parent: NodeId = .none,
    first_child: NodeId = .none,
    last_child: NodeId = .none,
    prev: NodeId = .none,
    next: NodeId = .none,
    span: ?Span = null,
    data: Data,
};

/// The span is optional for generated or merged content. Document.loss
/// records the reason a conversion may change the input.
pub const Diagnostic = struct {
    kind: Kind,
    span: ?Span,
    reason: ?Reason = null,
    pub const Kind = enum { unsupported_html, lossy_conversion, malformed_html };
    pub const Reason = enum {
        attribute,
        element,
        discarded,
        unsafe_url,
        merged_boundary,
        changed_text,
        changed_structure,
        changed_attributes,
        missing_node,
        extra_node,
    };
};

pub const Event = struct { id: NodeId, phase: enum { enter, leave }, depth: usize };

/// Borrows the document at a stable address. Each visited node yields enter
/// and leave events, with depth zero at the starting node. Keep links unchanged.
pub const Walker = struct {
    doc: *const Document,
    start: NodeId,
    current: Event,

    pub fn next(self: *Walker) ?Event {
        const e = self.current;
        if (e.id == .none) return null;
        const n = self.doc.node(e.id);
        if (e.phase == .enter) {
            if (n.first_child == .none) {
                self.current.phase = .leave;
            } else {
                self.current.id = n.first_child;
                self.current.depth += 1;
            }
        } else if (e.id == self.start) {
            self.current.id = .none;
        } else if (n.next != .none) {
            self.current.id = n.next;
            self.current.phase = .enter;
        } else {
            self.current.id = n.parent;
            self.current.depth -= 1;
        }
        return e;
    }
};

pub const Document = struct {
    allocator: Allocator,
    source: []const u8,
    options: Options,
    root: Node = .{ .data = .document },
    nodes: std.ArrayList(Node) = .empty,
    pool: std.heap.ArenaAllocator,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    work: usize = 0,
    heading_attributes: std.AutoHashMapUnmanaged(NodeId, Attributes) = .empty,

    /// Keep the allocator, immutable source and borrowed option data alive
    /// until deinit. Transfer ownership on move and deinitialize only once.
    pub fn init(allocator: Allocator, source: []const u8, options: Options) Document {
        return .{
            .allocator = allocator,
            .source = source,
            .options = options,
            .pool = .init(allocator),
            .root = .{
                .data = .document,
                .span = .{ .start = 0, .end = source.len },
            },
        };
    }

    pub fn deinit(self: *Document) void {
        self.heading_attributes.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.pool.deinit();
        self.* = undefined;
    }

    /// Check cancellation and charge work against this document's running total.
    pub fn charge(self: *Document, count: usize) !void {
        try self.options.limits.charge(&self.work, count);
    }

    /// Append a diagnostic within the configured limits. Appending may
    /// invalidate slices of diagnostics.items. Plugins are notified at finalization.
    pub fn warn(self: *Document, kind: Diagnostic.Kind, span: ?Span) !void {
        if (self.diagnostics.items.len >= self.options.limits.max_nodes) return error.NodeLimit;
        const limits = self.options.limits;
        const capacity = limits.max_diagnostic_bytes / @sizeOf(Diagnostic);
        const count = @min(limits.max_diagnostics, capacity);
        const len = self.diagnostics.items.len;
        if (len >= count) return error.DiagnosticLimit;
        if (len == self.diagnostics.capacity) {
            const cap = @min(count, std.ArrayList(Diagnostic).growCapacity(len + 1));
            try self.diagnostics.ensureTotalCapacityPrecise(self.allocator, cap);
        }
        self.diagnostics.appendAssumeCapacity(.{ .kind = kind, .span = span });
    }

    pub fn loss(self: *Document, reason: Diagnostic.Reason, span: ?Span) !void {
        try self.warn(.lossy_conversion, span);
        self.diagnostics.items[self.diagnostics.items.len - 1].reason = reason;
    }

    /// Definitions contain either inline children or blocks. Renderers use
    /// the first child to choose the layout for the entire definition.
    pub fn definitionHasBlocks(self: *const Document, id: NodeId) bool {
        const n = self.node(id);
        if (n.data != .definition or n.first_child == .none) return false;
        return switch (self.node(n.first_child).data) {
            .paragraph,
            .heading,
            .list,
            .definition_list,
            .code_block,
            .html_block,
            .block_quote,
            .thematic_break,
            .table,
            .alert,
            .container,
            .footnote,
            .math_block,
            => true,
            else => false,
        };
    }

    /// Borrow the first node's front matter without its fences or YAML decoding.
    pub fn frontMatter(self: *const Document) ?[]const u8 {
        const first = self.root.first_child;
        if (first == .none or self.node(first).data != .front_matter) return null;
        const raw = self.node(first).data.front_matter;
        const begin = std.mem.findScalar(u8, raw, '\n') orelse return null;
        const end = std.mem.findScalarLast(u8, raw, '\n') orelse return null;
        return if (begin == end) "" else raw[begin + 1 .. end];
    }

    /// Borrow the first matching top-level value from the front matter.
    /// Quotes and trailing comments are part of the returned bytes.
    pub fn metadata(self: *const Document, key: []const u8) ?[]const u8 {
        if (key.len == 0) return null;
        var lines = std.mem.splitScalar(u8, self.frontMatter() orelse return null, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#' or std.ascii.isWhitespace(line[0])) continue;
            const i = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line[0..i], " \t"), key))
                return std.mem.trim(u8, line[i + 1 ..], " \t");
        }
        return null;
    }

    pub fn attributes(self: *const Document, id: NodeId) Attributes {
        return self.heading_attributes.get(id) orelse .{};
    }

    /// Store validated heading metadata via text(). An empty set clears it.
    pub fn setAttributes(self: *Document, id: NodeId, attrs: Attributes) !void {
        if (!self.contains(id) or self.node(id).data != .heading) return error.InvalidNode;
        if (attrs.id) |name| {
            if (!Attributes.valid(name)) return error.InvalidAttributeName;
        }
        if (attrs.classes.len != 0) {
            var classes = std.mem.splitScalar(u8, attrs.classes, ' ');
            while (classes.next()) |name| {
                if (!Attributes.valid(name)) return error.InvalidAttributeName;
            }
        } else if (attrs.id == null) {
            _ = self.heading_attributes.remove(id);
            return;
        }
        try self.heading_attributes.put(self.allocator, id, .{
            .id = if (attrs.id) |name| try self.text(name) else null,
            .classes = try self.text(attrs.classes),
        });
    }

    /// Reuse slices of source and copy other bytes into the document arena.
    /// The result is valid until deinit and must not be freed separately.
    pub fn text(self: *Document, bytes: []const u8) ![]const u8 {
        if (bytes.len == 0) return "";
        // A slice below source wraps to an out-of-range offset. Check the
        // start before subtracting, without forming a potentially overflowing end.
        const offset = @intFromPtr(bytes.ptr) -% @intFromPtr(self.source.ptr);
        if (offset <= self.source.len and bytes.len <= self.source.len - offset) return bytes;
        return self.pool.allocator().dupe(u8, bytes);
    }

    /// Check the allocated ID range, including detached nodes. A numeric ID
    /// cannot identify which document originally issued it.
    pub fn contains(self: *const Document, id: NodeId) bool {
        return id != .none and id.index() <= self.nodes.items.len;
    }

    /// Requires a live ID from this document. Node growth may invalidate the pointer.
    pub fn node(self: *const Document, id: NodeId) *const Node {
        return if (id == .root) &self.root else &self.nodes.items[id.index() - 1];
    }

    /// Requires a live ID from this document. Reacquire the pointer after
    /// adding nodes. Edit only data and span directly, using tree operations for links.
    pub fn nodeMut(self: *Document, id: NodeId) *Node {
        return if (id == .root) &self.root else &self.nodes.items[id.index() - 1];
    }

    fn reserveNode(self: *Document, data: Data) !NodeId {
        try self.charge(1);
        const index = self.nodes.items.len + 1;
        if (index >= @backingInt(NodeId.none) or index >= self.options.limits.max_nodes)
            return error.NodeLimit;
        if (data == .document) return error.InvalidNode;
        if (index > self.nodes.capacity) {
            // The inline root counts against max_nodes but needs no array slot.
            const limit = @min(self.options.limits.max_nodes, @backingInt(NodeId.none)) - 1;
            const target = std.ArrayList(Node).growCapacity(index);
            try self.nodes.ensureTotalCapacityPrecise(self.allocator, @min(target, limit));
        }
        return @fromBackingInt(@intCast(index));
    }

    /// Allocate a detached node. Payload strings are borrowed, so use text()
    /// for transient bytes. Detached nodes still count toward max_nodes.
    pub fn create(self: *Document, data: Data) !NodeId {
        const id = try self.reserveNode(data);
        self.nodes.appendAssumeCapacity(.{ .data = data });
        return id;
    }

    /// Create a last child, with the same borrowing contract as create().
    pub fn add(self: *Document, parent: NodeId, data: Data) !NodeId {
        return addSpanned(
            self,
            parent,
            data,
            null,
        );
    }

    /// Append nonempty input as one text child using the storage rules of text().
    pub fn addText(self: *Document, parent: NodeId, bytes: []const u8) !void {
        if (bytes.len != 0) _ = try self.add(parent, .{ .text = try self.text(bytes) });
    }

    fn attach(self: *Document, parent: NodeId, prev: NodeId, next: NodeId, id: NodeId) void {
        const n = self.nodeMut(id);
        n.parent = parent;
        n.prev = prev;
        n.next = next;
        if (prev == .none) self.nodeMut(parent).first_child = id else self.nodeMut(prev).next = id;
        if (next == .none) self.nodeMut(parent).last_child = id else self.nodeMut(next).prev = id;
    }

    /// Unlink a live subtree without releasing its IDs or payloads.
    pub fn detach(self: *Document, id: NodeId) void {
        const n = self.nodeMut(id);
        if (n.parent == .none) return;
        if (n.prev == .none) {
            self.nodeMut(n.parent).first_child = n.next;
        } else {
            self.nodeMut(n.prev).next = n.next;
        }
        if (n.next == .none) {
            self.nodeMut(n.parent).last_child = n.prev;
        } else {
            self.nodeMut(n.next).prev = n.prev;
        }
        n.parent = .none;
        n.next = .none;
        n.prev = .none;
    }

    fn checkMove(self: *Document, parent: NodeId, child: NodeId) !void {
        if (!self.contains(parent) or !self.contains(child) or child == .root)
            return error.InvalidNode;
        var cursor = parent;
        while (cursor != .none) : (cursor = self.node(cursor).parent) {
            if (cursor == child) return error.Cycle;
        }
    }

    /// Move a subtree to the last child position. Invalid IDs and cycles
    /// leave both parents unchanged. Depth is checked separately by validate.
    pub fn appendChild(self: *Document, parent: NodeId, child: NodeId) !void {
        try self.checkMove(parent, child);
        self.detach(child);
        self.attach(parent, self.node(parent).last_child, .none, child);
    }

    fn place(self: *Document, target: NodeId, child: NodeId, after: bool) !void {
        if (!self.contains(target)) return error.InvalidNode;
        const n = self.node(target);
        try self.checkMove(n.parent, child);
        if (child == target) return;
        self.detach(child);
        if (after) self.attach(
            n.parent,
            target,
            n.next,
            child,
        ) else self.attach(n.parent, n.prev, target, child);
    }

    /// Move child before a target that has a parent. Equal IDs leave it in place.
    pub fn insertBefore(self: *Document, target: NodeId, child: NodeId) !void {
        try self.place(target, child, false);
    }

    /// Move child after a target that has a parent. Equal IDs leave it in place.
    pub fn insertAfter(self: *Document, target: NodeId, child: NodeId) !void {
        try self.place(target, child, true);
    }

    /// Move child into the target's position. A distinct target becomes a
    /// detached subtree and can still be accessed through its original ID.
    pub fn replace(self: *Document, target: NodeId, child: NodeId) !void {
        try self.insertBefore(target, child);
        if (child != target) self.detach(target);
    }

    /// Validate the reachable tree, including link consistency after edits.
    /// The node limit counts all allocated IDs (including the root and detached
    /// nodes). Depth counts edges from the root. Detached links are not traversed.
    pub fn validate(self: *const Document, limits: Limits) !void {
        try limits.check();
        if (self.source.len > limits.max_input_bytes) return error.InputLimit;
        if (self.nodes.items.len >= limits.max_nodes) return error.NodeLimit;
        if (self.root.data != .document or self.root.parent != .none or
            self.root.next != .none or self.root.prev != .none) return error.InvalidNode;

        var walker = self.walk();
        var visited: usize = 0;
        while (walker.next()) |event| {
            if (event.phase == .leave) continue;
            if (event.depth > @min(limits.max_depth, Limits.depth_ceiling)) return error.DepthLimit;
            if (visited > self.nodes.items.len) return error.InvalidNode;
            visited += 1;
            const n = self.node(event.id);
            if (event.id != .root and n.data == .document) return error.InvalidNode;
            if (n.data == .heading and (n.data.heading < 1 or n.data.heading > 6)) {
                return error.InvalidNode;
            }
            if (n.first_child != .none) {
                if (!self.contains(n.first_child)) return error.InvalidNode;
                const first = self.node(n.first_child);
                if (first.parent != event.id or first.prev != .none) return error.InvalidNode;
            } else if (n.last_child != .none) return error.InvalidNode;
            if (n.next != .none) {
                if (!self.contains(n.next)) return error.InvalidNode;
                const next = self.node(n.next);
                if (next.parent != n.parent or next.prev != event.id) return error.InvalidNode;
            } else if (event.id != .root and self.node(n.parent).last_child != event.id) {
                return error.InvalidNode;
            }
        }
    }

    /// Keep tree links unchanged until traversal ends. Editing payloads is safe.
    pub fn walk(self: *const Document) Walker {
        return self.walkFrom(.root);
    }

    /// Traverse a live subtree, including a detached one, without changing links.
    pub fn walkFrom(self: *const Document, id: NodeId) Walker {
        return .{
            .doc = self,
            .start = id,
            .current = .{ .id = id, .phase = .enter, .depth = 0 },
        };
    }
};

/// Append a fresh child with its final links and optional source span.
/// Resolve parent pointers only after the node array has finished growing.
pub fn addSpanned(doc: *Document, parent: NodeId, data: Data, span: ?Span) !NodeId {
    if (!doc.contains(parent)) return error.InvalidNode;
    const id = try doc.reserveNode(data);
    const owner = doc.nodeMut(parent);
    const prev = owner.last_child;
    doc.nodes.appendAssumeCapacity(.{
        .parent = parent,
        .prev = prev,
        .span = span,
        .data = data,
    });
    if (prev == .none) owner.first_child = id else doc.nodeMut(prev).next = id;
    owner.last_child = id;
    return id;
}

test "moves preserve ordering and reject cycles before detaching" {
    const testing = std.testing;
    var doc = Document.init(testing.allocator, "", .{});
    defer doc.deinit();
    const paragraph = try doc.add(.root, .paragraph);
    const quote = try doc.add(.root, .block_quote);
    const nested = try doc.add(quote, .paragraph);

    try testing.expectError(error.Cycle, doc.appendChild(nested, quote));
    try testing.expectEqual(quote, doc.node(nested).parent);
    try testing.expectEqual(NodeId.root, doc.node(quote).parent);

    try doc.insertBefore(paragraph, nested);
    try doc.insertAfter(quote, paragraph);
    try doc.replace(quote, paragraph);

    try testing.expectEqual(nested, doc.root.first_child);
    try testing.expectEqual(paragraph, doc.root.last_child);
    try testing.expectEqual(nested, doc.node(paragraph).prev);
    try testing.expectEqual(NodeId.none, doc.node(quote).parent);

    var walker = doc.walk();
    for ([_]NodeId{ .root, nested, nested, paragraph, paragraph, .root }) |id| {
        try testing.expectEqual(id, walker.next().?.id);
    }
    try testing.expect(walker.next() == null);
}

test "node growth respects the root-inclusive limit and preserves prior IDs" {
    const testing = std.testing;
    const options: Options = .{ .limits = .{ .max_nodes = 2001 } };
    var doc = Document.init(testing.allocator, "", options);
    defer doc.deinit();
    const first = try doc.add(.root, .paragraph);
    for (1..2000) |_| _ = try doc.add(.root, .paragraph);

    try testing.expectEqual(@as(usize, 2000), doc.nodes.capacity);
    try testing.expectError(error.NodeLimit, doc.add(.root, .paragraph));
    try testing.expectEqual(first, doc.root.first_child);
    try doc.validate(options.limits);
}
