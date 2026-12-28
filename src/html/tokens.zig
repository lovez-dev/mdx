//! Standalone HTML tokenization. Initial state is supplied by the caller.
//! Unlike tree construction, start tags do not switch the tokenizer's state.

const std = @import("std");
const html = @import("tree.zig");
const lex = @import("lex.zig");
const decode = @import("decode.zig");
const Budget = @import("../parse_budget.zig");
const Limits = @import("../options.zig").Limits;
const Allocator = std.mem.Allocator;
const Slice = []const u8;

pub const State = enum { data, plaintext, rcdata, rawtext, script_data, cdata_section };
pub const Options = struct {
    state: State = .data,
    /// Bare tag name used to recognize an appropriate end tag when the
    /// initial state is RCDATA, raw text or script data.
    last_start_tag: Slice = "",
    strict_utf8: bool = false,
    limits: Limits = .{},
    /// Optional XML character and comment coercion. Does not validate XML.
    xml_characters: bool = false,
};

/// Value holds the tag name, character or comment data, or optional doctype
/// name. Copying a token leaves its strings and attributes borrowed.
pub const Token = struct {
    kind: enum { text, start, end, comment, doctype },
    value: ?Slice = null,
    attrs: []const html.Attribute = &.{},
    self_closing: bool = false,
    public_id: ?Slice = null,
    system_id: ?Slice = null,
    force_quirks: bool = false,
};

pub const Result = struct {
    pool: std.heap.ArenaAllocator,
    tokens: []const Token,
    errors: []const lex.Issue,
    // Keep the full allocation for deinit because the tokens slice omits spare capacity.
    storage: []const Token = &.{},

    pub fn deinit(self: *Result) void {
        self.pool.child_allocator.free(self.storage);
        self.pool.deinit();
        self.* = undefined;
    }
};

/// Tokenize a copy of input. Token values, attributes and diagnostics remain
/// valid until Result.deinit, which releases both the vector and its arena.
pub fn tokenize(allocator: Allocator, input: Slice, options: Options) !Result {
    if (input.len > options.limits.max_input_bytes or
        options.last_start_tag.len > options.limits.max_input_bytes) return error.InputLimit;
    try options.limits.check();
    for (options.last_start_tag) |c| {
        if (html.isSpace(c) or c == '/' or c == '>') return error.InvalidContext;
    }
    if (options.strict_utf8 and !std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    var budget: Budget = .{ .backing = allocator, .remaining = options.limits.max_parse_bytes };
    var result = run(budget.allocator(), input, options) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryLimit;
        return err;
    };
    result.pool.child_allocator = allocator;
    return result;
}

