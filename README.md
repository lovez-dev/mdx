# mdx

mdx is a pure Zig library and CLI for converting Markdown to HTML and HTML
fragments to Markdown. It has no third-party runtime dependencies. Both parsers
produce an editable document tree. For edits that need to preserve the original
HTML markup, use the separate HTML document API. mdx does not process JSX.

## Use the Zig library

With [Zig 0.17.1](https://ziglang.org/download/), run the following command
from your project root. For a new project, run `zig init` in an empty directory first.

```sh
zig fetch --save=mdx "git+https://github.com/lovez-dev/mdx.git#main"
```

Zig resolves `main` to a commit. Check in the updated `build.zig.zon` to keep
the dependency URL and package hash pinned.

In `build.zig`, add the module after creating `exe` with `b.addExecutable`.

```zig
const mdx = b.dependency("mdx", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("mdx", mdx.module("mdx"));
```

Put this example in `src/main.zig` and run `zig build run`. It renders Markdown
with GitHub Flavored Markdown (GFM) extensions, then converts the HTML back to
Markdown. Free both results with the allocator that created them.

```zig
const std = @import("std");
const mdx = @import("mdx");

pub fn main(init: std.process.Init) !void {
    const html = try mdx.toHtml(init.gpa, "Buy ~~tea~~ **coffee**.", .gfm);
    defer init.gpa.free(html);

    const markdown = try mdx.toMarkdown(init.gpa, html, .gfm);
    defer init.gpa.free(markdown);

    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, html);
    try stdout.writeStreamingAll(init.io, markdown);
}
```

The program prints the HTML followed by the normalized Markdown.

```text
<p>Buy <del>tea</del> <strong>coffee</strong>.</p>
Buy ~~tea~~ **coffee**.
```

## Command line

Clone the repository and build the CLI with Zig 0.17.1.

```sh
git clone https://github.com/lovez-dev/mdx.git
cd mdx
zig build -Doptimize=safe
```

The CLI reads one UTF-8 document from stdin and writes the result to stdout.
Try both directions in Bash.

```sh
printf 'Buy ~~tea~~ **coffee**.\n' | zig-out/bin/mdx markdown-to-html --gfm
printf '<p>Add <strong>milk</strong>.</p>' | zig-out/bin/mdx html-to-markdown
```

Run `zig-out/bin/mdx --help` for all modes and flags. Exit code 2 indicates
invalid arguments and 1 indicates a processing error. Discard partial output
if a command fails.

## Conversion options

| Zig preset | CLI flag | Markdown syntax |
| --- | --- | --- |
| `.default` | None | CommonMark |
| `.gfm` | `--gfm` | Adds tables, task lists, strikethrough, autolinks and tag filtering |
| `.extended` | `--extended` | GFM plus features such as front matter and wiki links |

Converting HTML to Markdown can drop attributes and change the document structure.
For example, `<p class="lead">Hi</p>` becomes `Hi`, losing the class.

- To inspect losses, use `html-to-markdown --audit`. The CLI writes diagnostics
  to stderr. In Zig, set `options.conversion = .audit`, call `mdx.parseHtml` and
  inspect `doc.diagnostics.items` before `doc.deinit()`.
- To reject detected losses, use `html-to-markdown --strict` or set
  `options.conversion = .strict`. The library returns `error.LossyConversion`.

By default, `mdx.toHtml` escapes raw HTML and checks URL schemes.
Use `html-to-markdown --retain-html` and `markdown-to-html --trusted-html` only
with trusted input. Preserved markup can contain scripts and unchecked URLs.
For untrusted HTML, `mdx.sanitizeHtml` or the `sanitize` command produces a
fragment for an HTML body. Keep it out of attributes, scripts and styles.

## Working with documents

- `mdx.parseMarkdown` and `mdx.parseHtml` borrow their input. Keep it alive and
  unchanged until `doc.deinit()`. Use `parseMarkdownCopy` or `parseHtmlCopy` to
  release the input sooner. Keep borrowed option data alive in either case.
- Use `mdx.parseHtmlDocument` and `writeSource` to edit HTML while preserving
  untouched source. Look up nodes again after a successful edit.
- Use `mdx.HtmlStream` to tokenize HTML in chunks or `mdx.MarkdownEditor` to
  update Markdown incrementally. See the [public API](src/root.zig).
- Set `options.strict_utf8 = true` to reject invalid UTF-8 in the library.
  [Resource limits](src/options.zig) default to 16 MiB of input, 64 MiB of
  output and 256 MiB of live parse allocations. Adjust them with `options.limits`.

## Development

Run these commands from the repository root.

| Command | Purpose |
| --- | --- |
| `zig build markdown-to-html` | Run the [Markdown example](examples/markdown-to-html.zig) |
| `zig build html-to-markdown` | Run the [HTML example](examples/html-to-markdown.zig) |
| `zig build test` | Run unit tests |
| `zig build check` | Check formatting, unit tests, CLI behavior and both examples |
| `zig build check -Doptimize=safe` | Run the same checks in ReleaseSafe |
| `zig build docs` | Generate the API reference in `zig-out/docs` |

## License

The project code uses the [MIT License](LICENSE). The same file includes
the Unicode License v3 for the Unicode 15.1 ranges and case folding data
in `src/text/unicode_data.zig`. Python 3.13 supplied these tables and the
[WHATWG named character references](https://html.spec.whatwg.org/entities.json)
in `src/text/entity_data.zig` via `html.entities.html5`.
