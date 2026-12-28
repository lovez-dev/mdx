//! HTML lexical diagnostics use original bytes, even across CRLF normalization.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Slice = []const u8;
const reference = @import("decode.zig").decodeReference;

/// Zero-based byte offsets refer to the original input. Lines start at one
/// and count a CRLF pair as a single line break.
pub const Issue = struct {
    code: Slice,
    offset: usize,
    /// Exclusive byte boundary of a recovery token, or offset for a point diagnostic.
    end_offset: usize = 0,
    line: usize = 1,
    /// One-based UTF-16 column, matching the html5lib fixture convention.
    col: usize = 1,

    fn before(_: void, a: Issue, b: Issue) bool {
        return a.offset < b.offset;
    }
};

fn control(cp: u32) bool {
    return (cp < 32 and cp != 0 and cp != 9 and cp != 10 and cp != 12 and cp != 13) or
        (cp >= 127 and cp < 160);
}

fn noncharacter(cp: u32) bool {
    return (cp >= 0xfdd0 and cp <= 0xfdef) or (cp & 0xffff) >= 0xfffe;
}

/// Requires nonempty input. Count encoded surrogates as one WTF-8 sequence
/// so they can be diagnosed. Advance one byte on a failed decode.
pub fn width(bytes: Slice) usize {
    return readCharacter(bytes).len;
}

const Character = struct { cp: u32, len: usize };

fn readCharacter(bytes: Slice) Character {
    const single: Character = .{ .cp = bytes[0], .len = 1 };
    if (bytes[0] < 128) return single;
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return single;
    if (len > bytes.len) return single;
    const cp = std.unicode.wtf8Decode(bytes[0..len]) catch return single;
    return .{ .cp = cp, .len = len };
}