const Emitter = struct {
    arena: Allocator,
    scratch: Allocator,
    options: Options,
    tokens: std.ArrayList(Token) = .empty,
    pending: std.ArrayList(u8) = .empty,
    borrowed: Slice = "",

    fn emit(self: *Emitter, token: Token) !void {
        if (self.tokens.items.len >= self.options.limits.max_nodes) return error.NodeLimit;
        if (self.tokens.items.len == self.tokens.capacity) {
            const next = std.ArrayList(Token).growCapacity(self.tokens.items.len + 1);
            const limit = self.options.limits.max_nodes;
            try self.tokens.ensureTotalCapacityPrecise(self.scratch, @min(next, limit));
        }
        self.tokens.appendAssumeCapacity(token);
    }

    fn flush(self: *Emitter) !void {
        if (self.borrowed.len != 0) {
            try self.emit(.{ .kind = .text, .value = self.borrowed });
            self.borrowed = "";
            return;
        }
        if (self.pending.items.len == 0) return;
        try self.emit(.{ .kind = .text, .value = try self.arena.dupe(u8, self.pending.items) });
        self.pending.clearRetainingCapacity();
    }

    fn text(self: *Emitter, bytes: Slice, state: State) !void {
        if (bytes.len == 0) return;
        // Plain data borrows the owned source. Only materialize it when
        // ignored markup joins disjoint runs into a single character token.
        if (self.borrowed.len != 0) {
            try self.pending.appendSlice(self.scratch, self.borrowed);
            self.borrowed = "";
        } else if (self.pending.items.len == 0 and state == .data and
            !self.options.xml_characters and std.mem.findAny(u8, bytes, "&\r") == null)
        {
            self.borrowed = bytes;
            return;
        }
        var p: usize = 0;
        while (p < bytes.len) : (p += 1) {
            const c = bytes[p];
            if (c == '&' and (state == .data or state == .rcdata)) {
                var buf: [4]u8 = undefined;
                if (decode.decodeReference(bytes[p..], &buf, false)) |match| {
                    try self.pending.appendSlice(self.scratch, match.bytes);
                    p += match.len - 1;
                    continue;
                }
            }
            if (self.options.xml_characters) {
                if (c == 12) {
                    try self.pending.append(self.scratch, ' ');
                    continue;
                }
                if (std.mem.startsWith(u8, bytes[p..], "\xef\xbf\xbf") or
                    std.mem.startsWith(u8, bytes[p..], "\xef\xbf\xbe"))
                {
                    try self.pending.appendSlice(self.scratch, "�");
                    p += 2;
                    continue;
                }
            }
            if (c == '\r') {
                try self.pending.append(self.scratch, '\n');
                if (p + 1 < bytes.len and bytes[p + 1] == '\n') p += 1;
            } else if (c == 0 and state != .data and state != .cdata_section) {
                try self.pending.appendSlice(self.scratch, "�");
            } else try self.pending.append(self.scratch, c);
        }
    }

    fn value(self: *Emitter, bytes: Slice, attribute: bool) !Slice {
        var output: std.ArrayList(u8) = .empty;
        return decode.decode(
            self.arena,
            &output,
            bytes,
            if (attribute) .normal else .literal,
            attribute,
        );
    }

    fn name(self: *Emitter, bytes: Slice) !Slice {
        return html.lowerName(self.arena, try self.value(bytes, false));
    }

    fn attributes(self: *Emitter, raw: []const html.Attribute) ![]const html.Attribute {
        if (raw.len == 0) return &.{};
        var names: html.AttributeNames = .{};
        defer names.deinit(self.scratch);
        const attrs = try self.arena.alloc(html.Attribute, raw.len);
        var n: usize = 0;
        for (raw) |a| {
            const key = try self.name(a.name);
            if (try names.duplicate(self.scratch, key)) continue;
            attrs[n] = .{ .name = key, .value = try self.value(a.value, true) };
            n += 1;
        }
        return attrs[0..n];
    }

    fn comment(self: *Emitter, bytes: Slice) !Slice {
        const data = try self.value(lex.commentData(bytes), false);
        if (!self.options.xml_characters) return data;
        var out: std.ArrayList(u8) = .empty;
        for (data, 0..) |c, i| {
            if (c == '-' and i > 0 and data[i - 1] == '-') try out.append(self.arena, ' ');
            try out.append(self.arena, c);
        }
        if (std.mem.endsWith(u8, data, "-")) try out.append(self.arena, ' ');
        return out.items;
    }
};

fn run(allocator: Allocator, input: Slice, options: Options) !Result {
    var spent: usize = 0;
    try options.limits.charge(&spent, input.len);
    var pool = std.heap.ArenaAllocator.init(allocator);
    errdefer pool.deinit();
    const arena = pool.allocator();
    const source = try arena.dupe(u8, input);
    var out: Emitter = .{ .arena = arena, .scratch = allocator, .options = options };
    defer out.pending.deinit(allocator);
    errdefer out.tokens.deinit(allocator);
    var report: lex.Report = .{
        .source = source,
        .allocator = arena,
        .limit = options.limits.max_nodes,
        .limits = options.limits,
    };
    try report.input();
    var reader: @import("scanner.zig").Tokenizer = .{ .source = source, .report = &report };
    var tree: html.Tree = .{};
    defer tree.deinit(allocator);
    if (options.state != .data) {
        const last = options.last_start_tag;
        const end = switch (options.state) {
            .plaintext => source.len,
            .script_data => try reader.scriptEnd(last),
            .cdata_section => std.mem.indexOf(u8, source, "]]>") orelse source.len,
            .rcdata, .rawtext => if (last.len == 0) source.len else reader.rawEnd(last),
            .data => unreachable,
        };
        try out.text(source[0..end], options.state);
        reader.index = end;
        if (options.state == .cdata_section) {
            if (end == source.len) try report.add(end, "eof-in-cdata") else reader.index += 3;
        } else try report.characters(0, end, if (options.state == .rcdata) .rcdata else .literal);
    }
    while (try reader.next(&tree, allocator)) |token| {
        try options.limits.charge(&spent, 1);
        switch (token) {
            .text => |span| {
                try report.characters(span.start, span.end, .data);
                try out.text(source[span.start..span.end], .data);
            },
            .tag => |tag| {
                try out.flush();
                const el = tag.element;
                try out.emit(.{
                    .kind = if (tag.closing) .end else .start,
                    .value = if (el.tag == .unknown) try out.name(tag.name) else @tagName(el.tag),
                    .attrs = try out.attributes(tree.attrs.items[el.attrs_start..el.attrs_end]),
                    .self_closing = !tag.closing and tag.self_closing,
                });
                tree.attrs.clearRetainingCapacity();
            },
            .ignored => |part| {
                const s = source[part.span.start..part.span.end];
                if (std.ascii.startsWithIgnoreCase(s, "<!doctype")) {
                    const dt = try lex.doctype(s, part.span.start, &report);
                    try out.flush();
                    try out.emit(.{
                        .kind = .doctype,
                        .value = if (dt.name) |n| try out.name(n) else null,
                        .public_id = if (dt.public_id) |v| try out.value(v, false) else null,
                        .system_id = if (dt.system_id) |v| try out.value(v, false) else null,
                        .force_quirks = dt.force_quirks,
                    });
                } else if (s[1] == '!' or s[1] == '?' or
                    (s[1] == '/' and s.len > 2 and !std.ascii.isAlphabetic(s[2])))
                {
                    try report.comment(part.span.start, part.span.end);
                    if (std.mem.eql(u8, s, "</>")) continue;
                    try out.flush();
                    try out.emit(.{ .kind = .comment, .value = try out.comment(s) });
                }
            },
        }
    }
    try out.flush();
    const errors = report.finish();
    return .{
        .pool = pool,
        .tokens = out.tokens.items,
        .errors = errors,
        .storage = out.tokens.allocatedSlice(),
    };
}

