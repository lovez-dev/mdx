//! Convert an HTML fragment to Markdown using the default options.

const std = @import("std");
const mdx = @import("mdx");

pub fn main(init: std.process.Init) !void {
    const html =
        \\<h2>Recipe</h2>
        \\<p>Add <strong>milk</strong> and stir.</p>
    ;
    const markdown = try mdx.toMarkdown(init.gpa, html, .{});
    defer init.gpa.free(markdown);

    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, markdown);
    try stdout.writeStreamingAll(init.io, "\n");
}
