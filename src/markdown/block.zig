//! Block recognition and container traversal over normalized line views.

const links = @import("links.zig");
const cells_parser = @import("cells.zig");
const std = @import("std");
const raw_html = @import("raw_html.zig");
const ast = @import("../ast/document.zig");
const inl = @import("inline.zig");

/// Use an arena for scratch. Deferred inlines borrow line views, normalized
/// text and reference definitions until the final pass. Only original byte
/// offsets and document-lifetime payloads may survive it.
pub fn parse(doc: *ast.Document, scratch: std.mem.Allocator) !void {
    if (doc.source.len > doc.options.limits.max_input_bytes) return error.InputLimit;

    try doc.charge(doc.source.len);
    const views = try splitLines(doc.source, scratch);

    var state: BlockState = .{ .scan_remaining = doc.options.limits.max_link_scan_bytes };
    var first: usize = 0;
    if (doc.options.extensions.front_matter and views.len > 1 and
        std.mem.eql(u8, views[0].text, "---"))
    {
        for (views[1..], 1..) |view, i| {
            if (!std.mem.eql(u8, view.text, "---") and !std.mem.eql(u8, view.text, "...")) continue;
            const raw = try joinViews(scratch, views[0 .. i + 1]);
            const data = ast.Data{ .front_matter = try doc.text(raw) };
            _ = try ast.addSpanned(
                doc,
                .root,
                data,
                .{ .start = 0, .end = view.orig_end },
            );
            first = i + 1;
            break;
        }
    }
    try parseViews(doc, scratch, .root, views[first..], &state, 0);

    for (state.inlines.items) |pending| {
        try inl.parse(
            doc,
            scratch,
            pending.node,
            pending.input,
            &state.refs,
            &state.scan_remaining,
            &state.stacks,
            pending.origin,
        );
    }
}

const hooks = @import("../hooks.zig");
const View = hooks.Line;

const ListMarker = struct {
    ordered: bool,
    start: u32,
    delimiter: u8,
    excess: usize,
    content_indent: usize,
    content: []const u8,
};

fn splitLines(source: []const u8, allocator: std.mem.Allocator) ![]View {
    var views: std.ArrayList(View) = .empty;
    // Reserve exactly once for large LF-only inputs and avoid scanning lines
    // for CR and NUL separately when neither occurs anywhere in the source.
    const large = source.len >= 4096;
    const lf_only = large and std.mem.findScalar(u8, source, '\r') == null;
    const check_nul = !large or std.mem.findScalar(u8, source, 0) != null;
    if (large) {
        const lines = std.mem.countScalar(u8, source, '\n') +
            @as(usize, @intFromBool(source[source.len - 1] != '\n'));
        try views.ensureTotalCapacityPrecise(allocator, lines);
    }
    var pos: usize = 0;
    while (pos < source.len) {
        const start = pos;
        if (lf_only) {
            pos = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        } else {
            while (pos < source.len and source[pos] != '\r' and source[pos] != '\n') pos += 1;
        }
        var line = source[start..pos];
        if (check_nul and std.mem.findScalar(u8, line, 0) != null) {
            line = try std.mem.replaceOwned(u8, allocator, line, "\x00", "\xef\xbf\xbd");
        }
        try views.append(allocator, .{ .text = line, .orig_start = start, .orig_end = pos });
        if (pos == source.len) break;
        if (source[pos] == '\r' and pos + 1 < source.len and source[pos + 1] == '\n') pos += 1;
        pos += 1;
    }
    return views.items;
}

const BlockState = struct {
    padded_cells: usize = 0,
    refs: links.References = .{},
    inlines: std.ArrayList(PendingInline) = .empty,
    // Rows only borrow this slice until their cells have been queued. The
    // deferred inline inputs point into the text, never into this array.
    cells: std.ArrayList([]const u8) = .empty,
    stacks: inl.Stacks = .{},
    spare_lines: std.ArrayList(View) = .empty,
    scan_remaining: usize,

    // Nested containers still borrow their parent's views. Lend the buffer to
    // one active container at a time and keep the largest one for its siblings.
    fn takeLines(self: *BlockState) std.ArrayList(View) {
        const lines = self.spare_lines;
        self.spare_lines = .empty;
        return lines;
    }

    fn releaseLines(self: *BlockState, lines: std.ArrayList(View)) void {
        if (lines.capacity <= self.spare_lines.capacity) return;
        self.spare_lines = lines;
        self.spare_lines.clearRetainingCapacity();
    }

    const PendingInline = struct {
        node: ast.NodeId,
        input: []const u8,
        origin: ?inl.Origin,
    };

    fn parseInline(
        self: *BlockState,
        doc: *ast.Document,
        scratch: std.mem.Allocator,
        node: ast.NodeId,
        input: []const u8,
    ) !void {
        try self.parseMapped(
            doc,
            scratch,
            node,
            input,
            null,
        );
    }

    fn parseMapped(
        self: *BlockState,
        doc: *ast.Document,
        scratch: std.mem.Allocator,
        node: ast.NodeId,
        input: []const u8,
        origin: ?inl.Origin,
    ) !void {
        // Bracket references and abbreviation definitions can follow uses.
        // Keep common text and table cells out of the deferred queue.
        if (input.len == 0) return;
        if (origin == null and !doc.options.extensions.abbreviations and
            !doc.options.extensions.emoji and
            !hooks.hasInline(doc.options) and inl.isPlainText(input))
        {
            return inl.addPlainText(doc, node, input);
        }
        if (!doc.options.extensions.abbreviations and std.mem.findScalar(u8, input, '[') == null) {
            return inl.parse(
                doc,
                scratch,
                node,
                input,
                &self.refs,
                &self.scan_remaining,
                &self.stacks,
                origin,
            );
        }
        try self.inlines.append(scratch, .{ .node = node, .input = input, .origin = origin });
    }
};

