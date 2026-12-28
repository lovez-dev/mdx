const std = @import("std");
const names = @import("entity_data.zig").names;

pub const Match = struct { len: usize, bytes: []const u8 };

/// Match a semicolon-terminated reference at the start of input. Numeric
/// results borrow buf until its next use. Named results have static storage.
pub fn decode(input: []const u8, buf: *[4]u8) ?Match {
    if (input.len < 3 or input[0] != '&') return null;
    const end = std.mem.findScalar(u8, input[0..@min(input.len, 34)], ';') orelse return null;
    if (input[1] == '#') {
        const hex = input[2] == 'x' or input[2] == 'X';
        const start: usize = if (hex) 3 else 2;
        if (end <= start or end > 9) return null;
        var cp: u32 = 0;
        for (input[start..end]) |byte| {
            const digit = std.fmt.charToDigit(byte, if (hex) 16 else 10) catch return null;
            cp = cp * @as(u32, if (hex) 16 else 10) + digit;
        }
        if (cp == 0 or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) cp = 0xfffd;
        const len = std.unicode.utf8Encode(@intCast(cp), buf) catch return null;
        return .{ .len = end + 1, .bytes = buf[0..len] };
    }
    var lo: usize = 0;
    var hi: usize = names.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, input[1..end], names[mid].name)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return .{ .len = end + 1, .bytes = names[mid].value },
        }
    }
    return null;
}

test "entities require semicolons and valid digits" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("&", decode("&amp;more", &buf).?.bytes);
    try std.testing.expectEqualStrings("🙂", decode("&#x1F642;", &buf).?.bytes);
    try std.testing.expectEqualStrings("�", decode("&#0;", &buf).?.bytes);
    try std.testing.expect(decode("&#1_2;", &buf) == null);
    try std.testing.expect(decode("&amplify", &buf) == null);
}
