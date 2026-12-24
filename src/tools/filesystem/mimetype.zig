// Partial port of: github.com/gabriel-vasile/mimetype v1.4.16 (MIT, Copyright (c) 2018 Gabriel Vasile) tree.go, mime.go,
// internal/magic, internal/charset (missing: the types listed below the table)
//! The type of a file, told by its first bytes. The types are a tree: a child is a more exact kind of its parent,
//! and the first child that matches wins, so the order in the table matters.
const std = @import("std");
const Bytes = []const u8;

/// How much of a file is looked at.
pub const read_limit = 4096;

pub const Found = struct {
    /// With "; charset=..." for texts.
    mime: Bytes,
    /// With the dot, or "".
    extension: Bytes,
    aliases: []const Bytes = &.{},

    /// `MIME.Is`: parameters do not count.
    pub fn is(found: Found, expected: Bytes) bool {
        const want = essence(expected);
        if (std.ascii.eqlIgnoreCase(want, essence(found.mime))) return true;
        for (found.aliases) |alias| if (std.ascii.eqlIgnoreCase(want, alias)) return true;
        return false;
    }

    fn essence(mime: Bytes) Bytes {
        return std.mem.trim(u8, mime[0 .. std.mem.findScalar(u8, mime, ';') orelse mime.len], " \t");
    }
};

/// The type of the content that starts with `head`: its first `read_limit` bytes, or all of it when shorter.
/// Does not allocate; the result is made of constants.
pub fn detect(head: Bytes) Found {
    const in = head[0..@min(head.len, read_limit)];
    const truncated = head.len >= read_limit;
    var node: *const Type = &root;
    next: while (true) {
        for (node.children) |*child| {
            if (child.match.matches(in, truncated)) {
                node = child;
                continue :next;
            }
        }
        break;
    }
    const mime = switch (node.charset) {
        .none => node.mime,
        inline else => |kind| withCharset(kind, charsetOf(kind, in[0..@min(in.len, 1024)])),
    };
    return .{ .mime = mime, .extension = node.extension, .aliases = node.aliases };
}

const Charset = enum { none, plain, html, xml };
const Encoding = enum { unknown, @"utf-8", @"utf-16be", @"utf-16le", @"utf-32be", @"utf-32le", @"iso-8859-1", @"windows-1252" };

fn withCharset(comptime kind: Charset, encoding: Encoding) Bytes {
    const mime = switch (kind) {
        .none, .plain => "text/plain",
        .html => "text/html",
        .xml => "text/xml",
    };
    return switch (encoding) {
        .unknown => mime,
        inline else => |e| mime ++ "; charset=" ++ @tagName(e),
    };
}

fn charsetOf(comptime kind: Charset, in: Bytes) Encoding {
    if (bom(in)) |encoding| return encoding;
    const declared: ?Encoding = switch (kind) {
        .html => declaredCharset(in, "<meta", "charset="),
        .xml => declaredCharset(in, "<?xml", "encoding="),
        else => null,
    };
    return declared orelse plainCharset(in);
}

fn bom(in: Bytes) ?Encoding {
    const marks = [_]struct { Bytes, Encoding }{
        .{ "\xEF\xBB\xBF", .@"utf-8" },        .{ "\x00\x00\xFE\xFF", .@"utf-32be" },
        .{ "\xFF\xFE\x00\x00", .@"utf-32le" }, .{ "\xFE\xFF", .@"utf-16be" },
        .{ "\xFF\xFE", .@"utf-16le" },
    };
    for (marks) |mark| if (std.mem.startsWith(u8, in, mark[0])) return mark[1];
    return null;
}

/// The charset that a `<meta>` tag or the XML declaration names, when it is one that is known here.
fn declaredCharset(in: Bytes, tag: Bytes, attribute: Bytes) ?Encoding {
    var at = std.ascii.findIgnoreCase(in, tag) orelse return null;
    at = std.ascii.findIgnoreCasePos(in, at, attribute) orelse return null;
    const value = std.mem.trimStart(u8, in[at + attribute.len ..], "\"' ");
    for (std.enums.values(Encoding)) |encoding| {
        if (encoding != .unknown and std.ascii.startsWithIgnoreCase(value, @tagName(encoding))) return encoding;
    }
    return null;
}

