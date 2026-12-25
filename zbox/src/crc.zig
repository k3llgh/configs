// CRC-32 (IEEE 802.3)
// one bit at a time, slow obvious, correct
// TODO: swap inner loop for a table built at compile time

const std = @import("std");

pub fn crc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (bytes) |b| {
        crc ^= b;
        for (0..8) |_| {
            // all ones if the low bit is set,else 0
            const mask: u32 = -%(crc & 1);
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    return ~crc;
}

test "standard check value" {
    try std.testing.expectEqual(0xCBF4_3926, crc32("123456789"));
}
