//! Restricted rich-text HTML fragments. Rebuild from decoded nodes and
//! apply the same URL policy to every permitted URL-bearing attribute.

const std = @import("std");
const options = @import("../options.zig");
const dom = @import("document.zig");
const Output = @import("../render/output.zig").Output;
const Slice = []const u8;
const Node = dom.HtmlDocument.Node;

pub const Policy = struct {
    /// Both lists narrow the built-in vocabulary. Null keeps the full set.
    /// Keep the lists and URL policy strings valid until sanitize returns.
    tags: ?[]const Slice = null,
    attributes: ?[]const Slice = null,
    urls: options.UrlPolicy = .{},
    limits: options.Limits = .{},
};

fn listed(list: ?[]const Slice, name: Slice) bool {
    const names = list orelse return true;
    for (names) |item| if (std.ascii.eqlIgnoreCase(name, item)) return true;
    return false;
}

fn discard(name: Slice) bool {
    const names = comptime std.StaticStringMap(void).initComptime(.{
        .{"script"},    .{"style"},    .{"template"}, .{"object"},   .{"embed"},    .{"applet"},
        .{"iframe"},    .{"noscript"}, .{"noembed"},  .{"noframes"}, .{"textarea"}, .{"title"},
        .{"plaintext"}, .{"xmp"},      .{"select"},   .{"button"},   .{"audio"},    .{"video"},
    });
    return names.has(name);
}

fn supported(name: Slice) bool {
    const names = comptime std.StaticStringMap(void).initComptime(.{
        .{"p"},
        .{"h1"},
        .{"h2"},
        .{"h3"},
        .{"h4"},
        .{"h5"},
        .{"h6"},
        .{"a"},
        .{"img"},
        .{"em"},
        .{"i"},
        .{"strong"},
        .{"b"},
        .{"del"},
        .{"s"},
        .{"u"},
        .{"mark"},
        .{"sub"},
        .{"sup"},
        .{"span"},
        .{"div"},
        .{"blockquote"},
        .{"code"},
        .{"kbd"},
        .{"pre"},
        .{"samp"},
        .{"br"},
        .{"hr"},
        .{"ul"},
        .{"ol"},
        .{"li"},
        .{"dl"},
        .{"dt"},
        .{"dd"},
        .{"figure"},
        .{"figcaption"},
        .{"table"},
        .{"thead"},
        .{"tbody"},
        .{"tfoot"},
        .{"tr"},
        .{"th"},
        .{"td"},
        .{"caption"},
    });
    return names.has(name);
}

fn eq(a: Slice, b: Slice) bool {
    return std.mem.eql(u8, a, b);
}

fn permitted(policy: Policy, tag: Slice, name: Slice, value: Slice) bool {
    if (!listed(policy.attributes, name)) return false;
    if (eq(name, "title")) return true;
    if ((eq(tag, "a") and eq(name, "href")) or (eq(tag, "img") and eq(name, "src")))
        return policy.urls.allows(value);
    if (eq(tag, "img") and eq(name, "alt")) return true;
    if ((eq(tag, "ol") and eq(name, "start")) or (eq(tag, "li") and eq(name, "value"))) {
        _ = std.fmt.parseInt(i32, value, 10) catch return false;
        return true;
    }
    if (eq(tag, "td") or eq(tag, "th")) {
        if (eq(name, "align"))
            return eq(value, "center") or eq(value, "left") or eq(value, "right");
        if (eq(name, "rowspan") or eq(name, "colspan")) {
            const count = std.fmt.parseInt(u16, value, 10) catch return false;
            return count > 0 and count <= 1000;
        }
    }
    return false;
}

fn escape(w: *std.Io.Writer, bytes: Slice) !void {
    var start: usize = 0;
    for (bytes, 0..) |c, i| {
        const entity: Slice = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\r' => "&#13;",
            else => continue,
        };
        try w.writeAll(bytes[start..i]);
        try w.writeAll(entity);
        start = i + 1;
    }
    try w.writeAll(bytes[start..]);
}

