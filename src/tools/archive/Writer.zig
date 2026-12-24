// Partial port of: archive/zip writer.go, struct.go (only what a backup needs: deflated files with data
// descriptors, zip64; missing: stored entries, directories, comments, the UTF-8 check)
//! A zip archive written in one pass: a file is streamed through deflate, and its size and checksum follow
//! its data. Only the central directory, one entry per file, is kept in memory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Compress = std.compress.flate.Compress;
const Bytes = []const u8;

const Writer = @This();

gpa: Allocator,
/// Names and entries.
arena: std.heap.ArenaAllocator,
out: *std.Io.File.Writer,
entries: std.ArrayList(Entry) = .empty,
/// Larger sizes, offsets and counts go into zip64 records. Tests lower them.
max32: u64 = std.math.maxInt(u32),
max16: u64 = std.math.maxInt(u16),

const Entry = struct {
    name: Bytes,
    mode: u32,
    time: u16,
    date: u16,
    mtime: u32,
    crc: u32,
    compressed: u64,
    size: u64,
    offset: u64,
};

/// Deflate with a data descriptor; the names are UTF-8.
const flags: u16 = 0x8 | 0x800;
const deflate: u16 = 8;
const version_unix: u16 = 3 << 8;
const version: u16 = 20;
const version_zip64: u16 = 45;
const buffer_size = 64 * 1024;

pub fn init(gpa: Allocator, out: *std.Io.File.Writer) Writer {
    return .{ .gpa = gpa, .arena = .init(gpa), .out = out };
}

pub fn deinit(w: *Writer) void {
    w.entries.deinit(w.gpa);
    w.arena.deinit();
}

fn int(w: *Writer, comptime T: type, value: u64) !void {
    try w.out.interface.writeInt(T, @truncate(value), .little);
}

/// The time and date of MS-DOS, which starts in 1980 and counts seconds in pairs.
fn dosTime(seconds: u32) struct { u16, u16 } {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    const time = @as(u16, clock.getHoursIntoDay()) << 11 | @as(u16, clock.getMinutesIntoHour()) << 5 |
        clock.getSecondsIntoMinute() / 2;
    const date = @as(u16, day.year -| 1980) << 9 | @as(u16, month.month.numeric()) << 5 | (@as(u16, month.day_index) + 1);
    return .{ time, date };
}

/// The extended timestamp, as Go writes it.
fn timestamp(w: *Writer, mtime: u32) !void {
    try w.int(u16, 0x5455);
    try w.int(u16, 5);
    try w.int(u8, 1);
    try w.int(u32, mtime);
}
const timestamp_size = 9;

/// Adds all of `source` as `name`, with forward slashes. `mode` is the Unix mode with the file type.
pub fn add(w: *Writer, name: Bytes, mode: u32, mtime_seconds: i64, source: *std.Io.Reader) !void {
    if (name.len > std.math.maxInt(u16)) return error.NameTooLong;
    const mtime = std.math.cast(u32, @max(mtime_seconds, 0)) orelse std.math.maxInt(u32);
    const time, const date = dosTime(mtime);
    var entry: Entry = .{
        .name = try w.arena.allocator().dupe(u8, name),
        .mode = mode,
        .time = time,
        .date = date,
        .mtime = mtime,
        .crc = 0,
        .compressed = 0,
        .size = 0,
        .offset = w.out.logicalPos(),
    };
    const out = &w.out.interface;
    try out.writeAll("PK\x03\x04");
    try w.int(u16, version);
    try w.int(u16, flags);
    try w.int(u16, deflate);
    try w.int(u16, entry.time);
    try w.int(u16, entry.date);
    // The checksum and sizes are in the descriptor.
    for (0..3) |_| try w.int(u32, 0);
    try w.int(u16, name.len);
    try w.int(u16, timestamp_size);
    try out.writeAll(name);
    try w.timestamp(mtime);

    const start = w.out.logicalPos();
    // The window of deflate and its tables are too large for a stack.
    const compressor = try w.gpa.create(Compress);
    defer w.gpa.destroy(compressor);
    const window = try w.gpa.alloc(u8, std.compress.flate.max_window_len);
    defer w.gpa.free(window);
    const chunk = try w.gpa.alloc(u8, buffer_size);
    defer w.gpa.free(chunk);
    compressor.* = try .init(out, window, .raw, .fastest);
    var crc: std.hash.Crc32 = .init();
    while (true) {
        const len = try source.readSliceShort(chunk);
        crc.update(chunk[0..len]);
        try compressor.writer.writeAll(chunk[0..len]);
        entry.size += len;
        if (len < chunk.len) break;
    }
    try compressor.finish();
    entry.crc = crc.final();
    entry.compressed = w.out.logicalPos() - start;

    try out.writeAll("PK\x07\x08");
    try w.int(u32, entry.crc);
    if (entry.compressed >= w.max32 or entry.size >= w.max32) {
        try w.int(u64, entry.compressed);
        try w.int(u64, entry.size);
    } else {
        try w.int(u32, entry.compressed);
        try w.int(u32, entry.size);
    }
    try w.entries.append(w.gpa, entry);
}