fn plainCharset(in: Bytes) Encoding {
    if (in.len == 0) return .unknown;
    // A rune that was cut at the end does not count.
    var content = in;
    var i = in.len;
    while (i > 0 and i + 4 > in.len + 1) {
        i -= 1;
        if (in[i] < 0x80) break;
        if (in[i] & 0xC0 != 0x80) {
            content = in[0..i];
            break;
        }
    }
    if (std.unicode.utf8ValidateSlice(content)) return .@"utf-8";
    var windows = false;
    for (in) |c| {
        if ((c < 0x20 and std.mem.findScalar(u8, "\x07\x08\t\n\x0c\r\x1b", c) == null) or c == 0x7F) return .unknown;
        if (c >= 0x80 and c <= 0x9F) windows = true;
    }
    return if (windows) .@"windows-1252" else .@"iso-8859-1";
}

const Match = union(enum) {
    any,
    /// One of these at the start.
    prefix: []const Bytes,
    at: struct { usize, Bytes },
    /// "RIFF", four bytes of length, then this.
    riff: Bytes,
    /// An ISO media file of one of these brands.
    brand: []const Bytes,
    /// A zip whose first file is "mimetype" with this content.
    zip_type: Bytes,
    /// A zip with a folder of this name among its first files (Microsoft Office).
    office: Bytes,
    check: *const fn (in: Bytes, truncated: bool) bool,

    fn matches(match: Match, in: Bytes, truncated: bool) bool {
        return switch (match) {
            .any => true,
            .prefix => |all| for (all) |one| {
                if (std.mem.startsWith(u8, in, one)) break true;
            } else false,
            .at => |x| hasAt(in, x[0], x[1]),
            .riff => |kind| std.mem.startsWith(u8, in, "RIFF") and hasAt(in, 8, kind),
            .brand => |all| hasAt(in, 4, "ftyp") and for (all) |one| {
                if (hasAt(in, 8, one)) break true;
            } else false,
            .zip_type => |kind| hasAt(in, 30, "mimetype") and hasAt(in, 38, kind),
            .office => |folder| zipOffice(in, folder),
            .check => |f| f(in, truncated),
        };
    }
};

fn hasAt(in: Bytes, offset: usize, bytes: Bytes) bool {
    return in.len >= offset and std.mem.startsWith(u8, in[offset..], bytes);
}

/// The names of the files of a zip, as far as `in` has them.
const ZipNames = struct {
    rest: Bytes,

    fn next(it: *ZipNames) ?Bytes {
        const start = std.mem.find(u8, it.rest, "PK\x03\x04") orelse return null;
        const header = it.rest[start..];
        if (header.len < 30) return null;
        const len = std.mem.readInt(u16, header[26..28], .little);
        it.rest = header[30..];
        if (it.rest.len < len or len == 0) return null;
        return it.rest[0..len];
    }
};

fn zipOffice(in: Bytes, folder: Bytes) bool {
    var names: ZipNames = .{ .rest = in };
    var first = true;
    var seen: usize = 0;
    while (names.next()) |name| : (first = false) {
        if (seen == 100) break;
        seen += 1;
        if (std.mem.startsWith(u8, name, folder)) return true;
        if (first and !std.mem.eql(u8, name, "[Content_Types].xml")) {
            for ([_]Bytes{ "_rels/", "docProps/", "customXml/", "[trash]/" }) |known| {
                if (std.mem.startsWith(u8, name, known)) break;
            } else return false;
        }
    }
    return false;
}

fn jar(in: Bytes, _: bool) bool {
    var names: ZipNames = .{ .rest = in };
    const name = names.next() orelse return false;
    return std.mem.eql(u8, name, "META-INF/") or std.mem.eql(u8, name, "META-INF/MANIFEST.MF");
}

fn bmp(in: Bytes, _: bool) bool {
    if (in.len < 18 or !std.mem.startsWith(u8, in, "BM")) return false;
    const header = std.mem.readInt(u32, in[14..18], .little);
    return std.mem.findScalar(u32, &.{ 16, 24, 40, 48, 52, 56, 64, 108, 124 }, header) != null;
}

