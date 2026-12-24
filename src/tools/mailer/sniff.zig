// Partial port of: github.com/gabriel-vasile/mimetype (missing: all but the common types below)
//! The MIME type of a file from its first bytes.
const std = @import("std");
const Bytes = []const u8;

const magic = [_]struct { Bytes, Bytes }{
    .{ "\x89PNG\r\n\x1a\n", "image/png" },
    .{ "\xff\xd8\xff", "image/jpeg" },
    .{ "GIF87a", "image/gif" },
    .{ "GIF89a", "image/gif" },
    .{ "BM", "image/bmp" },
    .{ "%PDF-", "application/pdf" },
    .{ "PK\x03\x04", "application/zip" },
    .{ "\x1f\x8b", "application/gzip" },
    .{ "7z\xbc\xaf\x27\x1c", "application/x-7z-compressed" },
    .{ "Rar!\x1a\x07", "application/x-rar-compressed" },
    .{ "OggS", "application/ogg" },
    .{ "ID3", "audio/mpeg" },
    .{ "\x00asm", "application/wasm" },
    .{ "SQLite format 3\x00", "application/vnd.sqlite3" },
    .{ "#!/bin/node", "text/javascript" },
    .{ "#!/usr/bin/node", "text/javascript" },
    .{ "#!/usr/bin/env node", "text/javascript" },
};

fn startsWithTag(data: Bytes, tag: Bytes) bool {
    return data.len > tag.len and std.ascii.startsWithIgnoreCase(data, tag) and (data[tag.len] == ' ' or data[tag.len] == '>');
}

/// `data` is the start of the file, the whole of it for a small one.
pub fn detect(data: Bytes) Bytes {
    for (magic) |entry| {
        if (std.mem.startsWith(u8, data, entry[0])) return entry[1];
    }
    if (data.len >= 12 and std.mem.startsWith(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    if (data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp")) return "video/mp4";
    for (data) |b| switch (b) {
        0...8, 11, 14...26, 28...31 => return "application/octet-stream",
        else => {},
    };
    const trimmed = std.mem.trimStart(u8, data, " \t\r\n\x0c");
    for ([_]Bytes{ "<!doctype html", "<html", "<head", "<body", "<script", "<div", "<p", "<table", "<a", "<h1" }) |tag| {
        if (startsWithTag(trimmed, tag)) return "text/html; charset=utf-8";
    }
    if (startsWithTag(trimmed, "<svg")) return "image/svg+xml";
    if (std.mem.startsWith(u8, trimmed, "<?xml")) return "text/xml; charset=utf-8";
    return "text/plain; charset=utf-8";
}
