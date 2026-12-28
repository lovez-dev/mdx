//! Push tokenizer. Serialize access to each stream. Between feeds the buffer
//! retains only the unresolved suffix but keeps its capacity until deinit.

const std = @import("std");
const tokens = @import("tokens.zig");
const html = @import("tree.zig");
const lex = @import("lex.zig");
const Budget = @import("../parse_budget.zig");
const Stream = @This();
const Slice = []const u8;

/// Half-open input byte range and diagnostics use absolute stream positions.
/// Adjacent batches may split a text run. All slices, including nested token
/// strings and attributes, expire when receive returns.
pub const Batch = struct {
    start: usize,
    end: usize,
    tokens: []const tokens.Token,
    errors: []const lex.Issue,
};

/// Called synchronously by feed or finish. A consumer error propagates to
/// the caller and closes the stream. Reentrant feed and finish return
/// StreamClosed. Never deinitialize the stream inside receive.
pub const Consumer = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, Batch) anyerror!void,
};

options: tokens.Options,
consumer: Consumer,
budget: Budget,
pending: std.ArrayList(u8) = .empty,
cursor: usize = 0,
offset: usize = 0,
line: usize = 1,
col: usize = 1,
spent: usize = 0,
emitted: usize = 0,
reported: usize = 0,
closed: bool = false,
receiving: bool = false,
entity: bool = false,
comment_body: usize = 0,
mode: enum {
    data,
    tag,
    before,
    attr,
    after,
    value,
    unquoted,
    single,
    double,
    bogus,
    comment,
    raw,
} = .data,
script: enum { normal, escaped, double } = .normal,

/// Keep last_start_tag unchanged and the callback context and cancellation
/// flag alive through the last feed or finish. After successful init, always
/// call deinit, even when abandoning the stream without finishing.
pub fn init(a: std.mem.Allocator, opts: tokens.Options, consumer: Consumer) !Stream {
    if (opts.last_start_tag.len > opts.limits.max_input_bytes) return error.InputLimit;
    for (opts.last_start_tag) |c| if (html.isSpace(c) or c == '/' or c == '>')
        return error.InvalidContext;
    return .{
        .options = opts,
        .consumer = consumer,
        .mode = if (opts.state == .data) .data else .raw,
        .budget = .{ .backing = a, .remaining = opts.limits.max_parse_bytes },
    };
}

pub fn deinit(self: *Stream) void {
    self.pending.deinit(self.budget.allocator());
    self.* = undefined;
}

/// Chunks may split UTF-8 and markup. Reuse bytes freely after this call.
/// A processing or callback error closes the stream without rolling back batches.
pub fn feed(self: *Stream, bytes: Slice) !void {
    if (self.closed or self.receiving) return error.StreamClosed;
    errdefer self.closed = true;
    if (bytes.len > self.options.limits.max_input_bytes - self.offset - self.pending.items.len)
        return error.InputLimit;
    try self.options.limits.charge(&self.spent, bytes.len);
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, 8192);
        self.pending.appendSlice(self.budget.allocator(), rest[0..n]) catch |err|
            return if (self.budget.exceeded) error.MemoryLimit else err;
        rest = rest[n..];
        const end = self.boundary();
        if (end != 0) try self.deliver(end);
    }
}

/// Flush unresolved input at EOF. The stream stays closed even if delivery fails.
pub fn finish(self: *Stream) !void {
    if (self.closed or self.receiving) return error.StreamClosed;
    self.closed = true;
    try self.options.limits.check();
    if (self.pending.items.len != 0 or self.options.state != .data)
        try self.deliver(self.pending.items.len);
}