fn parseViews(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    state: *BlockState,
    depth: usize,
) anyerror!void {
    if (depth > @min(ast.depth_ceiling, doc.options.limits.max_depth)) return error.DepthLimit;

    try doc.charge(views.len);
    var index: usize = 0;
    while (index < views.len) {
        try doc.options.limits.check();
        const text = views[index].text;
        if (isBlank(text)) {
            index += 1;
            continue;
        }

        if (index > 0 and isBlank(views[index - 1].text) and
            doc.node(parent).data == .list_item and doc.node(parent).first_child != .none)
        {
            const list = doc.node(parent).parent;
            doc.nodeMut(list).data.list.tight = false;
        }
        if (try hooks.blockMatch(doc, views[index..])) |match| {
            const end = index + match.consumed;
            _ = try ast.addSpanned(doc, parent, try hooks.stable(doc, match.data), .{
                .start = views[index].orig_start,
                .end = views[end - 1].orig_end,
            });
            index = end;
            continue;
        }
        if (doc.options.extensions.containers) {
            if (containerName(text)) |name| {
                if (try containerEnd(doc, views, index, state)) |end| {
                    const id = try doc.add(parent, .{ .container = try doc.text(name) });
                    setSpan(doc, id, views[index].orig_start, views[end].orig_end);
                    try parseViews(doc, scratch, id, views[index + 1 .. end], state, depth + 1);
                    index = end + 1;
                    continue;
                }
            }
        }
        if (doc.options.extensions.abbreviations and std.mem.startsWith(u8, text, "*[")) {
            if (std.mem.find(u8, text, "]:")) |end| {
                const key = text[2..end];
                const title = std.mem.trim(u8, text[end + 2 ..], " \t");
                if (inl.validAbbreviation(key) and title.len > 0) {
                    const name = try doc.text(key);
                    const value = try doc.text(title);
                    try state.refs.abbreviations.put(scratch, name, value);
                    _ = try ast.addSpanned(
                        doc,
                        parent,
                        .{ .abbreviation_definition = .{ .name = name, .title = value } },
                        .{ .start = views[index].orig_start, .end = views[index].orig_end },
                    );
                    index += 1;
                    continue;
                }
            }
        }
        if (isFootnoteDefinition(text) and doc.options.extensions.footnote) {
            index = try parseFootnote(doc, scratch, parent, views, index, state, depth);
            continue;
        }
        if (doc.options.extensions.math and isMathFence(text)) {
            index = try parseMathBlock(doc, scratch, parent, views, index);
            continue;
        }
        if (isBlockQuote(text)) {
            index = try parseBlockQuote(doc, scratch, parent, views, index, state, depth);
            continue;
        }
        if (isThematicBreak(text)) {
            const node = try doc.add(parent, .thematic_break);
            setSpan(doc, node, views[index].orig_start, views[index].orig_end);
            index += 1;
            continue;
        }
        if (parseListMarker(text) != null) {
            index = try parseList(doc, scratch, parent, views, index, state, depth);
            continue;
        }
        if (isFenceStart(text)) {
            index = try parseFence(doc, scratch, parent, views, index);
            continue;
        }
        if (isIndented(text)) {
            index = try parseIndentedCode(doc, scratch, parent, views, index);
            continue;
        }
        if (parseAtxHeading(text)) |heading| {
            const node = try doc.add(parent, .{ .heading = heading.level });
            setSpan(doc, node, views[index].orig_start, views[index].orig_end);
            const content = try headingContent(doc, scratch, node, heading.content);
            try state.parseInline(doc, scratch, node, content);
            index += 1;
            continue;
        }
        // Retained HTML may include blank lines and Markdown punctuation.
        // Only an entire top-level element can bypass ordinary block parsing.
        if (parent == .root and doc.options.retain_html and text[0] == '<') {
            const start = views[index].orig_start;
            const source = doc.source[start..views[views.len - 1].orig_end];
            const before = state.scan_remaining;
            const paired = try @import("../html/scanner.zig").pairedEnd(
                doc.allocator,
                source,
                &state.scan_remaining,
                @min(ast.depth_ceiling, doc.options.limits.max_depth),
            );
            try doc.charge(before - state.scan_remaining);
            if (paired) |len| {
                var last = index;
                while (views[last].orig_end < start + len) last += 1;
                const end = views[last].orig_end;
                if (isBlank(doc.source[start + len .. end])) {
                    _ = try ast.addSpanned(
                        doc,
                        parent,
                        .{ .html_block = doc.source[start..end] },
                        .{ .start = start, .end = end },
                    );
                    index = last + 1;
                    continue;
                }
            }
        }
        if (htmlBlockStart(text) != null) {
            index = try parseHtmlBlock(doc, scratch, parent, views, index);
            continue;
        }
        if (doc.options.extensions.table and index + 1 < views.len) {
            if (try parseTable(doc, scratch, parent, views, index, state)) |next| {
                index = next;
                continue;
            }
        }
        if (doc.options.extensions.definition_lists and index + 1 < views.len and
            definition(views[index + 1].text) != null)
        {
            index = try parseDefinitions(doc, scratch, parent, views, index, state, depth);
            continue;
        }
        index = try parseParagraph(doc, scratch, parent, views, index, state);
    }
}

