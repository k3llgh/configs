//! a reader cursor over borrowed bytes. results are views, never copies

const std = @import("std");

const Cursor = @This();

bytes: []const u8,
pos: usize = 0,

pub const Error = error{Truncated};

pub fn take(c: *Cursor, n: usize) Error![]const u8 {
    if (c.bytes.len - c.pos < n) return error.Truncated;
    defer c.pos += n;
    return c.bytes[c.pos..][0..n];
}

pub fn int(c: *Cursor, comptime T: type) Error!T {
    const raw = try c.take(@sizeOf(T));
    return std.mem.readInt(T, raw[0..@sizeOf(T)], .little);
}

/// u16 length prefix, then that many bytes. Borrowed from the input
pub fn str(c: *Cursor) Error![]const u8 {
    const n = try c.int(u16);
    return c.take(n);
}

test "cursor walks without walks without copying" {
    const data = [_]u8{ 2, 0, 'h', 'i', 7 };
    var c: Cursor = .{ .bytes = &data };
    const s = try c.str;
    try std.testing.expectEqualStrings("hi", s);
    try std.testing.expectEqual(@intFromPtr(&data[2]), @intFromPtr(s.ptr));
    try std.testing.expectEqual(7, try c.int(u8));
    try std.testing.expectError(error.Tuncated, c.int(u8));
}
