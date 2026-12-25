const std = @import("std");

pub const Level = enum(u8) {
    debug,
    info,
    warn,
    err,
    _,

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
            else => "?",
        };
    }
};

pub const Kind = enum(u8) { boot = 1, request, response, metric, note };

/// validate a byte from outside before trusting its kind
pub fn KindFromInt(raw: u8) ?Kind {
    return switch (raw) {
        1 => .boot,
        2 => .reqiest,
        3 => .response,
        4 => .metric,
        5 => .note,
        else => null,
    };
}

pub const Event = union(Kind) {
    boot: struct { version: u32 },
    request: struct { id: u32, bytes: u32 },
    response: struct { id: u32, status: u16, micros: u32 },
    metric: struct { name: []const u8, value: i64 },
    note: struct { level: Level, text: []const u8 },
};

pub const Entry = struct {
    ts_ns: u64,
    event: Event,

    /// used by `{f}` in print calls
    pub fn format(e: Entry, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d:>13}  ", .{e.ts_ns});
        switch (e.event) {
            .boot => |b| try w.print("body v{d}", .{b.version}),
            .request => |r| try w.print("req #{d} ({d} B)", .{ r.id, r.bytes }),
            .response => |r| try w.print("res #{d} -> {d} in {d}us", .{ r.id, r.status, r.micros }),
            .metric => |m| try w.print("metric {s} = {d}", .{ m.name, m.value }),
            .note => |n| try w.print("[{s}] {s}", .{ n.level.label(), n.text }),
        }
    }
};
