//! Parse borrowed or copied input under a shared budget. The workspace,
//! editor and public API use the same validation and plugin order.

const std = @import("std");
const ast = @import("ast/document.zig");
const Options = ast.Options;
const Document = ast.Document;
const HtmlDocument = @import("html/document.zig").HtmlDocument;
const renderValidated = @import("render/output.zig").renderValidated;
const markdown = @import("markdown/block.zig");
const html = @import("html/mapper.zig");
const render_html = @import("render/html.zig");
const render_markdown = @import("render/markdown.zig");

fn parseDocument(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: Options,
    copy: bool,
    comptime parser: anytype,
) !Document {
    try options.limits.check();
    if (source.len > options.limits.max_work) return error.WorkLimit;
    if (source.len > options.limits.max_input_bytes) return error.InputLimit;
    if (options.limits.max_nodes == 0) return error.NodeLimit;
    if (options.strict_utf8 and !std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;

    var budget = @import("parse_budget.zig"){
        .backing = allocator,
        .remaining = options.limits.max_parse_bytes,
    };
    var doc = parseMetered(budget.allocator(), source, options, copy, parser) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryLimit;
        return err;
    };
    // No pointer to the stack-local metering proxy may escape. The arena and
    // unmanaged lists now own allocations obtained directly from allocator.
    doc.pool.child_allocator = allocator;
    doc.allocator = allocator;
    return doc;
}

fn parseMetered(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: Options,
    copy: bool,
    comptime parser: anytype,
) !Document {
    var doc = Document.init(allocator, source, options);
    errdefer doc.deinit();
    if (copy) doc.source = try doc.pool.allocator().dupe(u8, source);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    try parser(&doc, scratch.allocator());
    try finishDocument(
        &doc,
        options,
        parser == html.parse,
        null,
    );
    return doc;
}

/// Convert a parsed document or contextual fragment to an independently owned AST.
pub fn htmlDocumentToAst(
    allocator: std.mem.Allocator,
    dom: *const HtmlDocument,
    options: Options,
) !Document {
    try options.limits.check();
    if (dom.source.len > options.limits.max_input_bytes) return error.InputLimit;
    if (options.strict_utf8 and !std.unicode.utf8ValidateSlice(dom.source))
        return error.InvalidUtf8;
    var budget = @import("parse_budget.zig"){
        .backing = allocator,
        .remaining = options.limits.max_parse_bytes,
    };
    var doc = mapMetered(budget.allocator(), dom, options) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryLimit;
        return err;
    };
    doc.pool.child_allocator = allocator;
    doc.allocator = allocator;
    return doc;
}

fn mapMetered(a: std.mem.Allocator, dom: *const HtmlDocument, options: Options) !Document {
    var doc = Document.init(a, dom.source, options);
    errdefer doc.deinit();
    try doc.charge(dom.source.len);
    doc.source = try doc.pool.allocator().dupe(u8, dom.source);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try html.mapDocument(&doc, scratch.allocator(), dom);
    try finishDocument(
        &doc,
        options,
        true,
        dom,
    );
    return doc;
}

/// Validate a caller-owned document and run hooks in place. Errors do not
/// undo changes made by a transform or notifications already delivered.
pub fn finishMarkdown(doc: *Document) !void {
    try finishDocument(
        doc,
        doc.options,
        false,
        null,
    );
}

fn finishDocument(
    doc: *Document,
    options: Options,
    comptime from_html: bool,
    origin: ?*const HtmlDocument,
) !void {
    try doc.validate(options.limits);
    for (options.plugins) |p| {
        const transform = p.transform orelse continue;
        try transform(p.context, doc);
        try doc.validate(options.limits);
    }
    // Audit the transformed tree. Notify listeners before strict rejection
    // because the failing parse cannot return the document to the caller.
    if (from_html) {
        if (options.conversion != .semantic) try auditConversion(doc, origin);
    }
    for (options.plugins) |p| {
        const notify = p.diagnostic orelse continue;
        for (doc.diagnostics.items) |issue| try notify(p.context, issue);
    }
    if (from_html) {
        if (options.conversion == .strict) {
            for (doc.diagnostics.items) |issue| {
                if (issue.kind == .lossy_conversion) return error.LossyConversion;
            }
        }
    }
}

// Reuse the active metered allocator for both intermediate outputs and
// parser calls. No temporary buffers or stack-local budget pointers escape.
fn auditConversion(doc: *Document, origin: ?*const HtmlDocument) !void {
    const allocator = doc.allocator;
    const options = doc.options;
    const md = try renderValidated(allocator, doc, options, render_markdown.render);
    defer allocator.free(md);
    const html_bytes = try toHtml(allocator, md, options);
    defer allocator.free(html_bytes);
    const fidelity = @import("fidelity.zig");
    if (origin) |tree| return fidelity.compareTree(doc, tree, html_bytes);
    try fidelity.compare(doc, html_bytes);
}

/// Copy the input so that its original storage can be released immediately.
pub fn parseMarkdownCopy(
    allocator: std.mem.Allocator,
    source: []const u8,
    options: Options,
) !Document {
    return parseDocument(
        allocator,
        source,
        options,
        true,
        markdown.parse,
    );
}

/// Copy the fragment into the semantic document. Release it with Document.deinit.
pub fn parseHtmlCopy(allocator: std.mem.Allocator, source: []const u8, options: Options) !Document {
    return parseDocument(
        allocator,
        source,
        options,
        true,
        html.parse,
    );
}

/// Keep source alive and unchanged until Document.deinit. Use parseMarkdownCopy
/// when the caller needs to reuse the input buffer immediately.
pub fn parseMarkdown(allocator: std.mem.Allocator, source: []const u8, options: Options) !Document {
    return parseDocument(
        allocator,
        source,
        options,
        false,
        markdown.parse,
    );
}

/// Map an HTML fragment to Markdown semantics. Keep source alive and unchanged
/// until Document.deinit. Use parseHtmlCopy to reuse the input buffer earlier.
pub fn parseHtml(allocator: std.mem.Allocator, source: []const u8, options: Options) !Document {
    return parseDocument(
        allocator,
        source,
        options,
        false,
        html.parse,
    );
}

pub fn toHtml(allocator: std.mem.Allocator, source: []const u8, options: Options) ![]u8 {
    var doc = try parseMarkdown(allocator, source, options);
    defer doc.deinit();
    return renderValidated(allocator, &doc, options, render_html.render);
}