fn tar(in: Bytes, _: bool) bool {
    if (in.len < 512) return false;
    if (std.mem.find(u8, in[0..100], "/gpkg-1\x00") != null) return false;
    const field = std.mem.trim(u8, in[148..156], " \x00");
    const recorded = std.fmt.parseInt(i32, field, 8) catch return false;
    var unsigned: i32 = 0;
    var signed: i32 = 0;
    for (in[0..512], 0..) |c, i| {
        const byte: u8 = if (i >= 148 and i < 156) ' ' else c;
        unsigned += byte;
        signed += @as(i8, @bitCast(byte));
    }
    return recorded == unsigned or recorded == signed;
}

fn pdf(in: Bytes, _: bool) bool {
    return std.mem.find(u8, in[0..@min(in.len, 1024)], "%PDF-") != null;
}

/// ID3v2, or a frame header right at the start. Go also searches the rest for a frame.
fn mp3(in: Bytes, _: bool) bool {
    if (in.len >= 10 and std.mem.startsWith(u8, in, "ID3")) {
        if (in[3] >= 2 and in[3] <= 4 and in[4] == 0 and in[5] & 0x0F == 0 and (in[6] | in[7] | in[8] | in[9]) & 0x80 == 0 and
            (in[6] | in[7] | in[8] | in[9]) != 0) return true;
    }
    if (in.len < 3) return false;
    return switch (std.mem.readInt(u16, in[0..2], .big) & 0xFFFE) {
        0xFFFA, 0xFFF2, 0xFFE2, 0xFFFC, 0xFFF4, 0xFFF5 => true,
        else => false,
    };
}

fn mp4(in: Bytes, _: bool) bool {
    return in.len >= 12 and in[0] == 0 and hasAt(in, 4, "ftyp");
}

fn quickTime(in: Bytes, _: bool) bool {
    if (in.len < 12) return false;
    if (hasAt(in, 4, "ftypqt  ") or hasAt(in, 4, "ftypmoov")) return in[0] == 0;
    for ([_]Bytes{ "moov\x00", "mdat\x00", "free\x00", "skip\x00", "pnot\x00" }) |atom| if (hasAt(in, 4, atom)) return true;
    return std.mem.startsWith(u8, in, "\x00\x00\x00\x08wide");
}

fn matroska(in: Bytes, kind: Bytes) bool {
    if (!std.mem.startsWith(u8, in, "\x1A\x45\xDF\xA3")) return false;
    const found = std.mem.find(u8, in, "\x42\x82") orelse return false;
    var i = found + 2;
    if (found == 0 or i >= in.len) return false;
    var mask: u8 = 128;
    var width: usize = 1;
    while (width < 8 and in[i] & mask == 0) : (width += 1) mask >>= 1;
    i += width;
    return hasAt(in, i, kind);
}

fn webm(in: Bytes, _: bool) bool {
    return matroska(in, "webm");
}

fn mkv(in: Bytes, _: bool) bool {
    return matroska(in, "matroska");
}

fn oggAudio(in: Bytes, _: bool) bool {
    if (in.len < 37) return false;
    for ([_]Bytes{ "\x7fFLAC", "\x01vorbis", "OpusHead", "Speex   " }) |sig| if (hasAt(in, 28, sig)) return true;
    return false;
}

fn oggVideo(in: Bytes, _: bool) bool {
    if (in.len < 37) return false;
    for ([_]Bytes{ "\x80theora", "fishead\x00", "\x01video\x00\x00\x00" }) |sig| if (hasAt(in, 28, sig)) return true;
    return false;
}

fn text(in: Bytes, _: bool) bool {
    if (bom(in) != null) return true;
    for (in) |c| if (c <= 0x08 or c == 0x0B or (c >= 0x0E and c <= 0x1A) or (c >= 0x1C and c <= 0x1F)) return false;
    return true;
}

const whitespace = " \t\r\n\x0c";

