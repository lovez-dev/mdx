//! Parse original or normalized inline bytes. Input offsets are local while
//! resolving delimiters. Origin maps them back across stripped container
//! prefixes, line endings and table escapes after the tree is complete.

const std = @import("std");
const ast = @import("../ast/document.zig");

const chars = @import("chars.zig");
const isUnicodeWhitespace = chars.isUnicodeWhitespace;
const isUnicodePunctuation = chars.isUnicodePunctuation;
const isAsciiPunctuation = chars.isAsciiPunctuation;
const previousCodepoint = chars.previousCodepoint;
const nextCodepoint = chars.nextCodepoint;
const links = @import("links.zig");
const References = links.References;
const InlineDestination = links.InlineDestination;
const parseInlineDestination = links.parseInlineDestination;
const validLabelLength = links.validLabelLength;
const findDefinitionLabelEnd = links.findDefinitionLabelEnd;
const decodeEscapesAndEntities = links.decodeEscapesAndEntities;
const raw_html = @import("raw_html.zig");

/// Inline parsing is sequential. Reuse arena storage across blocks,
/// but never carry an opener or delimiter from one block to another.
pub const Stacks = struct {
    brackets: std.ArrayList(Bracket) = .empty,
    delimiters: std.ArrayList(Delimiter) = .empty,
};

/// Each contiguous run starts at a source byte boundary. A normalized
/// newline covers CRLF and stripped prefixes, and a table pipe owns its escape.
pub const Origin = struct {
    lines: []const Line,
    offset: usize,
    pub const Line = struct { local: usize, original: usize };
    fn resolve(self: Origin, index: usize) usize {
        const pos = self.offset + index;
        var lo: usize = 0;
        var hi = self.lines.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lines[mid].local <= pos) lo = mid else hi = mid;
        }
        const line = self.lines[lo];
        return line.original + (pos - line.local);
    }
};

/// Append to an existing block. Each pass resets the delimiter stacks but
/// shares the document's remaining lookahead budget with subsequent blocks.
pub fn parse(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    input: []const u8,
    refs: *const References,
    scan_remaining: *usize,
    stacks: *Stacks,
    origin: ?Origin,
) !void {
    const first = doc.nodes.items.len;
    var parser = Parser{
        .doc = doc,
        .scratch = scratch,
        .input = input,
        .refs = refs,
        .base = if (origin != null) 0 else sourceOffset(doc.source, input),
        .scan_remaining = scan_remaining,
    };
    try parser.parseRange(parent, 0, input.len, stacks);
    if (origin) |map| {
        for (doc.nodes.items[first..]) |*node| {
            if (node.span) |*span| {
                span.start = map.resolve(span.start);
                span.end = map.resolve(span.end);
            }
        }
    }
}

const inline_trigger = blk: {
    var flags: [256]bool = @splat(false);
    for ("\\\n`<[]!*_~$hw") |c| flags[c] = true;
    break :blk flags;
};

// Include entity and email markers, which the general scan handles separately.
const plain_trigger = blk: {
    var flags = inline_trigger;
    flags['&'] = true;
    flags['='] = true;
    flags['^'] = true;
    flags['@'] = true;
    break :blk flags;
};

pub fn isPlainText(input: []const u8) bool {
    for (input) |byte| if (plain_trigger[byte]) return false;
    return true;
}

pub fn addPlainText(doc: *ast.Document, parent: ast.NodeId, input: []const u8) !void {
    const span: ?ast.Span = if (sourceOffset(doc.source, input)) |start| .{
        .start = start,
        .end = start + input.len,
    } else null;
    _ = try ast.addSpanned(
        doc,
        parent,
        .{ .text = try doc.text(input) },
        span,
    );
}

