//! Render Markdown with GitHub Flavored Markdown extensions.

const std = @import("std");
const mdx = @import("mdx");

pub fn main(init: std.process.Init) !void {
    const markdown =
        \\# Shopping
        \\
        \\Buy ~~tea~~ **coffee**.
    ;
    const html = try mdx.toHtml(init.gpa, markdown, .gfm);
    defer init.gpa.free(html);

    try std.Io.File.stdout().writeStreamingAll(init.io, html);
}