/// The text without a byte order mark and leading space.
fn markupStart(in: Bytes) Bytes {
    const rest = if (std.mem.startsWith(u8, in, "\xEF\xBB\xBF")) in[3..] else in;
    return std.mem.trimStart(u8, rest, whitespace);
}

/// One of the tags, in any case, followed by a space or ">".
fn tagged(in: Bytes, tags: []const Bytes) bool {
    const start = markupStart(in);
    for (tags) |tag| {
        if (start.len > tag.len and std.ascii.startsWithIgnoreCase(start, tag) and (start[tag.len] == ' ' or start[tag.len] == '>')) return true;
    }
    return false;
}

fn html(in: Bytes, _: bool) bool {
    return tagged(in, &.{
        "<!DOCTYPE HTML", "<HTML", "<HEAD", "<SCRIPT", "<IFRAME", "<H1", "<DIV", "<FONT", "<TABLE", "<A", "<STYLE", "<TITLE",
        "<B",             "<BODY", "<BR",   "<P",      "<!--",
    });
}

fn xml(in: Bytes, _: bool) bool {
    return tagged(in, &.{"<?xml"});
}

fn svg(in: Bytes, _: bool) bool {
    var rest = std.mem.trimStart(u8, in, whitespace);
    if (std.mem.startsWith(u8, rest, "<?xml")) {
        const end = std.mem.findScalar(u8, rest, '>') orelse rest.len;
        return std.mem.find(u8, rest[0..end], "version") != null and std.mem.find(u8, rest, "<svg") != null;
    }
    while (std.mem.startsWith(u8, rest, "<!--")) {
        const end = std.mem.find(u8, rest, "-->") orelse return false;
        rest = std.mem.trimStart(u8, rest[end + 3 ..], whitespace);
    }
    if (!std.mem.startsWith(u8, rest, "<svg")) return false;
    const tag = rest[0 .. std.mem.findScalar(u8, rest, '>') orelse rest.len];
    return std.mem.find(u8, tag, "xmlns=\"http://www.w3.org/2000/svg\"") != null or
        std.mem.find(u8, tag, "xmlns='http://www.w3.org/2000/svg'") != null;
}

/// An object or array. Of a cut off file, only what is there has to be right.
fn jsonText(in: Bytes, truncated: bool) bool {
    const start = std.mem.trimStart(u8, in, whitespace);
    if (start.len == 0 or (start[0] != '{' and start[0] != '[')) return false;
    // The scanner only needs one bit for each open bracket, and grows that list by doubling.
    var memory: [4 * read_limit / 8]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var scanner: std.json.Scanner = .initStreaming(fixed.allocator());
    defer scanner.deinit();
    scanner.feedInput(in);
    if (!truncated) scanner.endInput();
    while (true) {
        const token = scanner.next() catch |err| return truncated and err == error.BufferUnderrun;
        if (token == .end_of_document) return true;
    }
}

/// The number of fields of each line, at least two and the same on all lines, on two lines or more.
fn separated(in: Bytes, truncated: bool, comma: u8) bool {
    var rest = in;
    var header: usize = 0;
    var lines: usize = 0;
    while (lines < 10) {
        const count = countFields(&rest, comma);
        if (header == 0) {
            if (count < 2) return false;
            header = count;
        } else if (count == 0) break else if (count != header) {
            // The last line of a cut off file may be incomplete.
            if (truncated and count < header and rest.len == 0) break;
            return false;
        }
        lines += 1;
    }
    return lines >= 2;
}

/// The fields of the next line that is not empty or a "#" comment; 0 at the end. Quoted fields may span lines.
fn countFields(rest: *Bytes, comma: u8) usize {
    while (rest.len > 0 and (rest.*[0] == '\n' or rest.*[0] == '\r' or rest.*[0] == '#')) {
        const end = if (std.mem.findScalar(u8, rest.*, '\n')) |i| i + 1 else rest.len;
        rest.* = rest.*[end..];
    }
    if (rest.len == 0) return 0;
    var count: usize = 1;
    var quoted = false;
    var field_start = true;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const c = rest.*[i];
        if (quoted) {
            if (c != '"') continue;
            if (i + 1 < rest.len and rest.*[i + 1] == '"') i += 1 else quoted = false;
        } else if (c == '\n') {
            i += 1;
            break;
        } else if (c == '"' and field_start) {
            quoted = true;
        } else if (c == comma) {
            count += 1;
            field_start = true;
            continue;
        }
        field_start = false;
    }
    rest.* = rest.*[i..];
    return count;
}