fn word(c: u8) bool {
    return c >= 128 or std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn validAbbreviation(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (!word(c) or c == '_') return false;
    return true;
}

fn emoji(doc: *ast.Document, name: []const u8) !?[]const u8 {
    for (doc.options.emoji_map) |entry| {
        try doc.charge(1);
        if (std.mem.eql(u8, name, entry.name)) return entry.value;
    }
    const defaults = std.StaticStringMap([]const u8).initComptime(.{
        .{ "smile", "😄" },
        .{ "+1", "👍" },
        .{ "thumbsup", "👍" },
        .{ "-1", "👎" },
        .{ "heart", "❤️" },
        .{ "rocket", "🚀" },
        .{ "warning", "⚠️" },
        .{ "tada", "🎉" },
        .{ "fire", "🔥" },
        .{ "eyes", "👀" },
        .{ "wave", "👋" },
        .{ "coffee", "☕" },
    });
    return defaults.get(name);
}

const Parser = struct {
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    input: []const u8,
    refs: *const References,
    base: ?usize,
    scan_remaining: *usize,
    // Filled only after the first unmatched backtick run. Avoid rescanning
    // the entire paragraph for each remaining distinct delimiter width.
    last_ticks: ?std.AutoHashMapUnmanaged(usize, usize) = null,
    missing_closers: [4]bool = @splat(false),

    fn parseRange(
        self: *Parser,
        parent: ast.NodeId,
        start: usize,
        end: usize,
        stacks: *Stacks,
    ) anyerror!void {
        try self.doc.charge(end - start);
        const brackets = &stacks.brackets;
        const delimiters = &stacks.delimiters;
        brackets.clearRetainingCapacity();
        delimiters.clearRetainingCapacity();
        const ext = self.doc.options.extensions;
        const extra = ext.highlight or ext.superscript;
        const terms = self.refs.abbreviations.count() != 0;
        const autolink = self.autolinkEnabled();
        const custom = @import("../hooks.zig").hasInline(self.doc.options);
        const has_email = autolink and std.mem.findScalar(u8, self.input[start..end], '@') != null;
        var last_link: ?usize = null;
        var text_start = start;
        var index = start;
        scan: while (index < end) {
            if (custom) {
                for (self.doc.options.plugins) |p| {
                    const match = p.inline_match orelse continue;
                    try self.doc.charge(1);
                    const m = try match(p.context, self.input[index..end]) orelse continue;
                    if (m.consumed == 0 or m.consumed > end - index) return error.InvalidMatch;
                    try self.emitText(parent, text_start, index);
                    const data = try @import("../hooks.zig").stable(self.doc, m.data);
                    _ = try self.add(parent, data, index, index + m.consumed);
                    index += m.consumed;
                    text_start = index;
                    continue :scan;
                }
            }
            // Skip ordinary prose in one tight loop. Email addresses can
            // start with any word byte, so keep the full scan in that case.
            if (!has_email and !custom and !terms and !ext.emoji) {
                if (extra) {
                    while (index < end and !inline_trigger[self.input[index]] and
                        self.input[index] != '=' and self.input[index] != '^') index += 1;
                } else {
                    while (index < end and !inline_trigger[self.input[index]]) index += 1;
                }
                if (index == end) break;
            }
            const byte = self.input[index];

            if (byte == '\\' and index + 1 < end and isAsciiPunctuation(self.input[index + 1])) {
                index += 2;
                continue;
            }

            if (byte == '\n') {
                const hard_start = hardBreakStart(self.input, text_start, index);
                if (hard_start) |break_start| {
                    try self.emitText(parent, text_start, break_start);
                    _ = try self.add(parent, .hard_break, break_start, index + 1);
                } else {
                    const trim = std.mem.trimEnd(u8, self.input[text_start..index], " ");
                    try self.emitText(parent, text_start, text_start + trim.len);
                    _ = try self.add(parent, .soft_break, index, index + 1);
                }
                index += 1;
                text_start = index;
                continue;
            }

            if (byte == '`') {
                if (try self.parseCodeSpan(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = index;
                } else index += markerRun(self.input, index, end, byte);
                continue;
            }
            if (byte == '<') {
                if (try self.parseAngle(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = index;
                    continue;
                }
            }

            if (terms and word(byte) and (index == 0 or !word(self.input[index - 1]))) {
                var last = index + 1;
                while (last < end and word(self.input[last])) last += 1;
                const name = self.input[index..last];
                if (self.refs.abbreviations.get(name)) |value| {
                    try self.emitText(parent, text_start, index);
                    const node = try self.add(
                        parent,
                        .{ .abbreviation = value },
                        index,
                        last,
                    );
                    try self.addText(node, name, index, last);
                    index = last;
                    text_start = last;
                    continue;
                }
            }
            if (ext.emoji and byte == ':') {
                var last = index + 1;
                while (last < end and last - index <= 64) : (last += 1) {
                    const c = self.input[last];
                    if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '+') break;
                }
                if (last > index + 1 and last < end and self.input[last] == ':') {
                    const name = self.input[index + 1 .. last];
                    if (try emoji(self.doc, name)) |value| {
                        try self.emitText(parent, text_start, index);
                        _ = try self.add(parent, .{ .emoji = .{
                            .name = try self.doc.text(name),
                            .value = try self.doc.text(value),
                        } }, index, last + 1);
                        index = last + 1;
                        text_start = index;
                        continue;
                    }
                }
            }
            if (ext.citations and byte == '[' and index + 2 < end and
                self.input[index + 1] == '@')
            {
                var last = index + 2;
                while (last < end and (word(self.input[last]) or
                    std.mem.findScalar(u8, "-:.", self.input[last]) != null)) last += 1;
                if (last > index + 2 and last < end and self.input[last] == ']' and
                    (last + 1 == end or
                        (self.input[last + 1] != '(' and self.input[last + 1] != '[')))
                {
                    try self.emitText(parent, text_start, index);
                    const key = try self.doc.text(self.input[index + 2 .. last]);
                    _ = try self.add(
                        parent,
                        .{ .citation = key },
                        index,
                        last + 1,
                    );
                    index = last + 1;
                    text_start = index;
                    continue;
                }
            }
            if (ext.wiki_links and byte == '[' and brackets.items.len == 0 and
                index + 1 < end and self.input[index + 1] == '[')
            {
                if (try self.wikiLink(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = next;
                    continue;
                }
            }

            if (byte == '[' and self.footnoteEnabled() and index + 2 < end and
                self.input[index + 1] == '^')
            {
                if (try self.parseFootnoteRef(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = index;
                    continue;
                }
            }

            if (byte == '[' or (byte == '!' and index + 1 < end and self.input[index + 1] == '[')) {
                try self.emitText(parent, text_start, index);
                const next = index + @as(usize, if (byte == '!') 2 else 1);
                const literal = try self.doc.text(self.input[index..next]);
                const node = try self.add(
                    parent,
                    .{ .text = literal },
                    index,
                    next,
                );
                try brackets.append(self.scratch, .{
                    .node = node,
                    .start = index,
                    .bottom = delimiters.items.len,
                    .image = byte == '!',
                });
                index = next;
                text_start = index;
                continue;
            }
            if (byte == ']' and brackets.items.len != 0) {
                const open = brackets.pop().?;
                if (open.image or last_link == null or last_link.? < open.start) {
                    if (try self.linkTarget(open, index, end)) |target| {
                        try self.emitText(parent, text_start, index);
                        try self.processDelimiters(delimiters.items[open.bottom..]);
                        delimiters.items.len = open.bottom;
                        const link = target.stable orelse try self.stableLink(.{
                            .destination = target.destination,
                            .title = target.title,
                        });
                        const node = self.doc.nodeMut(open.node);
                        node.data = if (open.image) .{ .image = link } else .{ .link = link };
                        if (node.span) |*span| span.end = self.base.? + target.next;
                        self.adoptUntil(open.node, .none);
                        if (!open.image) last_link = open.start;
                        index = target.next;
                        text_start = index;
                        continue;
                    }
                }
            }

            if (byte == '*' or byte == '_' or (byte == '=' and ext.highlight) or
                (byte == '^' and ext.superscript) or
                (byte == '~' and (ext.strikethrough or ext.subscript)))
            {
                const length = markerRun(self.input, index, end, byte);
                const flags = delimiterFlags(self.input, index, length, byte);
                const valid = switch (byte) {
                    '=' => length == 2,
                    '^' => length == 1,
                    '~' => length == 1 or (length == 2 and ext.strikethrough),
                    else => true,
                };
                if ((flags.can_open or flags.can_close) and valid) {
                    try self.emitText(parent, text_start, index);
                    const value = try self.doc.text(self.input[index..][0..length]);
                    const node = try self.add(
                        parent,
                        .{ .text = value },
                        index,
                        index + length,
                    );
                    try delimiters.append(self.scratch, .{
                        .node = node,
                        .marker = byte,
                        .length = length,
                        .flags = flags,
                    });
                    text_start = index + length;
                }
                index += length;
                continue;
            }

            if (byte == '$' and self.mathEnabled()) {
                if (try self.parseMath(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = index;
                    continue;
                }
            }

            // Bare URLs begin with http(s):// or www. Without an @ there is
            // no reason to try parsing every word as an address.
            if (autolink and (byte == 'h' or byte == 'w' or (has_email and isWordByte(byte))) and
                brackets.items.len == 0 and (index == 0 or !isWordByte(self.input[index - 1])))
            {
                if (try self.parseExtendedAutolink(parent, text_start, index, end)) |next| {
                    index = next;
                    text_start = index;
                    continue;
                }
            }

            if (byte == '\\' and index + 1 < end and self.input[index + 1] == '\n') {
                try self.emitText(parent, text_start, index);
                _ = try self.add(parent, .hard_break, index, index + 2);
                index += 2;
                text_start = index;
                continue;
            }

            index += 1;
        }

        try self.emitText(parent, text_start, end);
        try self.processDelimiters(delimiters.items);
    }

    fn emitText(self: *Parser, parent: ast.NodeId, start: usize, end: usize) !void {
        if (start >= end) return;

        const bytes = try decodeEscapesAndEntities(self.scratch, self.input[start..end]);
        try self.addText(parent, bytes, start, end);
    }

    fn parseCodeSpan(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        const marker_len = markerRun(self.input, start, end, 96);
        if (self.last_ticks) |positions| {
            if ((positions.get(marker_len) orelse 0) <= start) return null;
        }
        var index = start + marker_len;
        while (index < end) {
            if (self.input[index] != '`') {
                index += 1;
                continue;
            }
            var close_len: usize = 1;
            while (index + close_len < end and self.input[index + close_len] == '`') close_len += 1;
            if (close_len != marker_len) {
                index += close_len;
                continue;
            }

            var value = self.input[start + marker_len .. index];
            if (std.mem.findScalar(u8, value, '\n') != null) {
                const normalized = try self.scratch.dupe(u8, value);
                for (normalized) |*c| {
                    if (c.* == '\n') c.* = ' ';
                }
                value = normalized;
            }
            if (value.len >= 2 and value[0] == ' ' and value[value.len - 1] == ' ' and
                !allSpaces(value)) value = value[1 .. value.len - 1];
            const stable = try self.doc.text(value);
            try self.emitText(parent, text_start, start);
            _ = try self.add(
                parent,
                .{ .code_span = stable },
                start,
                index + marker_len,
            );
            return index + marker_len;
        }
        self.last_ticks = .empty;
        var cursor = start + marker_len;
        while (std.mem.indexOfScalarPos(u8, self.input[0..end], cursor, 96)) |tick| {
            const width = markerRun(self.input, tick, end, 96);
            try self.last_ticks.?.put(self.scratch, width, tick);
            cursor = tick + width;
        }
        return null;
    }

    fn wikiLink(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        var index = start + 2;
        var pipe: ?usize = null;
        while (index < end) : (index += 1) {
            switch (self.input[index]) {
                '\n', '\r', '[' => return null,
                '\\' => if (index + 1 < end and isAsciiPunctuation(self.input[index + 1])) {
                    index += 1;
                },
                '|' => if (pipe == null) {
                    pipe = index;
                },
                ']' => {
                    if (index + 1 == end or self.input[index + 1] != ']') return null;
                    const raw = std.mem.trim(u8, self.input[start + 2 .. pipe orelse index], " \t");
                    if (raw.len == 0) return null;
                    const target = try decodeEscapesAndEntities(self.scratch, raw);
                    const label = if (pipe) |sep|
                        try decodeEscapesAndEntities(self.scratch, self.input[sep + 1 .. index])
                    else
                        target;
                    try self.emitText(parent, text_start, start);
                    const data = ast.Data{ .wiki_link = try self.doc.text(target) };
                    const id = try self.add(parent, data, start, index + 2);
                    try self.addText(id, label, if (pipe) |sep| sep + 1 else start + 2, index);
                    return index + 2;
                },
                else => {},
            }
        }
        return null;
    }

    fn linkTarget(self: *Parser, open: Bracket, close: usize, end: usize) !?InlineDestination {
        var next = close + 1;
        if (next < end and self.input[next] == '(') {
            var cursor = next;
            const cap = @min(end, next +| self.scan_remaining.*);
            const target = try parseInlineDestination(self.scratch, self.input, &cursor, cap);
            if (target == null and cap < end and cursor >= cap) return error.LinkScanLimit;
            try self.doc.charge(cursor - next);
            self.scan_remaining.* -= cursor - next;
            if (target) |found| return found;
        }
        if (self.refs.by_label.count() == 0) return null;
        const start = open.start + @as(usize, if (open.image) 2 else 1);
        var label = self.input[start..close];
        if (next < end and self.input[next] == '[') {
            if (findDefinitionLabelEnd(self.input, next + 1, end)) |stop| {
                const explicit = self.input[next + 1 .. stop];
                if (explicit.len > 0) label = explicit;
                next = stop + 1;
            }
        }
        if (!validLabelLength(label)) return null;
        const def = try self.refs.lookup(label, self.scratch) orelse return null;
        // Definitions live in scratch. Promote their strings just once, not
        // once per reference to a possibly long URL or title.
        if (def.stable == null) {
            def.stable = try self.stableLink(.{
                .destination = def.destination,
                .title = def.title,
            });
        }
        return .{
            .destination = def.destination,
            .title = def.title,
            .stable = def.stable,
            .next = next,
        };
    }

    fn parseAngle(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        const angle = std.mem.findAny(u8, self.input[start + 1 .. end], "<> \t\n\r");
        const close: ?usize = if (angle) |offset| blk: {
            const pos = start + 1 + offset;
            break :blk if (self.input[pos] == '>') pos else null;
        } else null;
        if (close) |stop| {
            const inside = self.input[start + 1 .. stop];
            if (std.mem.indexOfAny(u8, inside, " \t\r\n<") == null) {
                if (isAutolinkScheme(inside) or isEmailAddress(inside)) {
                    const destination = if (isAutolinkScheme(inside)) inside else try prefixed(
                        self.scratch,
                        "mailto:",
                        inside,
                    );
                    try self.emitText(parent, text_start, start);
                    const node = try self.add(
                        parent,
                        .{ .link = .{ .destination = destination } },
                        start,
                        stop + 1,
                    );
                    try self.addText(node, inside, start + 1, stop);
                    return stop + 1;
                }
            }
        }
        const rest = self.input[start..end];
        const kind: ?usize = if (std.mem.startsWith(u8, rest, "<!--"))
            0
        else if (std.mem.startsWith(u8, rest, "<?"))
            1
        else if (std.mem.startsWith(u8, rest, "<![CDATA["))
            2
        else if (rest.len >= 3 and rest[1] == '!' and std.ascii.isAlphabetic(rest[2]))
            3
        else
            null;
        // A missing terminator stays missing for every suffix of this paragraph.
        // Short comments ending in a single '>' remain valid independently.
        const short = std.mem.startsWith(u8, rest, "<!-->") or
            std.mem.startsWith(u8, rest, "<!--->");
        if (kind) |k| {
            if (self.missing_closers[k] and !short) return null;
        }
        if (raw_html.inlineEnd(rest)) |length| {
            const stop = start + length;
            try self.emitText(parent, text_start, start);
            _ = try self.add(
                parent,
                .{ .html_inline = rest[0..length] },
                start,
                stop,
            );
            return stop;
        }
        if (kind) |k| self.missing_closers[k] = true;
        return null;
    }

    fn parseFootnoteRef(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        if (self.input[start] != '[' or start + 2 >= end or self.input[start + 1] != '^')
            return null;
        var index = start + 2;
        while (index < end and self.input[index] != ']') {
            if (self.input[index] == '\n' or self.input[index] == '[') return null;
            index += 1;
        }
        if (index >= end or index == start + 2) return null;
        const label = self.input[start + 2 .. index];
        const stable = try self.doc.text(label);
        try self.emitText(parent, text_start, start);
        _ = try self.add(
            parent,
            .{ .footnote_ref = stable },
            start,
            index + 1,
        );
        return index + 1;
    }

    // The opener is a fresh, childless wrapper. Its following siblings up to
    // the closer form a complete range, so their interior links stay valid.
    fn adoptUntil(self: *Parser, wrapper: ast.NodeId, stop: ast.NodeId) void {
        const node = self.doc.nodeMut(wrapper);
        const first = node.next;
        if (first == stop) return;
        std.debug.assert(node.first_child == .none and node.last_child == .none);
        const boundary = if (stop == .none)
            &self.doc.nodeMut(node.parent).last_child
        else
            &self.doc.nodeMut(stop).prev;
        const last = boundary.*;
        boundary.* = wrapper;
        node.next = stop;
        node.first_child = first;
        node.last_child = last;
        self.doc.nodeMut(first).prev = .none;
        self.doc.nodeMut(last).next = .none;
        var id = first;
        while (id != .none) {
            const child = self.doc.nodeMut(id);
            child.parent = wrapper;
            id = child.next;
        }
    }

    // The processed prefix doubles as the stack of possible openers. Once a
    // pair closes, interior unmatched delimiters cannot cross its boundary.
    fn processDelimiters(self: *Parser, runs: []Delimiter) !void {
        if (runs.len == 0) return;
        var count: usize = 0;
        var lower: [30]usize = @splat(0);
        for (runs) |close| {
            const closer = self.doc.node(close.node).data.text;
            var remaining = closer.len;
            const group: usize = switch (close.marker) {
                '*' => 0,
                '_' => 6,
                '~' => 12,
                '=' => 18,
                else => 24,
            };
            const slot = group + close.length % 3 + @as(usize, if (close.flags.can_open) 3 else 0);
            while (close.flags.can_close and remaining > 0) {
                var i = count;
                const open = while (i > lower[slot]) {
                    try self.doc.charge(1);
                    i -= 1;
                    const candidate = runs[i];
                    if (candidate.marker != close.marker) continue;
                    if (close.marker != '*' and close.marker != '_') {
                        if (candidate.length != close.length) continue;
                    } else if ((candidate.flags.can_close or close.flags.can_open) and
                        (candidate.length + close.length) % 3 == 0 and
                        close.length % 3 != 0) continue;
                    break candidate;
                } else {
                    lower[slot] = count;
                    break;
                };
                const opening = self.doc.node(open.node).data.text;
                const use: usize = if (opening.len >= 2 and remaining >= 2) 2 else 1;
                const kind: ast.Data = switch (close.marker) {
                    '~' => if (use == 1 and self.doc.options.extensions.subscript)
                        .subscript
                    else
                        .strikethrough,
                    '^' => .superscript,
                    '=' => .highlight,
                    else => if (use == 2) .strong else .emphasis,
                };
                // A fully consumed opener is already in precisely the right
                // position for the wrapper. Only split a run if part remains.
                count = i;
                const open_span = self.doc.node(open.node).span;
                const close_span = self.doc.node(close.node).span;
                const enclosed: ?ast.Span = if (open_span != null and close_span != null) .{
                    .start = open_span.?.end - use,
                    .end = close_span.?.start + closer.len - remaining + use,
                } else null;
                if (opening.len == use) {
                    const wrapper = self.doc.nodeMut(open.node);
                    wrapper.data = kind;
                    wrapper.span = enclosed;
                    self.adoptUntil(open.node, close.node);
                } else {
                    self.doc.nodeMut(open.node).data.text = opening[0 .. opening.len - use];
                    if (self.doc.nodeMut(open.node).span) |*s| s.end -= use;
                    const wrapper = try self.doc.create(kind);
                    self.doc.nodeMut(wrapper).span = enclosed;
                    try self.doc.insertAfter(open.node, wrapper);
                    self.adoptUntil(wrapper, close.node);
                    count += 1;
                }
                remaining -= use;
                for (&lower) |*limit| limit.* = @min(limit.*, count);
            }
            if (remaining == 0) {
                self.doc.detach(close.node);
                // This parser-private ID has no users after its run closes.
                // Never move other nodes or recycle IDs exposed by Document.
                if (close.node.index() == self.doc.nodes.items.len) _ = self.doc.nodes.pop();
            } else {
                self.doc.nodeMut(close.node).data.text = closer[closer.len - remaining ..];
                if (self.doc.nodeMut(close.node).span) |*s| s.start += closer.len - remaining;
                if (close.flags.can_open) {
                    runs[count] = close;
                    count += 1;
                }
            }
        }
    }

    fn parseMath(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        var marker_len: usize = 1;
        if (start + 1 < end and self.input[start + 1] == '$') marker_len = 2;
        var index = start + marker_len;
        while (index < end) {
            if (self.scan_remaining.* == 0) return error.LinkScanLimit;
            self.scan_remaining.* -= 1;
            if (self.input[index] == '\\') {
                index += @min(@as(usize, 2), end - index);
                continue;
            }
            if (self.input[index] == '$') {
                const close_len: usize = if (marker_len == 2 and index + 1 < end and
                    self.input[index + 1] == '$') 2 else 1;
                if (close_len == marker_len) {
                    const stable = try self.doc.text(self.input[start + marker_len .. index]);
                    try self.emitText(parent, text_start, start);
                    _ = try self.add(
                        parent,
                        if (marker_len == 2) .{ .math_block = stable } else .{ .math = stable },
                        start,
                        index + marker_len,
                    );
                    return index + marker_len;
                }
            }
            index += 1;
        }
        return null;
    }

    fn parseExtendedAutolink(
        self: *Parser,
        parent: ast.NodeId,
        text_start: usize,
        start: usize,
        end: usize,
    ) !?usize {
        const rest = self.input[start..end];
        const kind: enum { url, email } = if (std.mem.startsWith(u8, rest, "http://") or
            std.mem.startsWith(u8, rest, "https://") or
            std.mem.startsWith(u8, rest, "www.")) .url else .email;
        const xmpp = std.mem.startsWith(u8, rest, "xmpp:");
        const mailto = std.mem.startsWith(u8, rest, "mailto:");
        const prefix: usize = if (xmpp) 5 else if (mailto) 7 else 0;
        var finish = start + prefix;
        if (kind == .email) {
            if (start > 0 and std.mem.findScalar(u8, ".+-", self.input[start - 1]) != null)
                return null;
            while (finish < end and (isWordByte(self.input[finish]) or
                std.mem.findScalar(u8, ".+-", self.input[finish]) != null)) finish += 1;
            if (finish == end or self.input[finish] != '@') return null;
            finish += 1;
            const domain = finish;
            while (finish < end and (std.ascii.isAlphanumeric(self.input[finish]) or
                self.input[finish] == '.' or self.input[finish] == '-')) finish += 1;
            if (finish < end and self.input[finish] == '_') return null;
            while (finish > domain and self.input[finish - 1] == '.') finish -= 1;
            if (std.mem.findScalar(u8, self.input[domain..finish], '.') == null) return null;
            if (!isEmailAddress(self.input[start + prefix .. finish])) return null;
            if (xmpp and finish < end and self.input[finish] == '/') {
                finish += 1;
                while (finish < end and (isWordByte(self.input[finish]) or
                    std.mem.findScalar(u8, ".-@", self.input[finish]) != null)) finish += 1;
            }
        } else {
            var opens: usize = 0;
            var closes: usize = 0;
            while (finish < end and !isAutolinkStop(self.input[finish])) : (finish += 1) {
                if (self.input[finish] == '(') opens += 1;
                if (self.input[finish] == ')') closes += 1;
            }
            while (finish > start) {
                const last = self.input[finish - 1];
                if (last == ';') {
                    var amp = finish - 1;
                    while (amp > start and std.ascii.isAlphabetic(self.input[amp - 1])) amp -= 1;
                    if (amp > start and amp < finish - 1 and self.input[amp - 1] == '&') {
                        finish = amp - 1;
                        continue;
                    }
                }
                if (last == ')' and closes > opens) {
                    closes -= 1;
                } else if (!isTrailingUrlPunctuation(last)) break;
                finish -= 1;
            }
        }
        const value = self.input[start..finish];
        if (kind == .email) {
            const destination = if (prefix == 0) try prefixed(
                self.scratch,
                "mailto:",
                value,
            ) else value;
            try self.emitText(parent, text_start, start);
            const node = try self.add(
                parent,
                .{ .link = .{ .destination = destination } },
                start,
                finish,
            );
            try self.addText(node, value, start, finish);
        } else {
            if (std.mem.indexOf(u8, value, ".") == null) return null;
            const destination = if (std.mem.startsWith(u8, value, "www."))
                try prefixed(self.scratch, "http://", value)
            else
                try decodeEscapesAndEntities(self.scratch, value);
            try self.emitText(parent, text_start, start);
            const node = try self.add(
                parent,
                .{ .link = .{ .destination = destination } },
                start,
                finish,
            );
            try self.addText(node, value, start, finish);
        }
        return finish;
    }

    fn add(
        self: *Parser,
        parent: ast.NodeId,
        data: ast.Data,
        start: usize,
        end: usize,
    ) !ast.NodeId {
        // Promote decoded links and paragraph text before scratch expires.
        const stable: ast.Data = switch (data) {
            .link => |link| .{ .link = try self.stableLink(link) },
            .image => |link| .{ .image = try self.stableLink(link) },
            .html_inline => |html| .{ .html_inline = try self.doc.text(html) },
            else => data,
        };
        const span: ?ast.Span = if (self.base) |base| .{
            .start = base + start,
            .end = base + end,
        } else null;
        return ast.addSpanned(self.doc, parent, stable, span);
    }

    fn stableLink(self: *Parser, link: ast.Link) !ast.Link {
        return .{
            .destination = try self.doc.text(link.destination),
            .title = if (link.title) |title| try self.doc.text(title) else null,
        };
    }
    fn addText(
        self: *Parser,
        parent: ast.NodeId,
        bytes: []const u8,
        start: usize,
        end: usize,
    ) !void {
        if (bytes.len == 0) return;
        const stable = try self.doc.text(bytes);
        _ = try self.add(
            parent,
            .{ .text = stable },
            start,
            end,
        );
    }

    fn footnoteEnabled(self: *const Parser) bool {
        return self.doc.options.extensions.footnote;
    }

    fn mathEnabled(self: *const Parser) bool {
        return self.doc.options.extensions.math;
    }

    fn autolinkEnabled(self: *const Parser) bool {
        return self.doc.options.extensions.autolink;
    }
};

const DelimiterFlags = struct {
    can_open: bool,
    can_close: bool,
};

const Bracket = struct {
    node: ast.NodeId,
    start: usize,
    bottom: usize,
    image: bool,
};

const Delimiter = struct {
    node: ast.NodeId,
    length: usize,
    marker: u8,
    flags: DelimiterFlags,
};

fn markerRun(input: []const u8, start: usize, end: usize, marker: u8) usize {
    var length: usize = 0;
    while (start + length < end and input[start + length] == marker) length += 1;
    return length;
}

fn delimiterFlags(input: []const u8, start: usize, length: usize, marker: u8) DelimiterFlags {
    const before = previousCodepoint(input, start);
    const after = nextCodepoint(input, start + length);
    const before_space = before == null or isUnicodeWhitespace(before.?.codepoint);
    const after_space = after == null or isUnicodeWhitespace(after.?.codepoint);
    const before_punctuation = before != null and isUnicodePunctuation(before.?.codepoint);
    const after_punctuation = after != null and isUnicodePunctuation(after.?.codepoint);
    const left_flanking = !after_space and (!after_punctuation or before_space or
        before_punctuation);
    const right_flanking = !before_space and (!before_punctuation or after_space or
        after_punctuation);
    if (marker == '_') {
        return .{
            .can_open = left_flanking and (!right_flanking or before_punctuation),
            .can_close = right_flanking and (!left_flanking or after_punctuation),
        };
    }
    return .{ .can_open = left_flanking, .can_close = right_flanking };
}

fn hardBreakStart(input: []const u8, start: usize, newline: usize) ?usize {
    var index = newline;
    var spaces: usize = 0;
    while (index > start and input[index - 1] == ' ') {
        index -= 1;
        spaces += 1;
    }
    if (spaces >= 2) return index;
    return null;
}

fn isAutolinkScheme(input: []const u8) bool {
    if (input.len < 3 or !isAsciiAlpha(input[0])) return false;
    var index: usize = 1;
    while (index < input.len and (isAsciiAlpha(input[index]) or std.ascii.isDigit(input[index]) or
        input[index] == '+' or input[index] == '-' or input[index] == '.')) index += 1;
    return index >= 2 and index <= 32 and index < input.len and input[index] == ':';
}

fn isEmailAddress(input: []const u8) bool {
    const at = std.mem.lastIndexOfScalar(u8, input, '@') orelse return false;
    if (at == 0 or at + 1 >= input.len) return false;
    for (input[0..at]) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == 96) continue;
        if (std.mem.findScalar(u8, ".!#$%&'*+/=?^_{|}~-", byte) == null)
            return false;
    }
    var parts = std.mem.splitScalar(u8, input[at + 1 ..], '.');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 63 or part[0] == '-' or part[part.len - 1] == '-')
            return false;
        for (part) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

fn prefixed(scratch: std.mem.Allocator, prefix: []const u8, value: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(scratch, prefix);
    try output.appendSlice(scratch, value);
    return output.items;
}

pub fn sourceOffset(source: []const u8, input: []const u8) ?usize {
    const offset = @intFromPtr(input.ptr) -% @intFromPtr(source.ptr);
    if (offset > source.len or input.len > source.len - offset) return null;
    return offset;
}

fn allSpaces(input: []const u8) bool {
    for (input) |byte| if (byte != ' ') return false;
    return true;
}

fn isAsciiAlpha(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z');
}

fn isWordByte(byte: u8) bool {
    return isAsciiAlpha(byte) or std.ascii.isDigit(byte) or byte == '_';
}

fn isAutolinkStop(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '<' or byte == '>' or byte == '"';
}

fn isTrailingUrlPunctuation(byte: u8) bool {
    return byte == '.' or byte == ',' or byte == ':' or byte == ';' or byte == '!' or
        byte == '?' or byte == '\'';
}

test "prose scan preserves escapes, entities, autolinks and input spans" {
    const testing = std.testing;
    const word_bytes = "Plain text 中文 ";
    const prefix = comptime blk: {
        var bytes: [word_bytes.len * 200]u8 = undefined;
        for (0..200) |i| @memcpy(bytes[i * word_bytes.len ..][0..word_bytes.len], word_bytes);
        break :blk bytes;
    };
    const source = prefix ++ "\\*\\* &amp;&#65; \\&amp; www.example.com";

    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var doc = ast.Document.init(testing.allocator, source, .gfm);
    defer doc.deinit();
    const paragraph = try doc.add(.root, .paragraph);
    var remaining = doc.options.limits.max_link_scan_bytes;
    var stacks: Stacks = .{};

    try parse(
        &doc,
        scratch.allocator(),
        paragraph,
        source,
        &.{},
        &remaining,
        &stacks,
        null,
    );
    const leading = doc.node(doc.node(paragraph).first_child);

    try testing.expectEqualStrings(prefix ++ "** &A &amp; ", leading.data.text);
    try testing.expectEqualStrings("www.example.com", source[leading.span.?.end..]);
    const link = doc.node(leading.next).data.link;

    try testing.expectEqualStrings("http://www.example.com", link.destination);
}
