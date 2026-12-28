//! HTML tag rules and the temporary tree shared by the builder and semantic mapper.

const std = @import("std");
const naming = @import("names.zig");
const ast = @import("../ast/document.zig");

pub const none = std.math.maxInt(usize);

/// Avoid a hash table for ordinary tags. Keep the inline keys separate so
/// larger attribute sets never have to migrate them or scan an unbounded list.
pub const AttributeNames = struct {
    keys: [4][]const u8 = undefined,
    len: usize = 0,
    extra: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *AttributeNames, allocator: std.mem.Allocator) void {
        self.extra.deinit(allocator);
    }

    /// Pass a normalized name. Both storage paths borrow the key bytes until deinit.
    pub fn duplicate(self: *AttributeNames, allocator: std.mem.Allocator, key: []const u8) !bool {
        for (self.keys[0..self.len]) |old| if (std.mem.eql(u8, old, key)) return true;
        if (self.len == self.keys.len)
            return (try self.extra.getOrPut(allocator, key)).found_existing;
        self.keys[self.len] = key;
        self.len += 1;
        return false;
    }
};

pub const lowerName = naming.lowerName;

pub const Tag = enum {
    unknown,
    center,
    dir,
    listing,
    u,
    big,
    small,
    font,
    nobr,
    tt,
    frameset,
    frame,
    basefont,
    bgsound,
    keygen,
    applet,
    marquee,
    image,
    ruby,
    rb,
    rp,
    rt,
    rtc,
    mark,
    sub,
    sup,
    html,
    head,
    body,
    title,
    script,
    style,
    template,
    noscript,
    iframe,
    object,
    noembed,
    noframes,
    plaintext,
    xmp,
    textarea,
    area,
    base,
    br,
    col,
    embed,
    hr,
    img,
    input,
    link,
    meta,
    param,
    source,
    track,
    wbr,
    address,
    article,
    aside,
    blockquote,
    dd,
    details,
    dialog,
    div,
    dl,
    dt,
    fieldset,
    figcaption,
    figure,
    footer,
    form,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    header,
    hgroup,
    li,
    main,
    menu,
    nav,
    ol,
    p,
    pre,
    search,
    section,
    summary,
    ul,
    table,
    caption,
    colgroup,
    tbody,
    td,
    tfoot,
    th,
    thead,
    tr,
    a,
    b,
    button,
    code,
    del,
    em,
    i,
    optgroup,
    option,
    s,
    select,
    selectedcontent,
    span,
    strong,
    strike,
    svg,
    math,

    pub fn fromName(name: []const u8) Tag {
        const names = comptime std.StaticStringMapWithEql(Tag, std.ascii.eqlIgnoreCase).initEnum();
        return names.get(name) orelse .unknown;
    }

    pub fn headingLevel(self: Tag) ?u8 {
        return switch (self) {
            .h1, .h2, .h3, .h4, .h5, .h6 => @backingInt(self) - @backingInt(Tag.h1) + 1,
            else => null,
        };
    }

    pub fn isBlock(self: Tag) bool {
        return switch (self) {
            .html,
            .body,
            .center,
            .dir,
            .listing,
            .address,
            .article,
            .aside,
            .blockquote,
            .dd,
            .details,
            .dialog,
            .div,
            .dl,
            .dt,
            .fieldset,
            .figcaption,
            .figure,
            .footer,
            .form,
            .h1,
            .h2,
            .h3,
            .h4,
            .h5,
            .h6,
            .header,
            .hgroup,
            .hr,
            .li,
            .main,
            .menu,
            .nav,
            .ol,
            .p,
            .pre,
            .plaintext,
            .search,
            .section,
            .summary,
            .ul,
            .table,
            .caption,
            .colgroup,
            .tbody,
            .td,
            .tfoot,
            .th,
            .thead,
            .tr,
            .xmp,
            => true,
            else => false,
        };
    }

    pub fn discarded(self: Tag) bool {
        return switch (self) {
            .basefont, .bgsound, .frame, .frameset => true,
            .head,
            .title,
            .script,
            .style,
            .template,
            .noscript,
            .iframe,
            .object,
            .noembed,
            .noframes,
            .embed,
            .param,
            .base,
            .link,
            .meta,
            => true,
            else => false,
        };
    }

    pub fn textMode(self: Tag) ?TextMode {
        return switch (self) {
            .title, .textarea => .normal,
            .script, .style, .iframe, .noembed, .noframes, .xmp, .plaintext => .literal,
            else => null,
        };
    }

    pub fn isVoid(self: Tag) bool {
        return switch (self) {
            .basefont, .bgsound, .frame, .keygen => true,
            .area,
            .base,
            .br,
            .col,
            .embed,
            .hr,
            .img,
            .input,
            .link,
            .meta,
            .param,
            .source,
            .track,
            .wbr,
            => true,
            else => false,
        };
    }

    pub fn optionalEnd(self: Tag) bool {
        return switch (self) {
            .html,
            .head,
            .body,
            .rb,
            .rp,
            .rt,
            .rtc,
            .p,
            .li,
            .dt,
            .dd,
            .option,
            .optgroup,
            .thead,
            .tbody,
            .tfoot,
            .tr,
            .td,
            .th,
            .colgroup,
            .plaintext,
            => true,
            else => false,
        };
    }
};

pub const Namespace = naming.Namespace;

pub const Context = struct {
    name: []const u8,
    namespace: Namespace = .html,
};

pub const TextMode = enum { normal, literal };

pub const Attribute = naming.Attribute;

pub const Node = struct {
    kind: Kind,
    span: ast.Span,
    first: usize = none,
    next: usize = none,
    unsafe_slice: bool = false,
    namespace: Namespace = .html,
    implied: bool = false,
    retain: bool = false,
    cloned: bool = false,
    ignore_nulls: bool = false,
    spaces_only: bool = false,
    merged_attributes: bool = false,

    pub fn name(self: Node, source: []const u8) []const u8 {
        if (self.kind != .element) return "";
        if (self.implied) return @tagName(self.kind.element.tag);
        const bytes = source[self.span.start + 1 .. self.span.end];
        const offset: usize = @intFromBool(bytes.len > 0 and bytes[0] == '/');
        var end = offset;
        while (end < bytes.len and !nameEnd(bytes[end])) end += 1;
        return bytes[offset..end];
    }

    pub fn kindTag(self: Node) Tag {
        return switch (self.kind) {
            .element => |element| element.tag,
            else => .unknown,
        };
    }
    pub const Kind = union(enum) {
        root,
        comment,
        doctype,
        text: TextMode,
        element: Element,
    };
};

pub const Element = struct {
    tag: Tag,
    leading_newline: bool,
    attrs_start: usize,
    attrs_end: usize,
};

pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,
    attrs: std.ArrayList(Attribute) = .empty,

    pub fn deinit(self: *Tree, allocator: std.mem.Allocator) void {
        self.attrs.deinit(allocator);
        self.nodes.deinit(allocator);
        self.* = undefined;
    }

    pub fn attr(self: Tree, element: Element, name: []const u8) ?[]const u8 {
        for (self.attrs.items[element.attrs_start..element.attrs_end]) |attribute| {
            if (std.ascii.eqlIgnoreCase(attribute.name, name)) return attribute.value;
        }
        return null;
    }
};

pub fn isSpace(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', 0x0c => true,
        else => false,
    };
}

pub fn nameEnd(byte: u8) bool {
    return isSpace(byte) or byte == '/' or byte == '>';
}