fn deliver(self: *Stream, end: usize) !void {
    var opts = self.options;
    opts.limits.max_nodes -= self.emitted;
    opts.limits.max_diagnostics -= self.reported;
    opts.limits.max_diagnostic_bytes -= self.reported * @sizeOf(lex.Issue);
    opts.limits.max_parse_bytes = self.budget.remaining;
    const bytes = self.pending.items[0..end];
    var result = try tokens.tokenize(self.budget.backing, bytes, opts);
    defer result.deinit();
    try opts.limits.charge(&self.spent, result.tokens.len);
    self.emitted += result.tokens.len;
    self.reported += result.errors.len;
    // The tokenizer owns mutable issue storage and exposes a read-only
    // view. This batch has no readers yet. Only its first line continues
    // the previous batch's column numbering.
    for (@constCast(result.errors)) |*e| {
        e.offset += self.offset;
        e.end_offset += self.offset;
        if (e.line == 1) e.col += self.col - 1;
        e.line += self.line - 1;
    }
    self.receiving = true;
    defer self.receiving = false;
    try self.consumer.receive(self.consumer.context, .{
        .start = self.offset,
        .end = self.offset + end,
        .tokens = result.tokens,
        .errors = result.errors,
    });
    var i: usize = 0;
    while (i < end) {
        const n = lex.width(bytes[i..]);
        if (bytes[i] == '\r' or bytes[i] == '\n') {
            if (bytes[i] != '\n' or i == 0 or bytes[i - 1] != '\r') self.line += 1;
            self.col = 1;
        } else self.col += if (n == 4) @as(usize, 2) else 1;
        i += n;
    }
    self.offset += end;
    self.cursor -|= end;
    self.comment_body -|= end;
    const tail = self.pending.items[end..];
    std.mem.copyForwards(u8, self.pending.items[0..tail.len], tail);
    self.pending.items.len = tail.len;
    if (self.options.state != .plaintext and self.mode != .raw) self.options.state = .data;
}

// Track only token boundaries. Decoding, recovery and diagnostics run through
// the ordinary tokenizer once, after each prefix can no longer change.
fn boundary(self: *Stream) usize {
    var safe: usize = 0;
    const bytes = self.pending.items;
    while (self.cursor < bytes.len) : (self.cursor += 1) {
        const i = self.cursor;
        const rest = bytes[i..];
        const c = rest[0];
        switch (self.mode) {
            .data => {
                // A cut before the next code point cannot bisect a UTF-8
                // sequence, CRLF, dangling tag opener or character reference.
                if (i - safe >= 4096 and !self.entity and c & 0xc0 != 0x80 and
                    bytes[i - 1] != '\r' and bytes[i - 1] != '<' and
                    !std.mem.endsWith(u8, bytes[0..i], "</"))
                    safe = i;
                self.entity = c == '&' or (self.entity and (std.ascii.isAlphanumeric(c) or
                    c == '#'));
                if (c != '<') continue;
                if (rest.len < 2) break;
                switch (rest[1]) {
                    '!' => {
                        if (rest.len < 4 and std.mem.startsWith(u8, "<!--", rest)) break;
                        if (std.mem.startsWith(u8, rest, "<!--")) {
                            self.mode = .comment;
                            self.comment_body = i + 4;
                            self.cursor += 3;
                        } else {
                            self.mode = .bogus;
                            self.cursor += 1;
                        }
                    },
                    '?' => {
                        self.mode = .bogus;
                        self.cursor += 1;
                    },
                    '/' => {
                        if (rest.len < 3) break;
                        self.mode = if (std.ascii.isAlphabetic(rest[2])) .tag else .bogus;
                        self.cursor += 1;
                    },
                    else => if (std.ascii.isAlphabetic(rest[1])) {
                        self.mode = .tag;
                        self.cursor += 1;
                    },
                }
                continue;
            },
            .comment => {
                if (c != '>') continue;
                const before = bytes[self.comment_body..i];
                if (before.len != 0 and !std.mem.eql(u8, before, "-") and
                    !std.mem.endsWith(u8, before, "--") and
                    !std.mem.endsWith(u8, before, "--!")) continue;
            },
            .bogus => if (c != '>') continue,
            .single, .double => {
                if (c == if (self.mode == .single) @as(u8, '\'') else '"') self.mode = .before;
                continue;
            },
            .raw => {
                const state = self.options.state;
                if (state == .plaintext) {
                    if (i - safe >= 4096 and c & 0xc0 != 0x80 and bytes[i - 1] != '\r') safe = i;
                    continue;
                }
                if (state == .cdata_section) {
                    if (c != '>' or !std.mem.endsWith(u8, bytes[0..i], "]]")) continue;
                } else {
                    if (state == .script_data and self.script != .normal and c == '-') {
                        if (rest.len < 3) break;
                        if (std.mem.startsWith(u8, rest, "-->")) {
                            self.script = .normal;
                            self.cursor += 2;
                            continue;
                        }
                    }
                    if (c != '<') continue;
                    const name = self.options.last_start_tag;
                    if (rest.len < name.len +| 3) break;
                    if (self.script != .double and name.len != 0 and rest[1] == '/' and
                        std.ascii.eqlIgnoreCase(rest[2..][0..name.len], name) and
                        html.nameEnd(rest[2 + name.len]))
                    {
                        self.mode = .tag;
                        self.cursor += name.len + 1;
                        continue;
                    }
                    if (state == .script_data) {
                        if (rest.len < 9) break;
                        if (self.script == .normal and std.mem.startsWith(u8, rest, "<!--")) {
                            self.script = .escaped;
                            self.cursor += 1;
                        } else if (self.script == .double and
                            std.ascii.startsWithIgnoreCase(rest, "</script") and
                            html.nameEnd(rest[8]))
                        {
                            self.script = .escaped;
                            self.cursor += 7;
                        } else if (self.script == .escaped and
                            std.ascii.startsWithIgnoreCase(rest, "<script") and
                            html.nameEnd(rest[7]))
                        {
                            self.script = .double;
                            self.cursor += 6;
                        }
                    }
                    continue;
                }
            },
            else => {
                if (c != '>') {
                    const space = html.isSpace(c);
                    switch (self.mode) {
                        .tag => if (space or c == '/') {
                            self.mode = .before;
                        },
                        .before => if (!space and c != '/') {
                            self.mode = .attr;
                        },
                        .attr, .after => {
                            self.mode = if (space) .after else switch (c) {
                                '=' => .value,
                                '/' => .before,
                                else => .attr,
                            };
                        },
                        .value => if (!space) {
                            self.mode = switch (c) {
                                '\'' => .single,
                                '"' => .double,
                                else => .unquoted,
                            };
                        },
                        .unquoted => if (space) {
                            self.mode = .before;
                        },
                        else => unreachable,
                    }
                    continue;
                }
            },
        }
        self.mode = .data;
        safe = i + 1;
    }
    return safe;
}