fn children(nodes: []const Node, id: usize, w: *std.Io.Writer, policy: *const Policy) !void {
    const none = dom.HtmlDocument.none;
    var child = nodes[id].first_child;
    while (child != none) : (child = nodes[child].next_sibling) {
        try policy.limits.check();
        const n = nodes[child];
        if (n.kind == .text) {
            try escape(w, n.value);
            continue;
        }
        if (n.kind != .element or n.namespace != .html or discard(n.name)) continue;
        if (!supported(n.name) or !listed(policy.tags, n.name)) {
            try children(nodes, child, w, policy);
            continue;
        }
        try w.print("<{s}", .{n.name});
        for (n.attributes) |attr| {
            if (!permitted(policy.*, n.name, attr.name, attr.value)) continue;
            try w.print(" {s}=\"", .{attr.name});
            try escape(w, attr.value);
            try w.writeByte('"');
        }
        try w.writeByte('>');
        if (eq(n.name, "img") or eq(n.name, "hr") or eq(n.name, "br")) continue;
        if (eq(n.name, "pre") and n.first_child != none and
            std.mem.startsWith(u8, nodes[n.first_child].value, "\n")) try w.writeByte('\n');
        try children(nodes, child, w, policy);
        try w.print("</{s}>", .{n.name});
    }
}

/// Return UTF-8 for an ordinary HTML body context. Free the result with
/// alloc.free. Never interpolate it into script, style, attributes or foreign content.
pub fn sanitize(alloc: std.mem.Allocator, source: Slice, policy: Policy) ![]u8 {
    var fragment = try dom.parseFragment(alloc, source, .{ .name = "div" }, .{
        .strict_utf8 = true,
        .limits = policy.limits,
    });
    defer fragment.deinit();
    var output = std.Io.Writer.Allocating.init(alloc);
    defer output.deinit();
    var buffer: [1024]u8 = undefined;
    var bounded = Output.init(&output.writer, &buffer, policy.limits.max_output_bytes);
    children(fragment.nodes, 0, &bounded.writer, &policy) catch |err| {
        if (bounded.exceeded) return error.OutputLimit;
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
    bounded.writer.flush() catch {
        return if (bounded.exceeded) error.OutputLimit else error.OutOfMemory;
    };
    return output.toOwnedSlice();
}

test "sanitizer rebuilds body fragments with restricted tags, attributes and URLs" {
    const allocator = std.testing.allocator;
    const input = "<p class='lead' title='&quot;&amp;'><b>x</b><script>omit</script>" ++
        "<svg><title>foreign</title></svg><a href='https://EXAMPLE.org/path'>read</a>" ++
        "<img src='/local' alt='&lt;'></p>";
    const policy = Policy{
        .tags = &.{ "p", "a", "img", "script" },
        .attributes = &.{ "title", "href", "src", "style" },
        .urls = .{
            .hosts = &.{"example.org"},
            .relative = false,
        },
    };

    const out = try sanitize(allocator, input, policy);
    defer allocator.free(out);
    const expected = "<p title=\"&quot;&amp;\">x" ++
        "<a href=\"https://EXAMPLE.org/path\">read</a><img></p>";
    try std.testing.expectEqualStrings(expected, out);

    const replay = try sanitize(allocator, out, policy);
    defer allocator.free(replay);
    try std.testing.expectEqualStrings(out, replay);

    try std.testing.expectError(error.InvalidUtf8, sanitize(allocator, "\xff", .{}));
    try std.testing.expectError(error.OutputLimit, sanitize(allocator, input, .{
        .limits = .{ .max_output_bytes = 3 },
    }));
}

fn checkSanitizerAllocation(alloc: std.mem.Allocator) !void {
    const out = try sanitize(alloc, "<a href='data:x'>text</a><em>x</em>", .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("<a>text</a><em>x</em>", out);
}

test "sanitizer allocation errors leave no live allocations" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkSanitizerAllocation,
        .{},
    );
}
