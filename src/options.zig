//! Policies are copied by value. Keep referenced strings, plugin tables and
//! cancellation flags alive for every operation and document that uses them.

const std = @import("std");

const Slice = []const u8;

/// Scheme and host comparisons ignore ASCII case. Authorities reject userinfo.
/// Relative paths and network paths have independent switches.
pub const UrlPolicy = struct {
    /// The built-in scheme exclusions apply even to entries in this list.
    schemes: []const Slice = &.{ "http", "https", "mailto" },
    /// Null skips host filtering and allows explicit ports. A list requires
    /// an exact ASCII hostname without any port and excludes schemes without
    /// an authority. An empty list leaves only permitted relative references.
    hosts: ?[]const Slice = null,
    relative: bool = true,
    network_paths: bool = false,

    /// Check a decoded URL as supplied, without resolving it against a base.
    pub fn allows(self: UrlPolicy, input: Slice) bool {
        const url = std.mem.trim(u8, input, " ");
        for (url) |c| if (c < 32 or c == 127 or c == '\\') return false;
        if (std.mem.startsWith(u8, url, "//"))
            return self.network_paths and self.authority(url[2..]);
        const sep = std.mem.findAny(u8, url, ":/?#") orelse return self.relative;
        if (url[sep] != ':') return self.relative;
        const scheme = url[0..sep];
        if (sep == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
        for (scheme) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+.-", c) == null)
                return false;
        }
        const eq = std.ascii.eqlIgnoreCase;
        for ([_]Slice{ "javascript", "vbscript", "data", "file", "blob" }) |denied|
            if (eq(scheme, denied)) return false;
        for (self.schemes) |allowed| {
            if (!eq(scheme, allowed)) continue;
            const rest = url[sep + 1 ..];
            if (std.mem.startsWith(u8, rest, "//")) return self.authority(rest[2..]);
            return self.hosts == null and !eq(scheme, "http") and !eq(scheme, "https");
        }
        return false;
    }

    fn authority(self: UrlPolicy, rest: Slice) bool {
        const host = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
        if (host.len == 0 or std.mem.findAny(u8, host, " @") != null) return false;
        const hosts = self.hosts orelse return true;
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
        for (hosts) |allowed| if (std.ascii.eqlIgnoreCase(host, allowed)) return true;
        return false;
    }
};

pub fn safeUrl(url_policy: ?UrlPolicy, unsafe_urls: bool, url: Slice) bool {
    if (url_policy) |policy| return policy.allows(url);
    if (unsafe_urls) return true;
    const trimmed = std.mem.trimStart(u8, url, " \t\r\n");
    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return true;
    const slash = std.mem.findAny(u8, trimmed, "/?#") orelse trimmed.len;
    if (colon > slash) return true;
    const scheme = trimmed[0..colon];
    return std.ascii.eqlIgnoreCase(scheme, "http") or
        std.ascii.eqlIgnoreCase(scheme, "https") or
        std.ascii.eqlIgnoreCase(scheme, "mailto") or
        std.ascii.eqlIgnoreCase(scheme, "xmpp") or
        std.ascii.eqlIgnoreCase(scheme, "ftp") or
        std.ascii.eqlIgnoreCase(scheme, "tel");
}

pub const Extensions = struct {
    table: bool = false,
    strikethrough: bool = false,
    task_list: bool = false,
    autolink: bool = false,
    tag_filter: bool = false,
    footnote: bool = false,
    math: bool = false,
    front_matter: bool = false,
    attributes: bool = false,
    containers: bool = false,
    definition_lists: bool = false,
    wiki_links: bool = false,
    highlight: bool = false,
    subscript: bool = false,
    superscript: bool = false,
    abbreviations: bool = false,
    citations: bool = false,
    emoji: bool = false,

    pub const extended: Extensions = blk: {
        var result = gfm;
        result.front_matter = true;
        result.attributes = true;
        result.containers = true;
        result.definition_lists = true;
        result.wiki_links = true;
        result.highlight = true;
        result.subscript = true;
        result.superscript = true;
        break :blk result;
    };

    pub const gfm: Extensions = .{
        .table = true,
        .strikethrough = true,
        .task_list = true,
        .autolink = true,
        .tag_filter = true,
    };
};