test "streaming: early batches, UTF-8, cancellation, budgets and errors" {
    const t = std.testing;
    const a = t.allocator;
    const Sink = struct {
        fn receive(_: ?*anyopaque, _: Stream.Batch) !void {}
    };
    const out = Stream.Consumer{ .receive = Sink.receive };
    var stream = try Stream.init(a, .{
        .strict_utf8 = true,
        .limits = .{ .max_nodes = 2 },
    }, out);
    defer stream.deinit();
    try stream.feed("<p>🙂<x");
    try t.expectEqual(3, stream.offset);
    try t.expectError(error.NodeLimit, stream.feed(">"));
    try t.expectError(error.StreamClosed, stream.feed(""));

    var bad = try Stream.init(a, .{ .strict_utf8 = true }, out);
    defer bad.deinit();
    try bad.feed("\xf0\x9f");
    try t.expectError(error.InvalidUtf8, bad.finish());

    var flag = std.atomic.Value(bool).init(false);
    var stopped = try Stream.init(a, .{ .limits = .{ .cancellation = &flag } }, out);
    defer stopped.deinit();
    try stopped.feed("<x>");
    flag.store(true, .monotonic);
    try t.expectError(error.Cancelled, stopped.feed("!"));

    var plain = try Stream.init(a, .{}, out);
    defer plain.deinit();
    const word = "汉字🙂";
    var text: [word.len * 2000]u8 = undefined;
    for (0..2000) |i| @memcpy(text[i * word.len ..][0..word.len], word);
    try plain.feed(&text);
    try t.expect(plain.pending.items.len <= 4100);
    try plain.finish();

    var diagnostics = try Stream.init(a, .{ .limits = .{ .max_diagnostics = 1 } }, out);
    defer diagnostics.deinit();
    try diagnostics.feed("<x a a>");
    try t.expectError(error.DiagnosticLimit, diagnostics.feed("<y b b>"));
}
