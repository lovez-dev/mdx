const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const lib = b.addModule("mdx", module_options);

    const docs = b.addObject(.{ .name = "mdx", .root_module = lib });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the library reference").dependOn(&install_docs.step);

    const cli = b.addExecutable(.{
        .name = "mdx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mdx", .module = lib }},
        }),
    });
    b.installArtifact(cli);
    const run = b.addRunArtifact(cli);
    run.addPassthruArgs();
    b.step("run", "Convert stdin to stdout").dependOn(&run.step);

    const filter = b.option([]const u8, "test-filter", "Run matching tests only");
    const filters: []const []const u8 = if (filter) |pattern| &.{pattern} else &.{};
    const unit_tests = b.addTest(.{
        .name = "mdx-unit",
        .root_module = lib,
        .filters = filters,
    });

    const test_step = b.step("test", "Run library unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const check = b.step("check", "Check formatting, unit tests, examples and CLI output");
    check.dependOn(test_step);
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("src"),
            b.path("examples"),
            b.path("build.zig"),
            b.path("build.zig.zon"),
        },
        .check = true,
    });
    check.dependOn(&fmt.step);
    for (cli_cases) |case| {
        const probe = b.addRunArtifact(cli);
        probe.addArgs(case.args);
        probe.setStdIn(.{ .bytes = case.input });
        probe.expectExitCode(case.status);
        probe.expectStdOutEqual(case.output);
        if (case.status == 2) {
            probe.expectStdErrMatch("Usage: mdx");
        } else probe.expectStdErrEqual(case.stderr);
        check.dependOn(&probe.step);
    }

    for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{example.name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "mdx", .module = lib }},
            }),
        });
        b.step(example.name, example.description).dependOn(&b.addRunArtifact(exe).step);

        const probe = b.addRunArtifact(exe);
        probe.expectStdOutEqual(example.output);
        probe.expectStdErrEqual("");
        probe.expectExitCode(0);
        check.dependOn(&probe.step);
    }
}

const examples = [_]struct {
    name: []const u8,
    description: []const u8,
    output: []const u8,
}{
    .{
        .name = "markdown-to-html",
        .description = "Run the Markdown to HTML example",
        .output = "<h1>Shopping</h1>\n<p>Buy <del>tea</del> <strong>coffee</strong>.</p>\n",
    },
    .{
        .name = "html-to-markdown",
        .description = "Run the HTML to Markdown example",
        .output = "## Recipe\n\nAdd **milk** and stir.\n",
    },
};

const cli_cases = [_]struct {
    args: []const []const u8,
    input: []const u8 = "",
    output: []const u8 = "",
    status: u8 = 0,
    stderr: []const u8 = "",
}{
    .{
        .args = &.{ "markdown-to-html", "--heading-ids", "--gfm" },
        .input = "# ~~old~~",
        .output = "<h1 id=\"heading-1\"><del>old</del></h1>\n",
    },
    .{
        .args = &.{"html-to-markdown"},
        .input = "<p>中文</p>",
        .output = "中文",
    },
    .{
        .args = &.{"format"},
        .input = "Hello\n===",
        .output = "# Hello",
    },
    .{
        .args = &.{"text"},
        .input = "**Hello**",
        .output = "Hello",
    },
    .{
        .args = &.{"toc"},
        .input = "# Hello",
        .output = "- [Hello](#heading-1)\n",
    },
    .{
        .args = &.{ "markdown-to-html", "--extended" },
        .input = "H~2~O ==hot==",
        .output = "<p>H<sub>2</sub>O <mark>hot</mark></p>\n",
    },
    .{
        .args = &.{ "html-to-markdown", "--retain-html" },
        .input = "<p class='lead'>Hello</p>",
        .output = "<p class='lead'>Hello</p>",
    },
    .{
        .args = &.{ "format", "--retain-html" },
        .status = 2,
    },
    .{
        .args = &.{ "html-to-markdown", "--trusted-html" },
        .status = 2,
    },
    .{
        .args = &.{ "markdown-to-html", "--trusted-html" },
        .input = "<x-card>hello\n\n**world**</x-card>",
        .output = "<x-card>hello\n\n**world**</x-card>\n",
    },
    .{
        .args = &.{ "text", "--gfm", "--extended" },
        .status = 2,
    },
    .{
        .args = &.{
            "markdown-to-html",
            "--emoji",
            "--citations",
            "--abbreviations",
            "--github-ids",
        },
        .input = "# Hi!\n\nAPI [@key] :rocket:\n\n*[API]: Interface",
        .output = "<h1 id=\"hi\">Hi!</h1>\n<p><abbr title=\"Interface\">API</abbr> " ++
            "<cite data-cite=\"key\">[key]</cite> 🚀</p>\n",
    },
    .{
        .args = &.{"html-diagnostics"},
        .input = "x\r\n🙂<p a A>",
        .output = "2:9 byte=13 duplicate-attribute\n",
    },
    .{
        .args = &.{"html-diagnostics"},
        .input = "<script>&bogus;</script>",
    },
    .{
        .args = &.{"tree-diagnostics"},
        .input = "<!doctype html>\r\n🙂</div>",
        .output = "2:3 byte=21 unexpected-end-tag\n",
    },
    .{
        .args = &.{ "html-to-markdown", "--strict" },
        .input = "<p class=x>hello</p>",
        .status = 1,
        .stderr = "mdx: LossyConversion\n",
    },
    .{
        .args = &.{ "html-to-markdown", "--audit" },
        .input = "<p class=x>hello</p>",
        .output = "hello",
        .stderr = "mdx: attribute bytes=0..20\nmdx: changed_attributes bytes=0..20\n",
    },
    .{
        .args = &.{ "format", "--strict" },
        .status = 2,
    },
    .{
        .args = &.{"sanitize"},
        .input = "<p class='x'>Hi <a href='/safe'>read</a><script>x</script></p>",
        .output = "<p>Hi <a href=\"/safe\">read</a></p>",
    },
    .{
        .args = &.{"invalid"},
        .status = 2,
    },
    .{
        .args = &.{ "text", "--unknown" },
        .status = 2,
    },
    .{
        .args = &.{ "markdown-to-html", "--gfm" },
        .input = "\xff",
        .status = 1,
        .stderr = "mdx: expected UTF-8 input\n",
    },
};
