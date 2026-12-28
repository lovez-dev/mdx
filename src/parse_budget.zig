//! Meter live allocation requests across both parser arenas and the document.
//! This proxy stores no allocation headers. Parsed documents can switch back
//! to the backing allocator before the stack-local budget goes out of scope.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Budget = @This();

backing: Allocator,
remaining: usize,
exceeded: bool = false,

/// The vtable borrows this budget by address. Keep it stationary while any
/// client uses the proxy. Only allocation denial sets exceeded, since a
/// refused resize or remap can still be followed by an allocation attempt.
pub fn allocator(self: *Budget) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        },
    };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (len > self.remaining) {
        self.exceeded = true;
        return null;
    }
    const ptr = self.backing.rawAlloc(len, alignment, ra) orelse return null;
    self.remaining -= len;
    return ptr;
}

fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (len -| buf.len > self.remaining) return false;
    if (!self.backing.rawResize(buf, alignment, len, ra)) return false;
    self.remaining = self.remaining + buf.len - len;
    return true;
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (len -| buf.len > self.remaining) return null;
    const ptr = self.backing.rawRemap(buf, alignment, len, ra) orelse return null;
    self.remaining = self.remaining + buf.len - len;
    return ptr;
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    self.backing.rawFree(buf, alignment, ra);
    self.remaining += buf.len;
}

test "free restores the parse budget and failed requests do not consume it" {
    const testing = std.testing;
    var budget = Budget{ .backing = testing.allocator, .remaining = 8 };
    const memory = budget.allocator();
    {
        const bytes = try memory.alloc(u8, 5);
        defer memory.free(bytes);

        try testing.expectError(error.OutOfMemory, memory.alloc(u8, 4));
        try testing.expect(budget.exceeded);
        try testing.expectEqual(3, budget.remaining);
    }
    try testing.expectEqual(8, budget.remaining);

    const full = try memory.alloc(u8, 8);
    defer memory.free(full);
    try testing.expectEqual(0, budget.remaining);
}

test "backing allocator failure does not signal a parse budget violation" {
    var budget = Budget{ .backing = std.testing.failing_allocator, .remaining = 8 };
    try std.testing.expectError(error.OutOfMemory, budget.allocator().alloc(u8, 1));
    try std.testing.expect(!budget.exceeded);
    try std.testing.expectEqual(8, budget.remaining);
}