pub const Report = struct {
    allocator: Allocator,
    source: Slice,
    limit: usize,
    limits: @import("../options.zig").Limits = .{},
    list: std.ArrayList(Issue) = .empty,
    shared_count: ?*usize = null,

    pub fn add(self: *Report, offset: usize, code: Slice) !void {
        if (self.list.items.len >= self.limit) return error.NodeLimit;
        const capacity = self.limits.max_diagnostic_bytes / @sizeOf(Issue);
        const count = @min(self.limits.max_diagnostics, capacity);
        const len = self.list.items.len;
        const used = if (self.shared_count) |total| total.* else len;
        if (used >= count) return error.DiagnosticLimit;
        if (len == self.list.capacity) {
            const cap = @min(count, std.ArrayList(Issue).growCapacity(len + 1));
            try self.list.ensureTotalCapacityPrecise(self.allocator, cap);
        }
        if (self.shared_count) |total| total.* += 1;
        self.list.appendAssumeCapacity(.{ .offset = offset, .end_offset = offset, .code = code });
    }

    pub fn input(self: *Report) !void {
        var i: usize = 0;
        var check_at: usize = 0;
        while (i < self.source.len) {
            if (i >= check_at) {
                try self.limits.check();
                check_at = i +| 4096;
            }
            // Printable ASCII needs no input-stream diagnostics. Keep the
            // cancellation checkpoint even for long runs of ordinary text.
            const byte = self.source[i];
            if (byte >= 32 and byte < 127) {
                i += 1;
                continue;
            }
            const char = readCharacter(self.source[i..]);
            const cp = char.cp;
            if (control(cp)) try self.add(i, "control-character-in-input-stream");
            if (noncharacter(cp)) try self.add(i, "noncharacter-in-input-stream");
            if (cp >= 0xd800 and cp <= 0xdfff) try self.add(i, "surrogate-in-input-stream");
            i += char.len;
        }
    }

    // Stable ordering keeps preprocessing errors first at the same input position.
    pub fn finish(self: *Report) []const Issue {
        std.mem.sort(Issue, self.list.items, {}, Issue.before);
        var i: usize = 0;
        var line: usize = 1;
        var col: usize = 1;
        for (self.list.items) |*issue| {
            while (i < issue.offset) {
                const c = self.source[i];
                const size = width(self.source[i..]);
                if (c == '\r' or c == '\n') {
                    if (c != '\n' or i == 0 or self.source[i - 1] != '\r') line += 1;
                    col = 1;
                } else if (size == 4) {
                    col += 2;
                } else col += 1;
                i += size;
            }
            issue.line = line;
            issue.col = col;
        }
        return self.list.items;
    }

    pub fn characters(self: *Report, start: usize, end: usize, mode: enum {
        data,
        literal,
        rcdata,
        attribute,
    }) !void {
        const bytes = self.source[0..end];
        var i = start;
        while (i < end) : (i += 1) {
            if (bytes[i] == 0) try self.add(i, "unexpected-null-character");
            if (mode == .data and bytes[i] == '<') {
                if (i + 1 == end and end < self.source.len) {
                    try self.add(end, "invalid-first-character-of-tag-name");
                } else if (i + 1 == end or std.mem.eql(u8, bytes[i..], "</")) {
                    try self.add(end, "eof-before-tag-name");
                } else try self.add(i + 1, "invalid-first-character-of-tag-name");
            }
            if (bytes[i] == '&' and mode != .literal)
                try self.entity(i, end, mode == .attribute);
        }
    }

    fn entity(self: *Report, at: usize, end: usize, attribute: bool) !void {
        const s = self.source[at..end];
        if (s.len < 2) return;
        if (s[1] != '#') {
            var buf: [4]u8 = undefined;
            if (reference(s, &buf, attribute)) |match| {
                if (s[match.len - 1] != ';')
                    try self.add(at + match.len, "missing-semicolon-after-character-reference");
            } else {
                // Legacy matches followed by an alphanumeric or '=' remain
                // literal in attributes and never enter the ambiguous state.
                if (attribute and reference(s, &buf, false) != null) return;
                var p: usize = 1;
                while (p < s.len and std.ascii.isAlphanumeric(s[p])) p += 1;
                if (p > 1 and p < s.len and s[p] == ';')
                    try self.add(at + p, "unknown-named-character-reference");
            }
            return;
        }
        const hex = s.len > 2 and (s[2] == 'x' or s[2] == 'X');
        const first: usize = if (hex) 3 else 2;
        var p = first;
        var cp: u32 = 0;
        const base: u8 = if (hex) 16 else 10;
        while (p < s.len) : (p += 1) {
            const digit = std.fmt.charToDigit(s[p], base) catch break;
            if (cp <= 0x10ffff) cp = cp * base + digit;
        }
        if (p == first) return self.add(at + p, "absence-of-digits-in-numeric-character-reference");
        if (p < s.len and s[p] == ';') {
            p += 1;
        } else {
            try self.add(at + p, "missing-semicolon-after-character-reference");
        }

        const code: Slice = switch (cp) {
            0 => "null-character-reference",
            0xd800...0xdfff => "surrogate-character-reference",
            0x110000...std.math.maxInt(u32) => "character-reference-outside-unicode-range",
            else => if (noncharacter(cp))
                "noncharacter-character-reference"
            else if (control(cp) or cp == 13)
                "control-character-reference"
            else
                return,
        };
        try self.add(at + p, code);
    }

    pub fn comment(self: *Report, start: usize, end: usize) !void {
        const s = self.source[start..end];
        if (!std.mem.startsWith(u8, s, "<!--")) {
            if (s[1] == '?') {
                try self.add(start + 1, "unexpected-question-mark-instead-of-tag-name");
            } else if (s[1] == '/') {
                try self.add(
                    start + 2,
                    if (s[2] == '>')
                        "missing-end-tag-name"
                    else
                        "invalid-first-character-of-tag-name",
                );
            } else if (std.mem.startsWith(u8, s, "<![CDATA[")) {
                try self.add(start + 8, "cdata-in-html-content");
            } else try self.add(start + 2, "incorrectly-opened-comment");
        } else {
            if (std.mem.eql(u8, s[4..], ">") or std.mem.eql(u8, s[4..], "->")) {
                try self.add(end - 1, "abrupt-closing-of-empty-comment");
            } else if (std.mem.endsWith(u8, s, "--!>")) {
                try self.add(end - 1, "incorrectly-closed-comment");
            } else if (!std.mem.endsWith(u8, s, "-->")) {
                try self.add(end, "eof-in-comment");
            }
            var p: usize = 4;
            while (std.mem.indexOfPos(u8, s, p, "<!--")) |nested| {
                p = nested + 4;
                if (p < s.len and s[p] != '>') try self.add(start + p, "nested-comment");
            }
        }
        try self.characters(start, end, .literal);
    }
};

