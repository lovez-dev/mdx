//! Callback signatures shared by the parser configuration and hook dispatch.

const std = @import("std");
const html = @import("html/names.zig");
const Slice = []const u8;
const Writer = std.Io.Writer;

pub const Format = enum { html, markdown, text };
pub const Line = struct {
    text: Slice,
    orig_start: usize,
    orig_end: usize,
    lazy: bool = false,
};

/// Available only during map_html. Attributes are raw on the fragment parser
/// path and already decoded when mapping an HtmlDocument with htmlDocumentToAst.
pub const Element = struct {
    name: Slice,
    attributes: []const html.Attribute,
    source: Slice,
};

/// Bind payloads and document pointers without importing the document
/// implementation, which itself stores the configured callback table.
pub fn Callbacks(comptime ast: type) type {
    return struct {
        const Doc = ast.Document;
        const Id = ast.NodeId;

        pub const Match = struct {
            /// Consume at least one line for blocks or one byte for inlines, within
            /// the supplied input. End inline matches at character boundaries.
            consumed: usize,
            data: ast.Data,
        };

        /// A block mapping requires a block container. Set children to false to
        /// replace the entire element without mapping any of its descendants.
        pub const Mapping = struct {
            data: ast.Data,
            block: bool = false,
            children: bool = true,
        };

        /// Keep the table and context alive while any document uses them. Synchronize
        /// shared mutable context across concurrent calls. Avoid reentering the same
        /// operation from a hook, since dispatch has no recursion guard.
        /// Borrow inputs, document pointers and writers only during the call. During
        /// parsing, the document allocator may refer to a stack-local budget. Keep
        /// neither that allocator nor the document pointer in the plugin context.
        /// Match and mapping strings must survive return until the parser stores them
        /// via Document.text. Never return slices of callback-local stack storage.
        pub const Plugin = struct {
            context: ?*anyopaque = null,
            block: ?*const fn (?*anyopaque, []const Line) anyerror!?Match = null,
            inline_match: ?*const fn (?*anyopaque, Slice) anyerror!?Match = null,
            /// Use document-lifetime payloads. The tree is validated after each pass.
            transform: ?*const fn (?*anyopaque, *Doc) anyerror!void = null,
            /// Return false without writing to delegate. Returning true replaces
            /// default output for this dispatch. Escape untrusted content yourself.
            render: ?*const fn (?*anyopaque, Format, *const Doc, Id, *Writer) anyerror!bool = null,
            map_html: ?*const fn (?*anyopaque, Element) anyerror!?Mapping = null,
            /// Rewritten URLs still pass through policy checks. Keep them valid through rendering.
            resolve_url: ?*const fn (?*anyopaque, *const Doc, Id, Slice) anyerror!?Slice = null,
            /// Explicit IDs win. Keep returned names stable through rendering and
            /// produce the same names when the table of contents is rendered separately.
            heading_id: ?*const fn (?*anyopaque, *const Doc, Id, usize) anyerror!?Slice = null,
            /// Semantic diagnostics are delivered before strict conversion rejects loss.
            diagnostic: ?*const fn (?*anyopaque, ast.Diagnostic) anyerror!void = null,
        };
    };
}