fn csv(in: Bytes, truncated: bool) bool {
    return separated(in, truncated, ',');
}

fn tsv(in: Bytes, truncated: bool) bool {
    return separated(in, truncated, '\t');
}

const Type = struct {
    mime: Bytes,
    extension: Bytes,
    match: Match,
    aliases: []const Bytes = &.{},
    charset: Charset = .none,
    children: []const Type = &.{},
};

fn t(mime: Bytes, extension: Bytes, match: Match) Type {
    return .{ .mime = mime, .extension = extension, .match = match };
}

fn magic(mime: Bytes, extension: Bytes, prefix: []const Bytes) Type {
    return t(mime, extension, .{ .prefix = prefix });
}

const zip_children = [_]Type{
    t("application/vnd.openxmlformats-officedocument.wordprocessingml.document", ".docx", .{ .office = "word/" }),
    t("application/vnd.openxmlformats-officedocument.presentationml.presentation", ".pptx", .{ .office = "ppt/" }),
    t("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", ".xlsx", .{ .office = "xl/" }),
    t("application/epub+zip", ".epub", .{ .zip_type = "application/epub+zip" }),
    .{ .mime = "application/java-archive", .extension = ".jar", .match = .{ .check = jar }, .aliases = &.{ "application/jar", "application/jar-archive", "application/x-java-archive" } },
    t("application/vnd.oasis.opendocument.text", ".odt", .{ .zip_type = "application/vnd.oasis.opendocument.text" }),
    t("application/vnd.oasis.opendocument.spreadsheet", ".ods", .{ .zip_type = "application/vnd.oasis.opendocument.spreadsheet" }),
    t("application/vnd.oasis.opendocument.presentation", ".odp", .{ .zip_type = "application/vnd.oasis.opendocument.presentation" }),
};

const mp4_children = [_]Type{
    t("image/avif", ".avif", .{ .brand = &.{ "avif", "avis" } }),
    .{ .mime = "video/3gpp", .extension = ".3gp", .match = .{ .brand = &.{ "3gp1", "3gp2", "3gp3", "3gp4", "3gp5", "3gp6", "3gp7", "3gs7", "3ge6", "3ge7", "3gg6" } }, .aliases = &.{ "video/3gp", "audio/3gpp" } },
    .{ .mime = "audio/mp4", .extension = ".mp4", .match = .{ .brand = &.{ "F4A ", "F4B ", "M4B ", "M4P ", "MSNV", "NDAS" } }, .aliases = &.{"audio/x-mp4a"} },
    t("audio/x-m4a", ".m4a", .{ .brand = &.{"M4A "} }),
    t("video/x-m4v", ".m4v", .{ .brand = &.{ "M4V ", "M4VH", "M4VP" } }),
    t("image/heic", ".heic", .{ .brand = &.{ "heic", "heix" } }),
    t("image/heic-sequence", ".heic", .{ .brand = &.{ "hevc", "hevx" } }),
    t("image/heif", ".heif", .{ .brand = &.{ "mif1", "heim", "heis", "avic" } }),
    t("image/heif-sequence", ".heif", .{ .brand = &.{ "msf1", "hevm", "hevs", "avcs" } }),
};

const text_children = [_]Type{
    t("image/svg+xml", ".svg", .{ .check = svg }),
    .{ .mime = "text/html", .extension = ".html", .match = .{ .check = html }, .charset = .html },
    .{ .mime = "text/xml", .extension = ".xml", .match = .{ .check = xml }, .charset = .xml, .aliases = &.{"application/xml"} },
    t("application/json", ".json", .{ .check = jsonText }),
    .{ .mime = "text/rtf", .extension = ".rtf", .match = .{ .prefix = &.{"{\\rtf"} }, .aliases = &.{"application/rtf"} },
    t("text/csv", ".csv", .{ .check = csv }),
    t("text/tab-separated-values", ".tsv", .{ .check = tsv }),
};