/// Writes the central directory and flushes.
pub fn finish(w: *Writer) !void {
    const out = &w.out.interface;
    const start = w.out.logicalPos();
    for (w.entries.items) |e| {
        const large = e.compressed >= w.max32 or e.size >= w.max32 or e.offset >= w.max32;
        const needed = if (large) version_zip64 else version;
        try out.writeAll("PK\x01\x02");
        try w.int(u16, version_unix | needed);
        try w.int(u16, needed);
        try w.int(u16, flags);
        try w.int(u16, deflate);
        try w.int(u16, e.time);
        try w.int(u16, e.date);
        try w.int(u32, e.crc);
        try w.int(u32, if (large) std.math.maxInt(u32) else e.compressed);
        try w.int(u32, if (large) std.math.maxInt(u32) else e.size);
        try w.int(u16, e.name.len);
        try w.int(u16, timestamp_size + @as(u64, if (large) 28 else 0));
        // Comment length, disk number, internal attributes.
        for (0..3) |_| try w.int(u16, 0);
        // The Unix mode, and the read only bit of MS-DOS.
        try w.int(u32, @as(u64, e.mode) << 16 | @intFromBool(e.mode & 0o200 == 0));
        try w.int(u32, if (large) std.math.maxInt(u32) else e.offset);
        try out.writeAll(e.name);
        if (large) {
            try w.int(u16, 1);
            try w.int(u16, 24);
            try w.int(u64, e.size);
            try w.int(u64, e.compressed);
            try w.int(u64, e.offset);
        }
        try w.timestamp(e.mtime);
    }
    const end = w.out.logicalPos();
    const count: u64 = w.entries.items.len;
    const size = end - start;
    const large = count >= w.max16 or size >= w.max32 or start >= w.max32;
    if (large) {
        try out.writeAll("PK\x06\x06");
        try w.int(u64, 44);
        try w.int(u16, version_zip64);
        try w.int(u16, version_zip64);
        try w.int(u32, 0);
        try w.int(u32, 0);
        try w.int(u64, count);
        try w.int(u64, count);
        try w.int(u64, size);
        try w.int(u64, start);
        try out.writeAll("PK\x06\x07");
        try w.int(u32, 0);
        try w.int(u64, end);
        try w.int(u32, 1);
    }
    try out.writeAll("PK\x05\x06");
    try w.int(u32, 0);
    try w.int(u16, if (large) std.math.maxInt(u16) else count);
    try w.int(u16, if (large) std.math.maxInt(u16) else count);
    try w.int(u32, if (large) std.math.maxInt(u32) else size);
    try w.int(u32, if (large) std.math.maxInt(u32) else start);
    try w.int(u16, 0);
    try out.flush();
}