fn containerName(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, ":::")) return null;
    const name = std.mem.trim(u8, text[3..], " \t");
    return if (validContainerName(name)) name else null;
}

fn validContainerName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return name.len != 0;
}

// Bound speculative lookahead even when a document has many unclosed openers.
fn containerEnd(doc: *ast.Document, views: []const View, start: usize, state: *BlockState) !?usize {
    var nesting: usize = 1;
    var code: ?Fence = null;
    for (views[start + 1 ..], start + 1..) |view, i| {
        const text = view.text;
        if (text.len + 1 > state.scan_remaining) return error.LinkScanLimit;
        try doc.charge(text.len + 1);
        state.scan_remaining -= text.len + 1;
        if (code) |fence| {
            if (isFenceClose(text, fence.char, fence.length)) code = null;
        } else if (fenceInfo(text)) |opening| {
            code = opening;
        } else if (containerName(text) != null) {
            nesting += 1;
        } else if (std.mem.eql(u8, std.mem.trimEnd(u8, text, " \t"), ":::")) {
            nesting -= 1;
            if (nesting == 0) return i;
        }
    }
    return null;
}

fn definition(line: []const u8) ?[]const u8 {
    if (line.len < 3 or line[0] != ':' or (line[1] != ' ' and line[1] != '\t')) return null;
    const body = std.mem.trim(u8, line[2..], " \t");
    return if (body.len == 0) null else body;
}

fn parseDefinitions(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
    depth: usize,
) !usize {
    const list = try doc.add(parent, .definition_list);
    var i = start;
    while (i + 1 < views.len and !isBlank(views[i].text) and
        definition(views[i + 1].text) != null)
    {
        const term = try doc.add(list, .term);
        setSpan(doc, term, views[i].orig_start, views[i].orig_end);
        try state.parseInline(doc, scratch, term, std.mem.trim(u8, views[i].text, " \t"));
        i += 1;
        while (i < views.len) {
            const body = definition(views[i].text) orelse break;
            const begin = i;
            i += 1;
            while (i < views.len and (isBlank(views[i].text) or
                leadingColumns(views[i].text) >= 2)) i += 1;
            while (i > begin + 1 and isBlank(views[i - 1].text)) i -= 1;
            const entry = try doc.add(list, .definition);
            setSpan(doc, entry, views[begin].orig_start, views[i - 1].orig_end);
            if (i == begin + 1 and !interruptsParagraph(body, doc.options.extensions.math)) {
                try state.parseInline(doc, scratch, entry, body);
            } else {
                var inner = state.takeLines();
                defer state.releaseLines(inner);
                for (views[begin..i], 0..) |v, j| {
                    var view = v;
                    view.text = if (j == 0) body else stripColumns(view.text, 2);
                    try inner.append(scratch, view);
                }
                try parseViews(doc, scratch, entry, inner.items, state, depth + 2);
            }
        }
    }
    setSpan(doc, list, views[start].orig_start, views[i - 1].orig_end);
    return i;
}

fn paragraphOrigin(
    doc: *const ast.Document,
    scratch: std.mem.Allocator,
    views: []const View,
    joined: []const u8,
    content: []const u8,
) !?inl.Origin {
    const offset = inl.sourceOffset(joined, content) orelse return null;
    const lines = try scratch.alloc(inl.Origin.Line, views.len);
    var at: usize = 0;
    for (views, lines) |view, *line| {
        const text = std.mem.trimStart(u8, view.text, " \t");
        const original = inl.sourceOffset(doc.source, text) orelse return null;
        line.* = .{ .local = at, .original = original };
        at += text.len + 1;
    }
    return .{ .lines = lines, .offset = offset };
}