/// Go's order, without: xpm, fdf, ole (doc, xls, ppt, msi), ps, psd, p7s, jxl, jp2, jpx, jpm, jxs, exe, elf, ar,
/// xar, fits, lotus, midi, ape, musepack, amr, aiff, au, mpeg, flv, asf, aac, voc, m3u, rmvb, class, swf, crx, ttc,
/// eot, shp, dbf, dcm, djvu, mobi, lit, bpg, cbor, dwg, nes, lnk, macho, qcp, icns, hdr, marc, access, zstd, cab,
/// rpm, lzip, torrent, cpio, tzif, xcf, gimp, glb, jxr, parquet, onenote, chm, wpd, dxf, grib, zlib, inf, hlp,
/// bufr, pyc, pcap; of zip: apk, odg, odf, odc, sxc, kmz, visio; of png: apng; of mp4: 3g2, mqv, mj2, dvb; of
/// text: php, js, lua, perl, python, ruby, ndjson, srt, tcl, vcard, icalendar, warc, vtt, shell, netpbm, rfc822,
/// gedcom, and the kinds of xml and json.
const root: Type = .{ .mime = "application/octet-stream", .extension = "", .match = .any, .children = &.{
    magic("application/x-7z-compressed", ".7z", &.{"7z\xBC\xAF\x27\x1C"}),
    .{ .mime = "application/zip", .extension = ".zip", .match = .{ .prefix = &.{ "PK\x03\x04", "PK\x05\x06", "PK\x07\x08" } }, .aliases = &.{ "application/x-zip", "application/x-zip-compressed" }, .children = &zip_children },
    .{ .mime = "application/pdf", .extension = ".pdf", .match = .{ .check = pdf }, .aliases = &.{"application/x-pdf"} },
    .{ .mime = "application/ogg", .extension = ".ogg", .match = .{ .prefix = &.{"OggS\x00"} }, .aliases = &.{"application/x-ogg"}, .children = &.{
        t("audio/ogg", ".oga", .{ .check = oggAudio }),
        t("video/ogg", ".ogv", .{ .check = oggVideo }),
    } },
    magic("image/png", ".png", &.{"\x89PNG\r\n\x1a\n"}),
    magic("image/jpeg", ".jpg", &.{"\xFF\xD8\xFF"}),
    magic("image/gif", ".gif", &.{ "GIF87a", "GIF89a" }),
    t("image/webp", ".webp", .{ .riff = "WEBP" }),
    t("application/x-tar", ".tar", .{ .check = tar }),
    magic("application/x-bzip2", ".bz2", &.{"BZh"}),
    magic("image/tiff", ".tiff", &.{ "II\x2A\x00", "MM\x00\x2A" }),
    .{ .mime = "image/bmp", .extension = ".bmp", .match = .{ .check = bmp }, .aliases = &.{ "image/x-bmp", "image/x-ms-bmp" } },
    magic("image/x-icon", ".ico", &.{ "\x00\x00\x01\x00", "\x00\x00\x02\x00" }),
    magic("audio/flac", ".flac", &.{"fLaC\x00\x00\x00\x22"}),
    .{ .mime = "audio/wav", .extension = ".wav", .match = .{ .riff = "WAVE" }, .aliases = &.{ "audio/x-wav", "audio/vnd.wave", "audio/wave" } },
    t("video/quicktime", ".mov", .{ .check = quickTime }),
    .{ .mime = "video/mp4", .extension = ".mp4", .match = .{ .check = mp4 }, .children = &mp4_children },
    .{ .mime = "video/webm", .extension = ".webm", .match = .{ .check = webm }, .aliases = &.{"audio/webm"} },
    .{ .mime = "video/x-msvideo", .extension = ".avi", .match = .{ .riff = "AVI LIST" }, .aliases = &.{ "video/avi", "video/msvideo" } },
    .{ .mime = "video/matroska", .extension = ".mkv", .match = .{ .check = mkv }, .aliases = &.{"video/x-matroska"} },
    magic("application/gzip", ".gz", &.{"\x1f\x8b"}),
    .{ .mime = "font/ttf", .extension = ".ttf", .match = .{ .prefix = &.{"\x00\x01\x00\x00"} }, .aliases = &.{ "font/sfnt", "application/x-font-ttf", "application/font-sfnt" } },
    magic("font/woff", ".woff", &.{"wOFF"}),
    magic("font/woff2", ".woff2", &.{"wOF2"}),
    magic("font/otf", ".otf", &.{"OTTO\x00"}),
    magic("application/wasm", ".wasm", &.{"\x00asm"}),
    .{ .mime = "application/vnd.rar", .extension = ".rar", .match = .{ .prefix = &.{ "Rar!\x1A\x07\x00", "Rar!\x1A\x07\x01\x00" } }, .aliases = &.{ "application/x-rar-compressed", "application/x-rar" } },
    .{ .mime = "application/vnd.sqlite3", .extension = ".sqlite", .match = .{ .prefix = &.{"SQLite format 3\x00"} }, .aliases = &.{"application/x-sqlite3"} },
    magic("application/x-xz", ".xz", &.{"\xFD7zXZ\x00"}),
    .{ .mime = "audio/mpeg", .extension = ".mp3", .match = .{ .check = mp3 }, .aliases = &.{ "audio/x-mpeg", "audio/mp3" } },
    .{ .mime = "text/plain", .extension = ".txt", .match = .{ .check = text }, .charset = .plain, .children = &text_children },
} };

