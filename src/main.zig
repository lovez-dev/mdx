const std = @import("std");
const Io = std.Io;
const mdx = @import("mdx");

const usage =
    \\Usage: mdx <mode> [--gfm | --extended] [--heading-ids | --github-ids]
    \\           [--retain-html | --trusted-html] [--strict | --audit] [--footnotes] [--math]
    \\           [--abbreviations] [--citations] [--emoji]
    \\Use --retain-html only with trusted HTML-to-Markdown input.
    \\Use --trusted-html only to render trusted Markdown with raw HTML enabled.
    \\Read UTF-8 from stdin and write the result to stdout.
    \\Modes: markdown-to-html, html-to-markdown, format, text, toc, html-diagnostics, tree-diagnostics, sanitize
    \\
;

const Mode = enum {
    @"markdown-to-html",
    @"html-to-markdown",
    @"html-diagnostics",
    @"tree-diagnostics",
    sanitize,
    format,
    text,
    toc,
};

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        switch (err) {
            error.InvalidArguments => {
                std.debug.print("{s}", .{usage});
                return 2;
            },
            error.InvalidUtf8 => std.debug.print("mdx: expected UTF-8 input\n", .{}),
            error.InputLimit, error.StreamTooLong => std.debug.print("mdx: input too large\n", .{}),
            else => std.debug.print("mdx: {s}\n", .{@errorName(err)}),
        }
        return 1;
    };
    return 0;
}

// Git Bash and similar launchers can pass overlapped pipe handles. Zig's
// standard handles default to synchronous I/O. That assumption fails once a
// write must wait for the reader to make space. Consoles may not support Mode.
fn standardStream(handle: Io.File) Io.File {
    if (@import("builtin").os.tag != .windows) return handle;
    const windows = std.os.windows;
    var file = handle;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.MODE.INFORMATION = undefined;
    const result = windows.ntdll.NtQueryInformationFile(
        file.handle,
        &status,
        &info,
        @sizeOf(@TypeOf(info)),
        .Mode,
    );
    if (result == .SUCCESS) file.flags.nonblocking = info.Mode.IO == .ASYNCHRONOUS;
    return file;
}

fn run(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stdout_buffer: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .initStreaming(standardStream(.stdout()), init.io, &stdout_buffer);
    const writer = &stdout.interface;
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try writer.writeAll(usage);
        return writer.flush();
    }
    if (args.len < 2) return error.InvalidArguments;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.InvalidArguments;
    var gfm = false;
    var extended = false;
    var retain_html = false;
    var trusted_html = false;
    var strict = false;
    var audit = false;
    var heading_ids = false;
    var github_ids = false;
    var footnotes = false;
    var math = false;
    var abbreviations = false;
    var citations = false;
    var emoji = false;
    for (args[2..]) |flag| {
        if (std.mem.eql(u8, flag, "--gfm")) {
            gfm = true;
        } else if (std.mem.eql(u8, flag, "--extended")) {
            extended = true;
        } else if (std.mem.eql(u8, flag, "--retain-html")) {
            retain_html = true;
        } else if (std.mem.eql(u8, flag, "--trusted-html")) {
            trusted_html = true;
        } else if (std.mem.eql(u8, flag, "--strict")) {
            strict = true;
        } else if (std.mem.eql(u8, flag, "--audit")) {
            audit = true;
        } else if (std.mem.eql(u8, flag, "--heading-ids")) {
            heading_ids = true;
        } else if (std.mem.eql(u8, flag, "--github-ids")) {
            github_ids = true;
        } else if (std.mem.eql(u8, flag, "--footnotes")) {
            footnotes = true;
        } else if (std.mem.eql(u8, flag, "--math")) {
            math = true;
        } else if (std.mem.eql(u8, flag, "--abbreviations")) {
            abbreviations = true;
        } else if (std.mem.eql(u8, flag, "--citations")) {
            citations = true;
        } else if (std.mem.eql(u8, flag, "--emoji")) {
            emoji = true;
        } else return error.InvalidArguments;
    }
    if ((gfm and extended) or (github_ids and heading_ids)) return error.InvalidArguments;
    const fixed_args = mode == .@"html-diagnostics" or
        mode == .@"tree-diagnostics" or mode == .sanitize;
    if (fixed_args and args.len != 2)
        return error.InvalidArguments;
    if (retain_html and mode != .@"html-to-markdown") return error.InvalidArguments;
    var options: mdx.Options = if (extended) .extended else if (gfm) .gfm else .default;
    if (trusted_html and mode != .@"markdown-to-html") return error.InvalidArguments;
    if ((strict or audit) and (mode != .@"html-to-markdown" or (strict and audit)))
        return error.InvalidArguments;
    options.conversion = if (strict) .strict else if (audit) .audit else .semantic;
    options.retain_html = retain_html or trusted_html;
    if (trusted_html) options.html.raw_html = .allow;
    options.strict_utf8 = true;
    options.html.heading_ids = heading_ids;
    options.html.github_ids = github_ids;
    options.html.footnote_backlinks = footnotes;
    options.extensions.footnote = footnotes;
    options.extensions.math = math;
    options.extensions.abbreviations = abbreviations;
    options.extensions.citations = citations;
    options.extensions.emoji = emoji;

    var buffer: [4096]u8 = undefined;
    var stdin: Io.File.Reader = .initStreaming(standardStream(.stdin()), init.io, &buffer);
    const limit = Io.Limit.limited(options.limits.max_input_bytes + 1);
    const input = try stdin.interface.allocRemaining(allocator, limit);
    defer allocator.free(input);
    if (mode == .sanitize) {
        const cleaned = try mdx.sanitizeHtml(allocator, input, .{});
        defer allocator.free(cleaned);
        try writer.writeAll(cleaned);
        return writer.flush();
    }
    if (mode == .@"html-diagnostics" or mode == .@"tree-diagnostics") {
        var dom = try mdx.parseHtmlDocument(allocator, input, options);
        defer dom.deinit();
        const issues = if (mode == .@"tree-diagnostics") dom.tree_errors else dom.token_errors;
        for (issues) |issue| {
            try writer.print("{d}:{d} byte={d} {s}\n", .{
                issue.line, issue.col, issue.offset, issue.code,
            });
        }
        return writer.flush();
    }
    var doc = switch (mode) {
        .@"html-to-markdown" => try mdx.parseHtml(allocator, input, options),
        else => try mdx.parseMarkdown(allocator, input, options),
    };
    defer doc.deinit();

    if (audit) {
        for (doc.diagnostics.items) |warning| {
            const reason = if (warning.reason) |r| @tagName(r) else @tagName(warning.kind);
            if (warning.span) |span| {
                std.debug.print("mdx: {s} bytes={d}..{d}\n", .{ reason, span.start, span.end });
            } else std.debug.print("mdx: {s}\n", .{reason});
        }
    }
    if (mode == .format) options.unsupported_html = .preserve;
    switch (mode) {
        .@"html-diagnostics", .@"tree-diagnostics", .sanitize => unreachable,
        .@"html-to-markdown", .format => try mdx.writeMarkdown(&doc, writer, options),
        .text => try mdx.writeText(&doc, writer, options),
        .toc => try mdx.writeToc(&doc, writer, options),
        .@"markdown-to-html" => try mdx.writeHtml(&doc, writer, options),
    }
    try writer.flush();
}
