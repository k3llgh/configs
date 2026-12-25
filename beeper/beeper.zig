//! score text -> bytecode -> synthesized PCM -> WAV on stdout
//! run: zig run -O fast beeper.zig > tune.wav

const std = @import("std");
const Allocator = std.mem.Allocator;

const sample_rate = 22_050;
const ticks_per_second = 8;

// 2756
const samples_per_tick = sample_rate / ticks_per_second;

// vocabulary
const Wave = enum(u2) { square, triangle, saw, noise };

/// bytecode opcode, non-exhaustive: any byte is a legal op value so
/// decoding untrusted input can never be an illegal-behaviour bug.
const Op = enum(u8) {
    tone = 1, // tone <note><ticks>
    rest = 2, // rest <ticks>
    wave = 3, // wave <Wave>
    volume = 4, // volume <0..15>
    repeat = 5, // repeat <count>
    end = 6,
    _,
};

// a decoded instruction: what the vm actually executes
const Instr = union(enum) {
    tone: struct { note: u8, ticks: u8 },
    rest: u8,
    wave: Wave,
    volume: u8,
    repeat: u8,
    end,
};

const Mnemonic = enum { tone, rest, wave, vol, repeat, end };

// assembler
const AsmError = error{ UnknownMnemonic, MissingOperand, BadOperand } || Allocator.Error;

fn operand(tok: anytype) AsmError!u8 {
    const word = tok.next() orelse return error.MissingOperand;
    return std.fmt.parseInt(u8, word, 10) catch error.BadOperand;
}

fn emit(out: *std.ArrayList(u8), gpa: Allocator, op: Op, args: []const u8) Allocator.Error!void {
    try out.append(gpa, @backingInt(op));
    try out.appendSlice(gpa, args);
}