pub const Limits = struct {
    /// Root depth is zero. Bound recursive parsing and rendering even if a
    /// caller raises the soft limit. A smaller limit may be used on small stacks.
    pub const depth_ceiling = 128;
    max_depth: usize = depth_ceiling,
    /// Limit live allocation requests during a parse, including scratch, copied
    /// input and intermediate audit output. Borrowed input and final rendering
    /// outside the parser are separate from this budget.
    max_parse_bytes: usize = 256 << 20,
    /// Cap generated empty cells independently of the node/memory budgets.
    max_table_padding: usize = 65_536,
    /// Shared lookahead budget for inline destinations, math delimiters,
    /// container fences and retained HTML pairs.
    max_link_scan_bytes: usize = 64 << 20,
    max_nodes: usize = 1_000_000,
    /// HTML token and tree errors share both diagnostic limits. Semantic
    /// diagnostics use a separate count and byte allowance.
    max_diagnostics: usize = 65_536,
    /// Count issue records by size. Spare capacity falls under max_parse_bytes.
    max_diagnostic_bytes: usize = 4 << 20,
    /// Counts charged units such as source bytes, nodes and plugin probes.
    /// Time spent inside a callback is under the plugin's control.
    max_work: usize = 256 << 20,
    max_input_bytes: usize = 16 << 20,
    max_output_bytes: usize = 64 << 20,
    /// A caller on another thread may set this borrowed flag. Cancellation
    /// takes effect at the next check and cannot interrupt a running callback.
    cancellation: ?*const std.atomic.Value(bool) = null,

    pub fn check(self: *const Limits) !void {
        if (self.cancellation) |flag| {
            if (flag.load(.monotonic)) return error.Cancelled;
        }
    }

    /// Add to the caller's counter only if cancellation and work checks pass.
    pub fn charge(self: *const Limits, spent: *usize, count: usize) !void {
        try self.check();
        if (count > self.max_work -| spent.*) return error.WorkLimit;
        spent.* += count;
    }
};

pub const HtmlOptions = struct {
    /// Allow emits unsanitized markup. Use only with trusted document content.
    raw_html: enum { escape, omit, allow } = .escape,
    /// Bypass the built-in scheme check. An explicit url_policy still applies.
    unsafe_urls: bool = false,
    heading_ids: bool = false,
    github_ids: bool = false,
    footnote_backlinks: bool = false,
    xhtml: bool = true,
};

pub const MarkdownOptions = struct {
    bullet: enum { dash, plus, asterisk } = .dash,
    emphasis: enum { asterisk, underscore } = .asterisk,
    heading: enum { atx, setext } = .atx,
};

/// Specialize the configuration once with the document's plugin type.
pub fn OptionsFor(comptime Plugin: type) type {
    return struct {
        const Self = @This();

        /// Reject ill-formed UTF-8 instead of passing non-UTF-8 source bytes through.
        strict_utf8: bool = false,
        /// Use scripting-enabled noscript tokenization. Never executes scripts.
        scripting: bool = false,
        extensions: Extensions = .{},
        plugins: []const Plugin = &.{},
        /// Borrowed short codes take priority over the small built-in set.
        emoji_map: []const struct { name: []const u8, value: []const u8 } = &.{},
        limits: Limits = .{},
        html: HtmlOptions = .{},
        url_policy: ?UrlPolicy = null,
        markdown: MarkdownOptions = .{},
        /// Keep source for attributed and unsupported HTML in Markdown. Trusted inputs only.
        retain_html: bool = false,
        /// Audit and strict modes render and reparse the Markdown to detect loss.
        /// Strict mode returns LossyConversion after notifying diagnostic hooks.
        conversion: enum { semantic, audit, strict } = .semantic,
        unsupported_html: enum { unwrap, preserve, drop, reject } = .unwrap,

        pub const default: Self = .{};
        pub const commonmark: Self = .{};
        pub const extended: Self = .{
            .extensions = .extended,
            .html = .{ .xhtml = false },
        };
        pub const gfm: Self = .{
            .extensions = .gfm,
            .html = .{ .xhtml = false },
        };
    };
}

test "URL policies match hosts and schemes independently of ASCII case" {
    const testing = std.testing;
    const policy = UrlPolicy{
        .schemes = &.{"https"},
        .hosts = &.{"docs.example.org"},
    };

    try testing.expect(policy.allows("HTTPS://DOCS.EXAMPLE.ORG/page"));
    try testing.expect(policy.allows("/image.png"));
    try testing.expect(!policy.allows("https://other.example.org"));
    try testing.expect(!policy.allows("//docs.example.org"));
    try testing.expect(!policy.allows("http://docs.example.org"));
}
