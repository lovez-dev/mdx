//! One reusable parser slot. The caller owns the buffer and borrowed source.
//! Keep the workspace at a stable address between parse and reset.
//! Each parse invalidates the previous result before attempting the next one.
//! Keep source immutable until reset or the next parse. The workspace releases
//! its document, including fallback allocations, even when the next parse fails.

const std = @import("std");
const parser = @import("parser.zig");
const ast = @import("ast/document.zig");
const Options = ast.Options;
const Document = ast.Document;
const Self = @This();

storage: std.heap.BufferFirstAllocator,
current: ?Document = null,

/// Reserve buffer exclusively for this workspace until deinit. Keep fallback
/// available for overflow allocations and keep the input outside buffer.
pub fn init(buffer: []u8, fallback: std.mem.Allocator) Self {
    return .{ .storage = .init(buffer, fallback) };
}

/// Invalidate the previous result, including any fallback allocations.
pub fn reset(self: *Self) void {
    if (self.current) |*doc| doc.deinit();
    self.current = null;
    self.storage.fixed_buffer_allocator.reset();
}

pub fn deinit(self: *Self) void {
    self.reset();
    self.* = undefined;
}

/// The workspace owns the result. Do not pass slices from the previous
/// document as input or option data, since reset runs before parsing.
pub fn parseMarkdown(self: *Self, source: []const u8, options: Options) !*const Document {
    self.reset();
    self.current = try parser.parseMarkdown(self.storage.allocator(), source, options);
    return &self.current.?;
}

/// Map a fragment into the same slot as parseMarkdown, with the same
/// borrowing and reset rules. A failed parse leaves the slot empty.
pub fn parseHtml(self: *Self, source: []const u8, options: Options) !*const Document {
    self.reset();
    self.current = try parser.parseHtml(self.storage.allocator(), source, options);
    return &self.current.?;
}

test "workspace reuses storage and resets after a failed parse" {
    const testing = std.testing;
    var buf: [4096]u8 = undefined;
    var slot = init(&buf, testing.allocator);
    defer slot.deinit();

    const first = try slot.parseMarkdown("**one**", .{});
    try testing.expect(first.root.first_child != .none);
    const paragraph = first.node(first.root.first_child);
    try testing.expect(first.node(paragraph.first_child).data == .strong);
    const high = slot.storage.fixed_buffer_allocator.end_index;
    _ = try slot.parseMarkdown("**one**", .{});
    try testing.expectEqual(high, slot.storage.fixed_buffer_allocator.end_index);
    try testing.expectError(error.InvalidUtf8, slot.parseHtml("\xff", .{ .strict_utf8 = true }));

    const html = try slot.parseHtml("<b>test</b>", .{});
    try testing.expect(html.root.first_child != .none);
    try testing.expectEqualStrings("<b>test</b>", html.source);
    slot.reset();
    try testing.expectEqual(0, slot.storage.fixed_buffer_allocator.end_index);
}
