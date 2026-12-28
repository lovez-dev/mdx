//! Bounded output and line prefixes for nested Markdown containers.

const std = @import("std");
const ast = @import("../ast/document.zig");
const Options = ast.Options;
const Document = ast.Document;
const Writer = std.Io.Writer;

pub const Output = struct {
    writer: Writer,
    destination: *Writer,
    remaining: usize,
    exceeded: bool = false,
    prefix: []const u8 = "",
    pending: bool = false,

    /// Borrow destination and buffer until the embedded writer is flushed.
    /// Pass that field by pointer. The drain callback uses fieldParentPtr
    /// to recover the enclosing Output, so a standalone writer copy is invalid.
    pub fn init(destination: *Writer, buffer: []u8, limit: usize) Output {
        return .{
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
            .destination = destination,
            .remaining = limit,
        };
    }

    fn emit(self: *Output, bytes: []const u8) Writer.Error!void {
        if (bytes.len > self.remaining) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.remaining -= bytes.len;
        try self.destination.writeAll(bytes);
    }

    fn send(self: *Output, bytes: []const u8) Writer.Error!void {
        if (self.prefix.len == 0) return self.emit(bytes);
        // A newline can end a drain. Delay its prefix until the next byte
        // tells us whether to trim indentation on an empty line.
        var rest = bytes;
        while (rest.len > 0) {
            if (self.pending) {
                const prefix = if (rest[0] == '\n')
                    std.mem.trimEnd(u8, self.prefix, " ")
                else
                    self.prefix;
                try self.emit(prefix);
            }
            const newline = std.mem.findScalar(u8, rest, '\n');
            self.pending = newline != null;
            const end = if (newline) |i| i + 1 else rest.len;
            try self.emit(rest[0..end]);
            rest = rest[end..];
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Output = @alignCast(@fieldParentPtr("writer", w));
        try self.send(w.buffered());
        w.end = 0;
        var total: usize = 0;
        for (data, 0..) |part, i| {
            if (part.len == 0) continue;
            const count = if (i + 1 == data.len) splat else 1;
            for (0..count) |_| try self.send(part);
            total += part.len * count;
        }
        return total;
    }
};

/// Enforce the output budget after the caller has validated the document.
pub fn writeValidated(
    doc: *const Document,
    writer: *std.Io.Writer,
    options: Options,
    comptime render: anytype,
) !void {
    var buffer: [1024]u8 = undefined;
    var out = Output.init(writer, &buffer, options.limits.max_output_bytes);
    render(doc, &out.writer, options) catch |err| {
        if (out.exceeded) return error.OutputLimit;
        return err;
    };
    out.writer.flush() catch |err| {
        if (out.exceeded) return error.OutputLimit;
        return err;
    };
}

/// Allocate independent output from a validated tree. Free with allocator.
pub fn renderValidated(
    allocator: std.mem.Allocator,
    doc: *const Document,
    options: Options,
    comptime render: anytype,
) ![]u8 {
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    const result = writeValidated(doc, &output.writer, options, render);
    result catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return output.toOwnedSlice();
}