fn checkStorage(a: Allocator) !void {
    const tag = "<b A=1 b=2 c=3 d=4 e=5 F=6 E=7 A=8>test</b>";
    var input: [tag.len * 24]u8 = undefined;
    for (0..24) |i| @memcpy(input[i * tag.len ..][0..tag.len], tag);
    var result = try tokenize(a, &input, .{});
    defer result.deinit();
    @memset(&input, 0);

    try std.testing.expectEqual(72, result.tokens.len);
    for (0..24) |i| {
        const token = result.tokens[3 * i];
        try std.testing.expectEqualStrings("b", token.value.?);
        try std.testing.expectEqual(6, token.attrs.len);
        try std.testing.expectEqualStrings("1", token.attrs[0].value);
        try std.testing.expectEqualStrings("5", token.attrs[4].value);
        try std.testing.expectEqualStrings("f", token.attrs[5].name);
    }
    try std.testing.expectEqual(48, result.errors.len);
}

test "token storage owns names and releases growth and duplicate tracking on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkStorage, .{});
}

test "plain text borrows owned input and joins text across ignored tags" {
    const t = std.testing;
    var input = "a</>b&amp;c\r\n<DIV>plain</DIV>".*;
    var result = try tokenize(t.allocator, &input, .{});
    defer result.deinit();
    @memset(&input, 0);

    try t.expectEqual(4, result.tokens.len);
    try t.expectEqualStrings("ab&c\n", result.tokens[0].value.?);
    try t.expectEqualStrings("div", result.tokens[1].value.?);
    try t.expectEqualStrings("plain", result.tokens[2].value.?);
    try t.expectEqualStrings("div", result.tokens[3].value.?);
}

fn tokenizeOwned(allocator: std.mem.Allocator) !void {
    const testing = std.testing;
    var input = "🙂\r\n<tag X='&amp;' x=1><!--a--></tag>".*;
    var stream = try tokenize(allocator, &input, .{});
    defer stream.deinit();
    @memset(&input, 0);

    try testing.expectEqualStrings("🙂\n", stream.tokens[0].value.?);
    try testing.expectEqualStrings("&", stream.tokens[1].attrs[0].value);
    try testing.expectEqualStrings("a", stream.tokens[2].value.?);
    try testing.expectEqualStrings("duplicate-attribute", stream.errors[0].code);
    try testing.expectEqual(2, stream.errors[0].line);
    try testing.expectEqual(17, stream.errors[0].col);
}

test "HTML token ownership and parser budgets" {
    const testing = std.testing;
    const alloc = std.testing.allocator;
    try testing.checkAllAllocationFailures(alloc, tokenizeOwned, .{});
    try testing.expectError(
        error.InvalidUtf8,
        tokenize(alloc, "\xff", .{ .strict_utf8 = true }),
    );
    try testing.expectError(
        error.MemoryLimit,
        tokenize(alloc, "x", .{ .limits = .{ .max_parse_bytes = 1 } }),
    );
    try testing.expectError(
        error.InputLimit,
        tokenize(alloc, "xx", .{ .limits = .{ .max_input_bytes = 1 } }),
    );
    try testing.expectError(
        error.NodeLimit,
        tokenize(alloc, "<i>t", .{ .limits = .{ .max_nodes = 1 } }),
    );
}