fn parseParagraph(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
) !usize {
    var end = start + 1;
    var setext: ?u8 = null;
    while (end < views.len and !isBlank(views[end].text)) : (end += 1) {
        if (views[end].lazy) continue;
        const line = views[end].text;
        if (parseSetext(line)) |level| {
            setext = level;
            break;
        }
        if (interruptsParagraph(line, doc.options.extensions.math)) break;
    }

    const input = if (end == start + 1) std.mem.trimStart(
        u8,
        views[start].text,
        " \t",
    ) else input: {
        var buffer: std.ArrayList(u8) = .empty;
        for (views[start..end], 0..) |view, i| {
            if (i != 0) try buffer.append(scratch, '\n');
            try buffer.appendSlice(scratch, std.mem.trimStart(u8, view.text, " \t"));
        }
        break :input buffer.items;
    };
    const consumed = try links.definitions(&state.refs, scratch, input);
    const remaining = std.mem.trim(u8, input[consumed..], " \t\n");
    if (remaining.len == 0) return end;

    const node = try doc.add(parent, if (setext) |level| .{ .heading = level } else .paragraph);
    const last = if (setext != null) end else end - 1;
    setSpan(doc, node, views[start].orig_start, views[last].orig_end);
    const content = if (setext != null)
        try headingContent(doc, scratch, node, remaining)
    else
        remaining;
    const origin = if (end > start + 1) try paragraphOrigin(
        doc,
        scratch,
        views[start..end],
        input,
        content,
    ) else null;
    try state.parseMapped(doc, scratch, node, content, origin);
    return last + 1;
}

fn parseBlockQuote(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
    depth: usize,
) !usize {
    var inner = state.takeLines();
    defer state.releaseLines(inner);
    var end = start;
    while (end < views.len) : (end += 1) {
        var view = views[end];
        if (isBlockQuote(view.text)) {
            const column = leadingColumns(view.text) + 1;
            const tail = view.text[column..];
            view.text = try reindent(scratch, tail, padding(tail, column) -| 1);
        } else {
            if (isBlank(view.text) or interruptsParagraph(view.text, false)) break;
            if (!canContinue(inner.items[inner.items.len - 1].text)) break;
            view.lazy = true;
        }
        try inner.append(scratch, view);
    }
    var kind: ast.Data = .block_quote;
    var first: usize = 0;
    if (doc.options.extensions.containers) {
        const line = inner.items[0].text;
        if (std.mem.startsWith(u8, line, "[!")) {
            if (std.mem.findScalar(u8, line, ']')) |close| {
                const name = line[2..close];
                const tail = line[close + 1 ..];
                if (validContainerName(name) and (tail.len == 0 or
                    std.ascii.isWhitespace(tail[0])))
                {
                    const lower = try std.ascii.allocLowerString(doc.pool.allocator(), name);
                    const title = std.mem.trim(u8, tail, " \t");
                    kind = if (title.len == 0) .{ .container = lower } else .{ .alert = .{
                        .name = lower,
                        .title = try doc.text(title),
                    } };
                    first = 1;
                }
            }
        }
    }
    const node = try doc.add(parent, kind);
    setSpan(doc, node, views[start].orig_start, views[end - 1].orig_end);
    try parseViews(doc, scratch, node, inner.items[first..], state, depth + 1);
    return end;
}

