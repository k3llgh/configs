const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Counting = struct {
    child: Allocator,
    allocs: usize = 0,
    frees: usize = 0,
    bytes_live: usize = 0,
    bytes_peak: usize = 0,

    pub fn init(child: Allocator) Counting {
        return .{ .child = child };
    }

    pub fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.retarget(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.retarget(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.retarget(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alognment: Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.frees += 1;
        self.retarget(memory.len, 0);
    }

    fn retarget(self: *Counting, old: usize, new: usize) void {
        self.bytes_live = self.bytes_live - old + new;
        self.bytes_peak = @max(self.bytes_peak, self.bytes_live);
    }
};

test "counting allocator sees everything" {
    var c: Counting = .init(std.testing.allocator);
    const a = c.allocator();
    const p = try a.alloc(u8, 100);
    try std.testing.expectEqual(1, c.allocs);
    try std.testing.expectEqual(100, c.bytes_live);
    a.free(p);
    try std.testing.expectEqual(0, c.bytes_live);
    try std.testing.expectEqual(1, c.frees);
}
