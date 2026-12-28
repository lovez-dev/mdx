//! Public API for parsing, rendering, and converting Markdown and HTML.
//! Deinitialize each owned document once, before releasing its allocator.
//! Copying the input does not copy option data. Keep plugin tables, contexts,
//! mappings, URL lists and cancellation flags alive while in use.
//! Serialize edits with all readers. Even read-only rendering can allocate
//! through the document allocator and invoke callbacks on the calling thread.
//! Writer functions may leave a prefix on error. The caller flushes the writer.

const std = @import("std");
pub const SourceMap = @import("ast/source_map.zig");
pub const ParserWorkspace = @import("workspace.zig");
pub const MarkdownEditor = @import("markdown/editor.zig");
pub const HtmlStream = @import("html/stream.zig");
pub const HtmlTokens = @import("html/tokens.zig").Result;
pub const HtmlToken = @import("html/tokens.zig").Token;
pub const HtmlTokenOptions = @import("html/tokens.zig").Options;
pub const HtmlTokenError = @import("html/lex.zig").Issue;
pub const tokenizeHtml = @import("html/tokens.zig").tokenize;
pub const HtmlDocument = @import("html/document.zig").HtmlDocument;
pub const parseHtmlDocument = @import("html/document.zig").parse;
pub const parseHtmlFragment = @import("html/document.zig").parseFragment;

pub const sanitizeHtml = @import("html/sanitize.zig").sanitize;
pub const SanitizePolicy = @import("html/sanitize.zig").Policy;
pub const UrlPolicy = @import("options.zig").UrlPolicy;
pub const Options = ast.Options;
const ast = @import("ast/document.zig");
const parser = @import("parser.zig");
const output = @import("render/output.zig");
const render_html = @import("render/html.zig");
const render_markdown = @import("render/markdown.zig");

// Load unit tests even when lazy analysis skips the public entry points.
comptime {
    if (@import("builtin").is_test) {
        _ = @import("markdown/block.zig");
        _ = ast;
        _ = @import("text/entity.zig");
        _ = @import("html/document.zig");
        _ = @import("html/scanner.zig");
        _ = HtmlStream;
        _ = @import("html/tokens.zig");
        _ = @import("markdown/inline.zig");
        _ = MarkdownEditor;
        _ = @import("options.zig");
        _ = @import("parse_budget.zig");
        _ = @import("html/sanitize.zig");
        _ = SourceMap;
        _ = ParserWorkspace;
    }
}

pub const Document = ast.Document;
pub const Node = ast.Node;
pub const NodeId = ast.NodeId;
pub const Span = ast.Span;
pub const Data = ast.Data;
pub const Diagnostic = ast.Diagnostic;
pub const Walker = ast.Walker;
pub const List = ast.List;
pub const Item = ast.Item;
pub const Attributes = ast.Attributes;
pub const Link = ast.Link;
pub const CodeBlock = ast.CodeBlock;
pub const Align = ast.Align;
pub const Event = ast.Event;
pub const HtmlOptions = @import("options.zig").HtmlOptions;
pub const MarkdownOptions = @import("options.zig").MarkdownOptions;
pub const Extensions = @import("options.zig").Extensions;
pub const Limits = @import("options.zig").Limits;

pub const hooks = @import("hooks.zig");
pub const Plugin = hooks.Plugin;
pub const compose = hooks.compose;

/// Reuse a shallow options snapshot. The engine owns no documents or buffers.
/// Both parse methods borrow immutable input until Document.deinit. Both
/// conversion methods return independent bytes to free with allocator.free.
pub const Engine = struct {
    options: Options = .{},

    pub fn init(options: Options) Engine {
        return .{ .options = options };
    }

    pub fn parseMarkdown(self: Engine, allocator: std.mem.Allocator, source: []const u8) !Document {
        return parser.parseMarkdown(allocator, source, self.options);
    }

    pub fn parseHtml(self: Engine, allocator: std.mem.Allocator, source: []const u8) !Document {
        return parser.parseHtml(allocator, source, self.options);
    }

    pub fn toHtml(self: Engine, allocator: std.mem.Allocator, source: []const u8) ![]u8 {
        return parser.toHtml(allocator, source, self.options);
    }

    pub fn toMarkdown(self: Engine, allocator: std.mem.Allocator, source: []const u8) ![]u8 {
        return htmlToMarkdown(allocator, source, self.options);
    }
};

/// Return an independent semantic document. Release it with Document.deinit.
pub const htmlDocumentToAst = parser.htmlDocumentToAst;
/// Validate the tree, run transforms in order and deliver diagnostics.
/// Each call repeats the hooks. On error, earlier mutations are not rolled back.
pub const finishMarkdown = parser.finishMarkdown;
/// Copy source into document storage so the input can be reused immediately.
pub const parseMarkdownCopy = parser.parseMarkdownCopy;
/// Copy the fragment into document storage. Free it with Document.deinit.
pub const parseHtmlCopy = parser.parseHtmlCopy;
/// Borrow immutable source until Document.deinit. Use parseMarkdownCopy to own it.
pub const parseMarkdown = parser.parseMarkdown;
/// Map an HTML fragment to Markdown semantics. Keep source alive and unchanged
/// until Document.deinit. Use parseHtmlCopy to release the input earlier.
pub const parseHtml = parser.parseHtml;