fn parseList(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
    depth: usize,
) !usize {
    const first_marker = parseListMarker(views[start].text).?;
    const list = try doc.add(parent, .{ .list = .{
        .ordered = first_marker.ordered,
        .start = first_marker.start,
        .tight = true,
    } });
    var index = start;
    var had_blank = false;
    var item_lines = state.takeLines();
    defer state.releaseLines(item_lines);
    while (index < views.len) {
        const marker = parseListMarker(views[index].text) orelse break;
        if (marker.delimiter != first_marker.delimiter or isThematicBreak(views[index].text)) break;
        if (index > start and isBlank(views[index - 1].text)) had_blank = true;

        const item_start = index;
        item_lines.clearRetainingCapacity();
        try item_lines.append(scratch, .{
            .text = try reindent(scratch, marker.content, marker.excess),
            .orig_start = views[index].orig_start,
            .orig_end = views[index].orig_end,
        });
        index += 1;
        while (index < views.len) : (index += 1) {
            var line = views[index];
            const indent = leadingColumns(line.text);
            if (!isBlank(line.text)) {
                const prev = item_lines.items[item_lines.items.len - 1].text;
                if (marker.content.len == 0 and item_lines.items.len > 1 and
                    isBlank(item_lines.items[1].text)) break;
                if (indent < marker.content_indent) {
                    if (parseListMarker(line.text) != null or
                        interruptsParagraph(line.text, false) or
                        !canContinue(prev)) break;
                    line.lazy = true;
                    line.text = std.mem.trimStart(u8, line.text, " \t");
                } else {
                    line.text = try reindent(scratch, line.text, indent - marker.content_indent);
                }
            }
            try item_lines.append(scratch, line);
        }
        // Leave trailing blank lines for the enclosing container.
        while (item_lines.items.len > 1 and
            isBlank(item_lines.items[item_lines.items.len - 1].text))
        {
            _ = item_lines.pop();
        }
        var value: ?i32 = null;
        if (marker.ordered and doc.options.extensions.attributes) {
            const line = item_lines.items[0].text;
            if (std.mem.startsWith(u8, line, "{value=")) {
                if (std.mem.findScalar(u8, line, '}')) |end| {
                    if (end + 1 == line.len or line[end + 1] == ' ') {
                        value = std.fmt.parseInt(i32, line[7..end], 10) catch null;
                        if (value != null)
                            item_lines.items[0].text = std.mem.trimStart(u8, line[end + 1 ..], " ");
                    }
                }
            }
        }
        var checked: ?bool = null;
        if (doc.options.extensions.task_list) {
            if (taskMarker(item_lines.items[0].text)) |task| {
                checked = task.checked;
                item_lines.items[0].text = task.rest;
            }
        }
        const item = try doc.add(list, .{ .list_item = .{ .checked = checked, .value = value } });
        setSpan(doc, item, views[item_start].orig_start, views[index - 1].orig_end);
        try parseViews(doc, scratch, item, item_lines.items, state, depth + 1);
    }
    while (index > start + 1 and isBlank(views[index - 1].text)) index -= 1;
    if (had_blank) doc.nodeMut(list).data.list.tight = false;
    setSpan(doc, list, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn parseFence(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
) !usize {
    const opening = fenceInfo(views[start].text).?;
    var index = start + 1;
    var literal = std.ArrayList(u8).empty;
    const indent = leadingColumns(views[start].text);
    while (index < views.len) {
        const line = views[index].text;
        if (isFenceClose(line, opening.char, opening.length)) {
            index += 1;
            break;
        }
        try literal.appendSlice(scratch, stripColumns(line, indent));
        try literal.append(scratch, '\n');
        index += 1;
    }
    const node = try doc.add(parent, .{ .code_block = .{
        .info = try doc.text(try links.decodeEscapesAndEntities(
            scratch,
            std.mem.trim(u8, opening.info, " \t"),
        )),
        .literal = try doc.text(literal.items),
    } });
    setSpan(doc, node, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn parseIndentedCode(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
) !usize {
    var index = start;
    var literal = std.ArrayList(u8).empty;
    while (index < views.len) {
        if (isBlank(views[index].text)) {
            var next = index + 1;
            while (next < views.len and isBlank(views[next].text)) next += 1;
            if (next == views.len or !isIndented(views[next].text)) break;
            while (index < next) : (index += 1) {
                try literal.append(scratch, '\n');
                try literal.appendSlice(scratch, stripColumns(views[index].text, 4));
            }
        }
        if (!isIndented(views[index].text)) break;
        if (literal.items.len != 0) try literal.append(scratch, '\n');
        try literal.appendSlice(scratch, stripColumns(views[index].text, 4));
        index += 1;
    }
    try literal.append(scratch, '\n');
    const node = try doc.add(parent, .{ .code_block = .{
        .literal = try doc.text(literal.items),
    } });
    setSpan(doc, node, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn parseHtmlBlock(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
) !usize {
    const ending = htmlBlockStart(views[start].text).?;
    var index = start;
    while (index < views.len) {
        const line = views[index].text;
        if ((ending == .blank or ending == .blank_without_interrupting) and isBlank(line)) break;
        index += 1;
        if (ending.closes(line)) break;
    }
    const raw = try joinViews(scratch, views[start..index]);
    const node = try doc.add(parent, .{ .html_block = try doc.text(raw) });
    setSpan(doc, node, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn parseFootnote(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
    depth: usize,
) !usize {
    const parsed = parseFootnoteMarker(views[start].text).?;
    var inner = state.takeLines();
    defer state.releaseLines(inner);
    try inner.append(scratch, .{
        .text = parsed.content,
        .orig_start = views[start].orig_start,
        .orig_end = views[start].orig_end,
    });
    var index = start + 1;
    while (index < views.len) {
        if (isBlank(views[index].text)) {
            try inner.append(scratch, views[index]);
            index += 1;
            continue;
        }
        if (leadingColumns(views[index].text) < 2) break;
        try inner.append(scratch, .{
            .text = stripColumns(views[index].text, 2),
            .orig_start = views[index].orig_start,
            .orig_end = views[index].orig_end,
        });
        index += 1;
    }
    const node = try doc.add(parent, .{ .footnote = try doc.text(parsed.label) });
    setSpan(doc, node, views[start].orig_start, views[index - 1].orig_end);
    try parseViews(doc, scratch, node, inner.items, state, depth + 1);
    return index;
}

fn parseMathBlock(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
) !usize {
    var index = start + 1;
    var content = std.ArrayList(u8).empty;
    while (index < views.len and !isMathFence(views[index].text)) {
        if (index > start + 1) try content.append(scratch, '\n');
        try content.appendSlice(scratch, views[index].text);
        index += 1;
    }
    if (index < views.len) index += 1;
    const node = try doc.add(parent, .{ .math_block = try doc.text(content.items) });
    setSpan(doc, node, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn parseTable(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    parent: ast.NodeId,
    views: []const View,
    start: usize,
    state: *BlockState,
) !?usize {
    if (!cells_parser.containsUnescapedPipe(views[start].text)) return null;
    const alignments = (try cells_parser.parseDelimiterRow(
        scratch,
        &state.cells,
        views[start + 1].text,
    )) orelse return null;
    const header_cells = try cells_parser.splitTableCells(scratch, &state.cells, views[start].text);
    if (header_cells.len != alignments.len) return null;

    const table = try doc.add(parent, .table);
    var index = start;
    var row_no: usize = 0;
    while (index < views.len) {
        if (isBlank(views[index].text)) break;
        if (row_no == 1) {
            index += 1;
            row_no += 1;
            continue;
        }
        if (row_no != 0 and interruptsParagraph(
            views[index].text,
            doc.options.extensions.math,
        )) break;
        const cells = if (row_no == 0) header_cells else try cells_parser.splitTableCells(
            scratch,
            &state.cells,
            views[index].text,
        );
        const missing = alignments.len -| cells.len;
        if (missing > doc.options.limits.max_table_padding - state.padded_cells) {
            return error.TablePaddingLimit;
        }
        state.padded_cells += missing;
        const row = try doc.add(table, .table_row);
        setSpan(doc, row, views[index].orig_start, views[index].orig_end);
        for (alignments, 0..) |alignment, cell_index| {
            const raw = if (cell_index < cells.len) cells[cell_index] else "";
            const cell_node = try doc.add(row, .{ .table_cell = alignment });
            if (inl.sourceOffset(doc.source, raw)) |pos| setSpan(
                doc,
                cell_node,
                pos,
                pos + raw.len,
            );
            const cell = std.mem.trim(u8, raw, " \t");
            if (std.mem.find(u8, cell, "\\|") == null) {
                try state.parseInline(doc, scratch, cell_node, cell);
                continue;
            }
            const decoded = try std.mem.replaceOwned(u8, scratch, cell, "\\|", "|");
            const origin = if (inl.sourceOffset(doc.source, cell)) |base|
                try cells_parser.cellOrigin(scratch, decoded, cell, base)
            else
                null;
            try state.parseMapped(doc, scratch, cell_node, decoded, origin);
        }
        index += 1;
        row_no += 1;
    }
    setSpan(doc, table, views[start].orig_start, views[index - 1].orig_end);
    return index;
}

fn joinViews(allocator: std.mem.Allocator, views: []const View) ![]const u8 {
    var output = std.ArrayList(u8).empty;
    for (views, 0..) |view, index| {
        if (index != 0) try output.append(allocator, '\n');
        try output.appendSlice(allocator, view.text);
    }
    return output.toOwnedSlice(allocator);
}

fn setSpan(doc: *ast.Document, id: ast.NodeId, start: usize, end: usize) void {
    doc.nodeMut(id).span = .{ .start = start, .end = end };
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t").len == 0;
}

fn leadingColumns(text: []const u8) usize {
    var columns: usize = 0;
    for (text) |byte| {
        if (byte == ' ') {
            columns += 1;
        } else if (byte == '\t') {
            columns = (columns / 4 + 1) * 4;
        } else break;
    }
    return columns;
}

fn stripColumns(text: []const u8, columns: usize) []const u8 {
    var index: usize = 0;
    var current: usize = 0;
    while (index < text.len and current < columns) {
        if (text[index] == ' ') {
            current += 1;
            index += 1;
        } else if (text[index] == '\t') {
            const next = (current / 4 + 1) * 4;
            if (next <= columns) {
                current = next;
                index += 1;
            } else break;
        } else break;
    }
    return text[index..];
}

fn isIndented(text: []const u8) bool {
    return leadingColumns(text) >= 4;
}

fn interruptsParagraph(text: []const u8, math: bool) bool {
    if (isBlockQuote(text) or isFenceStart(text) or isThematicBreak(text) or
        parseAtxHeading(text) != null or (math and isMathFence(text))) return true;
    if (htmlBlockStart(text)) |ending| {
        if (ending != .blank_without_interrupting) return true;
    }
    if (parseListMarker(text)) |marker| {
        return (!marker.ordered or marker.start == 1) and !isBlank(marker.content);
    }
    return false;
}

fn isBlockQuote(text: []const u8) bool {
    const n = leadingColumns(text);
    return n < 4 and n < text.len and text[n] == '>';
}

// Container prefixes may end inside a tab. Rebase the remaining indentation
// to the child line rather than treating a partial tab as four new columns.
fn reindent(allocator: std.mem.Allocator, input: []const u8, spaces: usize) ![]const u8 {
    const body = std.mem.trimStart(u8, input, " \t");
    if (spaces == 0) return body;
    if (spaces <= input.len - body.len and input.len - body.len == spaces and
        std.mem.indexOfScalar(u8, input[0..spaces], '\t') == null) return input;
    const out = try allocator.alloc(u8, spaces + body.len);
    @memset(out[0..spaces], ' ');
    @memcpy(out[spaces..], body);
    return out;
}

fn padding(text: []const u8, column: usize) usize {
    var col = column;
    for (text) |c| switch (c) {
        ' ' => col += 1,
        '\t' => col += 4 - col % 4,
        else => break,
    };
    return col - column;
}

fn parseListMarker(text: []const u8) ?ListMarker {
    const indent = leadingColumns(text);
    if (indent > 3) return null;
    const body = text[indent..];
    var digits: usize = 0;
    while (digits < body.len and std.ascii.isDigit(body[digits])) : (digits += 1) {
        if (digits == 9) return null;
    }
    if (digits >= body.len) return null;
    const delimiter = body[digits];
    const allowed: []const u8 = if (digits == 0) "-*+" else ".)";
    if (std.mem.indexOfScalar(u8, allowed, delimiter) == null) return null;
    const tail = body[digits + 1 ..];
    const column = indent + digits + 1;
    const spaces = padding(tail, column);
    if (spaces == 0 and tail.len != 0) return null;
    const content = std.mem.trimStart(u8, tail, " \t");
    const width = if (spaces > 4 or content.len == 0) 1 else spaces;
    return .{
        .delimiter = delimiter,
        .ordered = digits > 0,
        .start = if (digits == 0)
            1
        else
            std.fmt.parseInt(u32, body[0..digits], 10) catch return null,
        .content_indent = column + width,
        .content = content,
        .excess = spaces -| width,
    };
}

fn canContinue(text: []const u8) bool {
    var line = text;
    while (line.len > 0) {
        if (isBlockQuote(line)) {
            line = line[leadingColumns(line) + 1 ..];
            if (line.len > 0 and line[0] == ' ') line = line[1..];
        } else if (parseListMarker(line)) |marker| {
            line = marker.content;
        } else break;
    }
    return !isBlank(line) and !isIndented(line) and !interruptsParagraph(line, false);
}

const Heading = struct { level: u8, content: []const u8 };

fn headingContent(
    doc: *ast.Document,
    scratch: std.mem.Allocator,
    id: ast.NodeId,
    input: []const u8,
) ![]const u8 {
    if (!doc.options.extensions.attributes or !std.mem.endsWith(u8, input, "}")) return input;
    const at = std.mem.lastIndexOfScalar(u8, input, '{') orelse return input;
    if (at != 0 and input[at - 1] != ' ' and input[at - 1] != '\t') return input;
    var fields = std.mem.tokenizeAny(u8, input[at + 1 .. input.len - 1], " \t");
    var explicit: ?[]const u8 = null;
    var classes: std.ArrayList(u8) = .empty;
    while (fields.next()) |field| {
        if (!ast.Attributes.valid(field[1..])) return input;
        switch (field[0]) {
            '#' => {
                if (explicit != null) return input;
                explicit = field[1..];
            },
            '.' => {
                if (classes.items.len > 0) try classes.append(scratch, ' ');
                try classes.appendSlice(scratch, field[1..]);
            },
            else => return input,
        }
    }
    if (explicit == null and classes.items.len == 0) return input;
    try doc.setAttributes(id, .{ .id = explicit, .classes = classes.items });
    return std.mem.trimEnd(u8, input[0..at], " \t");
}

fn parseAtxHeading(text: []const u8) ?Heading {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == '#' and count < 6) : (count += 1) {}
    if (leadingColumns(text) > 3 or count == 0) return null;
    if (count < trimmed.len and trimmed[count] != ' ' and trimmed[count] != '\t') return null;
    var content = std.mem.trim(u8, trimmed[count..], " \t");
    var end = content.len;
    while (end > 0 and content[end - 1] == '#') : (end -= 1) {}
    if (end < content.len and (end == 0 or content[end - 1] == ' ' or content[end - 1] == '\t')) {
        content = std.mem.trimEnd(u8, content[0..end], " \t");
    }
    return .{ .level = @intCast(count), .content = content };
}

fn parseSetext(text: []const u8) ?u8 {
    if (leadingColumns(text) > 3) return null;
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 1) return null;
    const marker = trimmed[0];
    if (marker != '=' and marker != '-') return null;
    for (trimmed) |byte| if (byte != marker) return null;
    return if (marker == '=') 1 else 2;
}

fn isThematicBreak(text: []const u8) bool {
    if (leadingColumns(text) > 3) return false;
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 3) return false;
    const marker = switch (trimmed[0]) {
        '*', '-', '_' => trimmed[0],
        else => return false,
    };
    var count: usize = 0;
    for (trimmed) |byte| {
        if (byte == marker) {
            count += 1;
        } else if (byte != ' ' and byte != '\t') {
            return false;
        }
    }
    return count >= 3;
}

const Fence = struct { char: u8, length: usize, info: []const u8 };

fn fenceInfo(text: []const u8) ?Fence {
    if (leadingColumns(text) > 3) return null;
    const trimmed = std.mem.trimStart(u8, text, " \t");
    if (trimmed.len < 3 or (trimmed[0] != '`' and trimmed[0] != '~')) return null;
    const char = trimmed[0];
    var length: usize = 0;
    while (length < trimmed.len and trimmed[length] == char) : (length += 1) {}
    if (length < 3) return null;
    if (char == '`' and std.mem.indexOfScalar(u8, trimmed[length..], '`') != null) return null;
    return .{ .char = char, .length = length, .info = trimmed[length..] };
}

fn isFenceStart(text: []const u8) bool {
    return fenceInfo(text) != null;
}

fn isFenceClose(text: []const u8, char: u8, minimum: usize) bool {
    if (leadingColumns(text) > 3) return false;
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < minimum or trimmed.len == 0 or trimmed[0] != char) return false;
    var count: usize = 0;
    while (count < trimmed.len and trimmed[count] == char) : (count += 1) {}
    return count >= minimum and std.mem.trim(u8, trimmed[count..], " \t").len == 0;
}

fn htmlBlockStart(text: []const u8) ?raw_html.BlockEnd {
    if (leadingColumns(text) > 3) return null;
    return raw_html.blockStart(std.mem.trimStart(u8, text, " \t"));
}

fn isFootnoteDefinition(text: []const u8) bool {
    return parseFootnoteMarker(text) != null;
}

const FootnoteMarker = struct { label: []const u8, content: []const u8 };

fn parseFootnoteMarker(text: []const u8) ?FootnoteMarker {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    if (trimmed.len < 5 or !std.mem.startsWith(u8, trimmed, "[^")) return null;
    const close = std.mem.indexOfScalarPos(u8, trimmed, 2, ']') orelse return null;
    if (close + 1 >= trimmed.len or trimmed[close + 1] != ':') return null;
    const label = trimmed[2..close];
    if (label.len == 0 or std.mem.indexOfAny(u8, label, " \t\n") != null) return null;
    return .{ .label = label, .content = std.mem.trimStart(u8, trimmed[close + 2 ..], " \t") };
}

fn isMathFence(text: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, text, " \t"), "$$");
}

const Task = struct { checked: bool, rest: []const u8 };

fn taskMarker(text: []const u8) ?Task {
    if (text.len < 3 or text[0] != '[' or text[2] != ']') return null;
    if (text[1] != ' ' and text[1] != 'x' and text[1] != 'X') return null;
    if (text.len == 3) return .{ .checked = text[1] != ' ', .rest = "" };
    if (text[3] != ' ' and text[3] != '\t') return null;
    return .{ .checked = text[1] != ' ', .rest = std.mem.trimStart(u8, text[3..], " \t") };
}

test "block parser helper recognition" {
    try std.testing.expectEqual(@as(u8, 2), parseSetext("---").?);
    try std.testing.expect(isThematicBreak("* * *"));
    try std.testing.expect(isFenceStart("```zig"));
    try std.testing.expect(parseListMarker("12. item").?.ordered);
    try std.testing.expectEqualStrings("item", parseListMarker("- item").?.content);
}

test "large paragraphs preserve normalized bytes and source offsets" {
    const testing = std.testing;
    const run: [4096]u8 = @splat('a');
    for ([_][]const u8{ run ++ "\n\nABC\x00", run ++ "\r\n\rABC\x00" }) |input| {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        var doc = ast.Document.init(testing.allocator, input, .gfm);
        defer doc.deinit();

        try parse(&doc, scratch.allocator());
        const first = doc.node(doc.root.first_child);
        try testing.expectEqual(@as(usize, run.len), doc.node(first.first_child).span.?.end);
        const last = doc.node(doc.root.last_child);
        try testing.expectEqual(input.len - 4, last.span.?.start);
        try testing.expectEqualStrings("ABC�", doc.node(last.first_child).data.text);
    }
}