const testing = std.testing;

test "detect common types" {
    const cases = [_]struct { Bytes, Bytes, Bytes }{
        .{ "", "text/plain", ".txt" },
        .{ "abc", "text/plain; charset=utf-8", ".txt" },
        .{ "\xEF\xBB\xBFabc", "text/plain; charset=utf-8", ".txt" },
        .{ "caf\xe9 au lait", "text/plain; charset=iso-8859-1", ".txt" },
        .{ "\x00\x01\x02\x03", "application/octet-stream", "" },
        .{ "\x89PNG\r\n\x1a\nrest", "image/png", ".png" },
        .{ "\xFF\xD8\xFF\xE0", "image/jpeg", ".jpg" },
        .{ "GIF89a...", "image/gif", ".gif" },
        .{ "RIFF\x10\x00\x00\x00WEBPVP8 ", "image/webp", ".webp" },
        .{ "%PDF-1.7\n", "application/pdf", ".pdf" },
        .{ "PK\x03\x04\x14\x00", "application/zip", ".zip" },
        .{ "PK\x03\x04" ++ @as([22]u8, @splat(0)) ++ "\x05\x00\x00\x00word/", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", ".docx" },
        .{ "\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00", "video/mp4", ".mp4" },
        .{ "\x00\x00\x00\x18ftypavif\x00\x00\x00\x00", "image/avif", ".avif" },
        .{ "\x1f\x8b\x08", "application/gzip", ".gz" },
        .{ "<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>", "image/svg+xml", ".svg" },
        .{ "<!DOCTYPE html><html></html>", "text/html; charset=utf-8", ".html" },
        .{ "<?xml version=\"1.0\"?><a/>", "text/xml; charset=utf-8", ".xml" },
        .{ "{\"a\":[1,2]}", "application/json", ".json" },
        .{ "{\"a\":1} x", "text/plain; charset=utf-8", ".txt" },
        .{ "a,b,c\n1,\"2\n,\",3\n", "text/csv", ".csv" },
        .{ "a\tb\n1\t2\n", "text/tab-separated-values", ".tsv" },
    };
    for (cases) |case| {
        const found = detect(case[0]);
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], found.mime });
        try testing.expectEqualStrings(case[1], found.mime);
        try testing.expectEqualStrings(case[2], found.extension);
    }
    try testing.expect(detect("abc").is("text/plain"));
    try testing.expect(detect("RIFF\x00\x00\x00\x00WAVE").is("audio/x-wav"));
    try testing.expect(!detect("abc").is("b"));
    var long: [read_limit + 10]u8 = @splat(' ');
    long[0] = '[';
    try testing.expectEqualStrings("application/json", detect(&long).mime);
}
