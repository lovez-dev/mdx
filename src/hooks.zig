//! Hooks run synchronously on the caller's thread in registration order.
//! Optional results delegate on null. An error stops dispatch, without undoing
//! prior writes or callback side effects. Conversion audits may replay hooks.

const std = @import("std");
const ast = @import("ast/document.zig");
const plugin_types = @import("plugin.zig");
const Options = ast.Options;
const safeUrl = @import("options.zig").safeUrl;
const Slice = []const u8;
const Id = ast.NodeId;
const Doc = ast.Document;
const Writer = std.Io.Writer;

pub const Format = plugin_types.Format;
pub const Line = plugin_types.Line;
pub const Element = plugin_types.Element;
pub const Match = ast.Callbacks.Match;
pub const Mapping = ast.Callbacks.Mapping;
pub const Plugin = ast.Callbacks.Plugin;

/// Build an immutable callback table from a tuple of plugin types.
pub fn compose(comptime types: anytype) []const Plugin {
    const table = comptime blk: {
        var entries: [types.len]Plugin = @splat(.{});
        for (types, 0..) |T, i| {
            for (@typeInfo(Plugin).@"struct".field_names) |name| {
                if (@hasDecl(T, name)) @field(entries[i], name) = @field(T, name);
            }
        }
        break :blk entries;
    };
    return &table;
}

/// Stabilize slice fields for doc. Source slices stay borrowed and other
/// bytes are copied into the arena, including nested link and code payloads.
pub fn stable(doc: *Doc, data: ast.Data) !ast.Data {
    var result = data;
    switch (result) {
        .link, .image => |*link| {
            link.destination = try doc.text(link.destination);
            if (link.title) |title| link.title = try doc.text(title);
        },
        .code_block => |*code| {
            code.info = try doc.text(code.info);
            code.literal = try doc.text(code.literal);
        },
        .emoji => |*e| {
            e.name = try doc.text(e.name);
            e.value = try doc.text(e.value);
        },
        inline .alert, .abbreviation_definition => |*value| {
            value.name = try doc.text(value.name);
            value.title = try doc.text(value.title);
        },
        .custom => |*value| {
            value.name = try doc.text(value.name);
            value.literal = try doc.text(value.literal);
        },
        inline else => |*payload| {
            if (@TypeOf(payload.*) == Slice) payload.* = try doc.text(payload.*);
        },
    }
    return result;
}

pub fn hasInline(opts: Options) bool {
    for (opts.plugins) |plugin| if (plugin.inline_match != null) return true;
    return false;
}

/// Charge each attempted block hook and validate the winning line count.
/// The returned payload still borrows its strings until passed to stable.
pub fn blockMatch(doc: *Doc, lines: []const Line) !?Match {
    for (doc.options.plugins) |p| {
        const parse = p.block orelse continue;
        try doc.charge(1);
        if (try parse(p.context, lines)) |m| {
            if (m.consumed == 0 or m.consumed > lines.len) return error.InvalidMatch;
            return m;
        }
    }
    return null;
}

/// Dispatch only the hooks. The caller supplies the bounded writer and
/// renders the default representation when no hook claims the node.
pub fn render(opts: Options, format: Format, doc: *const Doc, id: Id, w: *Writer) !bool {
    for (opts.plugins) |p| {
        const emit = p.render orelse continue;
        if (try emit(p.context, format, doc, id, w)) return true;
    }
    return false;
}

/// Check the first rewrite or the original URL against policy. Null means
/// rejected. The result borrows the input or plugin storage.
pub fn resolve(opts: Options, doc: *const Doc, id: Id, url: Slice) !?Slice {
    const dest = for (opts.plugins) |p| {
        const rewrite = p.resolve_url orelse continue;
        if (try rewrite(p.context, doc, id, url)) |result| break result;
    } else url;
    return if (safeUrl(opts.url_policy, opts.html.unsafe_urls, dest)) dest else null;
}

/// Borrow an explicit ID or a validated hook result. Null requests the
/// renderer's fallback. The heading number starts at one.
pub fn heading(opts: Options, doc: *const Doc, id: Id, number: usize) !?Slice {
    if (doc.attributes(id).id) |name| return name;
    for (opts.plugins) |p| {
        const make = p.heading_id orelse continue;
        if (try make(p.context, doc, id, number)) |name| {
            if (!ast.Attributes.valid(name)) return error.InvalidHeadingId;
            return name;
        }
    }
    return null;
}