// caller owns the returned bytecode
fn assemble(gpa: Allocator, source: []const u8) AsmError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = if (std.mem.indexOfScalar(u8, raw, ';')) |i| raw[0..i] else raw;
        var tok = std.mem.tokenizeAny(u8, line, " \t\r");
        const word = tok.next() orelse continue;
        const m = std.meta.stringToEnum(Mnemonic, word) orelse return error.UnknownMnemonic;
        switch (m) {
            .tone => try emit(&out, gpa, .tone, &.{ try operand(&tok), try operand(&tok) }),
            .rest => try emit(&out, gpa, .rest, &.{try operand(&tok)}),
            .vol => try emit(&out, gpa, .volume, &.{try operand(&tok)}),
            .repeat => try emit(&out, gpa, .repeat, &.{try operand(&tok)}),
            .end => try emit(&out, gpa, .end, &.{}),
            .wave => {
                const name = tok.next() orelse return error.MissingOperand;
                const w = std.meta.stringToEnum(Wave, name) orelse return error.BadOperand;
                try emit(&out, gpa, .wave, &.{@backingInt(w)});
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

//  decoder
const VmError = error{
    BadOpcode,
    BadOperand,
    Truncated,
    LoopOverflow,
    LoopUnderflow,
    UnclosedLoop,
} || Allocator.Error;

// decode one instruction at 'pc' and advance it.
// 'null' means clean end of program
fn decode(code: []const u8, pc: *usize) VmError!?Instr {
    if (pc.* >= code.len) return null;
    const op: Op = @fromBackingInt(code[pc.*]);
    const argc: usize = switch (op) {
        .tone => 2,
        .rest, .wave, .volume, .repeat => 1,
        .end => 0,
        _ => return error.BadOpcode,
    };
    if (pc.* + 1 + argc > code.len) return error.Truncated;
    const args = code[pc.* + 1 ..][0..argc];
    pc.* += 1 + argc;

    const instr: Instr = switch (op) {
        .tone => .{ .tone = .{ .note = args[0], .ticks = args[1] } },
        .rest => .{ .rest = args[0] },
        .wave => blk: {
            if (args[0] > 3) return error.BadOperand;
            const w: Wave = @fromBackingInt(@intCast(args[0]));
            break :blk .{ .wave = w };
        },
        .volume => .{ .volume = @min(args[0], 15) },
        .repeat => .{ .repeat = args[0] },
        .end => .end,
        _ => unreachable,
    };
    return instr;
}

// synthesizer
// MIDI note -> phase inrement per sample for a 32-bit phase accumulator
// computed once, at compile time. The table is baked into the binary
const phase_step: [128]u32 = blk: {
    var table: [128]u32 = undefined;
    for (&table, 0..) |*slot, note| {
        const semitones = @as(f64, @floatFromInt(note)) - 69.0;
        const hz = 440.0 * @exp2(semitones / 12.0);
        slot.* = @intFromFloat(hz * 4294967296.0 / sample_rate);
    }
    break :blk table;
};

const Voice = struct {
    wave: Wave = .square,
    volume: u8 = 8,
    phase: u32 = 0,
    lfsr: u16 = 0xACE1,

    fn play(v: *Voice, out: []i16, note: u8) void {
        const step = phase_step[@min(note, 127)];
        for (out) |*sample| {
            v.phase +%= step;
            const raw: i32 = switch (v.wave) {
                .square => if (v.phase < 0x8000_0000) 32767 else -32768,
                .saw => @as(i32, @intCast(v.phase >> 16)) - 32768,
                .triangle => blk: {
                    const saw: i32 = @as(i32, @intCast(v.phase >> 16)) - 32768;
                    const mag = if (saw < 0) -saw else saw;
                    break :blk @min(mag * 2 - 32768, 32767);
                },
                .noise => blk: {
                    // 16-bit galois LFSR
                    const lsb = v.lfsr & 1;
                    v.lfsr >>= 1;
                    if (lsb == 1) v.lfsr ^= 0xB400;
                    break :blk if (lsb == 1) 2400 else -24000;
                },
            };
            sample.* = @intCast(@divTrunc(raw * v.volume, 15));
        }
    }
};

// VM
fn samplesFor(ticks: u8) usize {
    return @as(usize, ticks) * samples_per_tick;
}

const Loop = struct { resume_pc: usize, remaining: u8 };

// run the program and return its audio
// caller owns the result
fn render(gpa: Allocator, code: []const u8) VmError![]i16 {
    var pcm: std.ArrayList(i16) = .empty;
    errdefer pcm.deinit(gpa);
    var voice: Voice = .{};
    var loops: [8]Loop = undefined;
    var depth: usize = 0;
    var pc: usize = 0;

    while (try decode(code, &pc)) |instr| {
        switch (instr) {
            .tone => |t| voice.play(try pcm.addManyAsSlice(gpa, samplesFor(t.ticks)), t.note),
            .rest => |ticks| @memset(try pcm.addManyAsSlice(gpa, samplesFor(ticks)), 0),
            .wave => |w| voice.wave = w,
            .volume => |v| voice.volume = v,
            .repeat => |count| {
                if (depth == loops.len) return error.LoopOverflow;
                loops[depth] = .{ .resume_pc = pc, .remaining = count };
                depth += 1;
            },
            .end => {
                if (depth == 0) return error.LoopUnderflow;
                const top = &loops[depth - 1];
                top.remaining -|= 1;
                if (top.remaining > 0) pc = top.resume_pc else depth -= 1;
            },
        }
    }
    if (depth != 0) return error.UnclosedLoop;
    return pcm.toOwnedSlice(gpa);
}

// WAV + main
fn wavHeader(sample_count: usize) [44]u8 {
    const data_bytes: u32 = @intCast(sample_count * 2);
    var h: [44]u8 = undefined;
    @memcpy(h[0..4], "RIFF");
    std.mem.writeInt(u32, h[4..8], 36 + data_bytes, .little);
    @memcpy(h[8..16], "WAVEfmt ");
    // first chunk size
    std.mem.writeInt(u32, h[16..20], 16, .little);
    // PCM
    std.mem.writeInt(u16, h[20..22], 1, .little);
    // mono
    std.mem.writeInt(u16, h[22..24], 1, .little);
    std.mem.writeInt(u32, h[24..28], sample_rate, .little);
    // bps (bytes per second)
    std.mem.writeInt(u32, h[28..32], sample_rate * 2, .little);
    // bytes per frame
    std.mem.writeInt(u16, h[32..34], 2, .little);
    // bits per sample
    std.mem.writeInt(u16, h[34..36], 16, .little);
    @memcpy(h[36..40], "data");
    std.mem.writeInt(u32, h[40..44], data_bytes, .little);
    return h;
}

const score =
    \\; arepeggio, a bass note, a hi-hat, a saw lead
    \\wave square
    \\vol 9
    \\repeat 2
    \\ tone 60 1
    \\ tone 64 1
    \\ tone 67 1
    \\ tone 72 1
    \\end
    \\repeat 2
    \\ tone 62 1
    \\ tone 65 1
    \\ tone 69 1
    \\ tone 74 1
    \\end
    \\wave triangle
    \\vol 12
    \\tone 48 4
    \\tone 55 4
    \\wave noise
    \\vol 7
    \\repeat 3
    \\ tone 1 1
    \\ rest 1
    \\end
    \\wave saw
    \\vol 8
    \\tone 72 8
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const code = try assemble(gpa, score);
    defer gpa.free(code);
    const pcm = try render(gpa, code);
    defer gpa.free(pcm);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const w = &stdout.interface;
    try w.writeAll(&wavHeader(pcm.len));
    for (pcm) |s| try w.writeInt(i16, s, .little);
    try w.flush();

    const seconds = @as(f32, @floatFromInt(pcm.len)) / sample_rate;
    std.debug.print("{d} bytes of bytecode -> {d} samples ({d:.2} s)\n", .{ code.len, pcm.len, seconds });
}

// tests
test "assembler produces the bytes we expect" {
    const gpa = std.testing.allocator;
    const code = try assemble(gpa, "wave saw\nvol 15 ; loud\n\ntone 69 1\n");
    defer gpa.free(code);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 4, 15, 1, 69, 1 }, code);
}

test "one tick of A440 has the right length" {
    const gpa = std.testing.allocator;
    const code = try assemble(gpa, "tone 69 1");
    defer gpa.free(code);
    const pcm = try render(gpa, code);
    defer gpa.free(pcm);
    try std.testing.expectEqual(samples_per_tick, pcm.len);
}

test "garbage is an error, never a crash" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.BadOpcode, render(gpa, &.{0x77}));
    try std.testing.expectError(error.Truncated, render(gpa, &.{ 1, 60 }));

    // tone missing its length
    try std.testing.expectError(error.LoopUnderflow, render(gpa, &.{6}));
    try std.testing.expectError(error.UnknownMnemonic, assemble(gpa, "boop1"));
}

test "an error in the middle of rendering leaks nothing" {
    // Renders one tone (allocating), then fails on the unclosed loop.
    // std.testing.allocator fails this test if errdefer did not free the audio.
    try std.testing.expectError(error.UnclosedLoop, render(std.testing.allocator, &.{ 5, 2, 1, 60, 1 }));
}