pub fn commentData(bytes: Slice) Slice {
    if (!std.mem.startsWith(u8, bytes, "<!--")) {
        const start: usize = if (bytes[1] == '?') 1 else 2;
        return bytes[start .. bytes.len - @as(usize, @intFromBool(bytes[bytes.len - 1] == '>'))];
    }
    const body = bytes[4..];
    if (std.mem.eql(u8, body, ">") or std.mem.eql(u8, body, "->")) return "";
    if (std.mem.endsWith(u8, body, "-->")) return body[0 .. body.len - 3];
    if (std.mem.endsWith(u8, body, "--!>")) return body[0 .. body.len - 4];
    if (std.mem.endsWith(u8, body, "--!")) return body[0 .. body.len - 3];
    if (std.mem.endsWith(u8, body, "--")) return body[0 .. body.len - 2];
    if (std.mem.endsWith(u8, body, "-")) return body[0 .. body.len - 1];
    return body;
}

pub const Doctype = struct {
    name: ?Slice = null,
    public_id: ?Slice = null,
    system_id: ?Slice = null,
    force_quirks: bool = false,
};

const Declaration = struct {
    s: Slice,
    start: usize,
    report: ?*Report,
    p: usize = 9,
    result: Doctype = .{},

    fn skip(self: *Declaration) bool {
        const pos = self.p;
        while (self.p < self.s.len and std.ascii.isWhitespace(self.s[self.p]) and
            self.s[self.p] != 11) self.p += 1;
        return self.p != pos;
    }

    fn issue(self: *Declaration, code: Slice) !void {
        if (self.report) |r| try r.add(self.start + self.p, code);
    }

    fn abort(self: *Declaration, code: Slice) !Doctype {
        try self.issue(code);
        self.result.force_quirks = true;
        return self.result;
    }

    fn parse(self: *Declaration) !Doctype {
        const s = self.s;
        const ws = self.skip();
        if (self.p == s.len) return self.abort("eof-in-doctype");
        if (s[self.p] == '>') return self.abort("missing-doctype-name");
        if (!ws) try self.issue("missing-whitespace-before-doctype-name");
        const first = self.p;
        while (self.p < s.len and std.mem.findScalar(u8, " \r\n\t\x0c>", s[self.p]) == null)
            self.p += 1;
        self.result.name = s[first..self.p];
        _ = self.skip();
        if (self.p == s.len) return self.abort("eof-in-doctype");
        if (s[self.p] == '>') return self.result;
        var public = std.ascii.startsWithIgnoreCase(s[self.p..], "public");
        if (!public and !std.ascii.startsWithIgnoreCase(s[self.p..], "system"))
            return self.abort("invalid-character-sequence-after-doctype-name");
        self.p += 6;
        while (true) {
            const separated = self.skip();
            if (self.p == s.len) return self.abort("eof-in-doctype");
            const quote = s[self.p];
            const second = self.result.public_id != null;
            if (quote == '>') {
                if (second) return self.result;
                return self.abort(if (public)
                    "missing-doctype-public-identifier"
                else
                    "missing-doctype-system-identifier");
            }
            if (quote != '"' and quote != '\'')
                return self.abort(if (public)
                    "missing-quote-before-doctype-public-identifier"
                else
                    "missing-quote-before-doctype-system-identifier");
            if (!separated) try self.issue(if (second)
                "missing-whitespace-between-doctype-public-and-system-identifiers"
            else if (public)
                "missing-whitespace-after-doctype-public-keyword"
            else
                "missing-whitespace-after-doctype-system-keyword");
            self.p += 1;
            const pos = self.p;
            while (self.p < s.len and s[self.p] != quote and s[self.p] != '>') self.p += 1;
            if (public)
                self.result.public_id = s[pos..self.p]
            else
                self.result.system_id = s[pos..self.p];
            if (self.p == s.len) return self.abort("eof-in-doctype");
            if (s[self.p] == '>')
                return self.abort(if (public)
                    "abrupt-doctype-public-identifier"
                else
                    "abrupt-doctype-system-identifier");
            self.p += 1;
            if (!public) break;
            public = false;
        }
        _ = self.skip();
        if (self.p == s.len) return self.abort("eof-in-doctype");
        if (s[self.p] != '>')
            try self.issue("unexpected-character-after-doctype-system-identifier");
        return self.result;
    }
};

pub fn doctype(bytes: Slice, start: usize, report: ?*Report) !Doctype {
    var decl = Declaration{ .s = bytes, .report = report, .start = start };
    const result = try decl.parse();
    if (report) |r| try r.characters(start, start + bytes.len, .literal);
    return result;
}