/// Emit visible text without tags or link destinations.
pub fn writeText(doc: *const Document, writer: *std.Io.Writer, options: Options) !void {
    try writeBounded(doc, writer, options, @import("render/text.zig").render);
}

/// Emit a Markdown outline. Use the same ID options and hooks for HTML and
/// enable heading_ids for headings that fall back to numbered anchors.
pub fn writeToc(doc: *const Document, writer: *std.Io.Writer, options: Options) !void {
    try writeBounded(doc, writer, options, @import("render/text.zig").toc);
}

/// Validate before writing. Allow raw HTML only for trusted document content.
pub fn writeHtml(doc: *const Document, writer: *std.Io.Writer, options: Options) !void {
    try writeBounded(doc, writer, options, render_html.render);
}

/// Write canonical Markdown using the selected extensions and output byte limit.
pub fn writeMarkdown(doc: *const Document, writer: *std.Io.Writer, options: Options) !void {
    try writeBounded(doc, writer, options, render_markdown.render);
}

fn writeBounded(
    doc: *const Document,
    writer: *std.Io.Writer,
    options: Options,
    comptime render: anytype,
) !void {
    // Clients may have moved nodes or lowered limits since parsing. Reject
    // structural errors before sending any bytes to an external destination.
    try doc.validate(options.limits);
    return output.writeValidated(doc, writer, options, render);
}

/// Convert a fragment with the configured loss policy. Free the result with allocator.
pub fn htmlToMarkdown(allocator: std.mem.Allocator, source: []const u8, options: Options) ![]u8 {
    var doc = try parser.parseHtml(allocator, source, options);
    defer doc.deinit();
    return output.renderValidated(allocator, &doc, options, render_markdown.render);
}

/// Normalize Markdown syntax while preserving raw HTML. This does not sanitize it.
/// The caller owns the returned bytes and frees them with allocator.
pub fn format(allocator: std.mem.Allocator, source: []const u8, options: Options) ![]u8 {
    var doc = try parseMarkdown(allocator, source, options);
    defer doc.deinit();
    var output_options = options;
    output_options.unsupported_html = .preserve;
    return output.renderValidated(allocator, &doc, output_options, render_markdown.render);
}

/// Render Markdown as independent HTML bytes. Free the result with allocator.
pub const toHtml = parser.toHtml;

/// Convert an HTML fragment to Markdown. Free the result with allocator.free().
pub fn toMarkdown(allocator: std.mem.Allocator, source: []const u8, options: Options) ![]u8 {
    return htmlToMarkdown(allocator, source, options);
}

/// Render a validated tree to an owned slice. Free it with allocator.
pub fn documentToHtml(allocator: std.mem.Allocator, doc: *const Document, options: Options) ![]u8 {
    try doc.validate(options.limits);
    return output.renderValidated(allocator, doc, options, render_html.render);
}

/// Return canonical Markdown independent of doc. Free the result with allocator.
pub fn documentToMarkdown(
    allocator: std.mem.Allocator,
    doc: *const Document,
    options: Options,
) ![]u8 {
    try doc.validate(options.limits);
    return output.renderValidated(allocator, doc, options, render_markdown.render);
}

test "composed hooks map HTML attributes before transforming the document" {
    const Example = struct {
        pub fn map_html(_: ?*anyopaque, element: hooks.Element) !?hooks.Mapping {
            if (!std.mem.eql(u8, element.name, "badge")) return null;
            for (element.attributes) |attr| {
                if (!std.mem.eql(u8, attr.name, "label")) continue;
                return .{
                    .data = .{ .text = attr.value },
                    .children = false,
                };
            }
            return null;
        }

        pub fn transform(_: ?*anyopaque, doc: *Document) !void {
            const paragraph = doc.root.first_child;
            if (paragraph == .none or doc.node(paragraph).data != .paragraph)
                return error.ExpectedParagraph;
            try doc.addText(paragraph, "!");
        }
    };

    const allocator = std.testing.allocator;
    const result = try toMarkdown(
        allocator,
        "<p><badge label='Ready'>hidden</badge></p>",
        .{ .plugins = compose(.{Example}) },
    );
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Ready!", result);
}

test "explicit URL policy still applies after a plugin rewrites a link" {
    const Rewrite = struct {
        pub fn resolve_url(
            _: ?*anyopaque,
            _: *const Document,
            _: NodeId,
            _: []const u8,
        ) !?[]const u8 {
            return "https://other.example.org/";
        }
    };

    const allocator = std.testing.allocator;
    const result = try toHtml(allocator, "[Docs](/docs)", .{
        .plugins = compose(.{Rewrite}),
        .html = .{ .unsafe_urls = true },
        .url_policy = .{ .hosts = &.{"docs.example.org"} },
    });
    defer allocator.free(result);

    try std.testing.expectEqualStrings("<p>Docs</p>\n", result);
}
