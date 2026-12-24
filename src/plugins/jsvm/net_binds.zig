// Partial port of: plugins/jsvm/binds.go (BindHTTP, BindFilesystem, BindMails; missing: full reader methods; Go gives
// `expires` of a cookie as a time, here it is the text as written)
//! `$http`, `FormData`, `$filesystem` and `$mails`. Their functions are methods of one hidden object whose target is
//! the `State`, so they find the classes without a global.
const std = @import("std");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const form_data = @import("form_data.zig");
const json = @import("../../tools/json.zig");
const File = @import("../../tools/filesystem/file.zig");
const Filesystem = @import("../../tools/filesystem/Filesystem.zig");
const api = @import("../../tools/net/client.zig");
const values = @import("../../core/value.zig");
const Record = @import("../../core/Record.zig");
const App = @import("../../core/App.zig");
const send = @import("../../mails/send.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The most of an answer that `$http.send` keeps. Go has no limit.
const max_response = 32 << 20;

/// A filesystem of a script, null once closed. The script closes it, as with Go's.
const Storage = struct {
    fs: ?Filesystem,
    files: Engine.Class(File),

    pub fn release(storage: *Storage) void {
        if (storage.fs) |*fs| fs.close();
        storage.fs = null;
    }
};

const worker = @import("../../tools/worker.zig");
const rooted = @import("rooted.zig");

const Root = struct {
    dir: ?std.Io.Dir,
    io: std.Io,
    path: Bytes,

    pub fn release(root: *Root) void {
        if (root.dir) |dir| dir.close(root.io);
        root.dir = null;
    }
    fn close(root: *Root, _: *Call) void {
        root.release();
    }
    fn fs(root: *Root, call: *Call) !Value {
        if (root.dir == null) return error.Closed;
        return call.engine.dup(call.this);
    }
    fn name(root: *Root, _: *Call) !Bytes {
        if (root.dir == null) return error.Closed;
        return root.path;
    }
    fn open(root: *Root, call: *Call, path: Bytes) !Value {
        const dir = root.dir orelse return error.Closed;
        const pool = worker.io(root.io);
        var task = try pool.concurrent(rooted.open, .{ call.arena, root.io, dir, path });
        return wrapReader(call, try task.await(pool));
    }
};

fn openDirFile(io: std.Io, dir: Bytes, path: Bytes) !std.Io.File {
    if (dir.len == 0 or !std.unicode.utf8ValidateSlice(path) or !@import("../../tools/router/static.zig").valid(path)) return error.InvalidPath;
    const root = try directory(io, dir);
    defer root.close(io);
    return root.openFile(io, path, .{});
}

pub fn dirFile(call: *Call, dir: Bytes, path: Bytes) !Value {
    const io = bindings.State.of(call.engine).io;
    const pool = worker.io(io);
    var task = try pool.concurrent(openDirFile, .{ io, dir, path });
    return wrapReader(call, try task.await(pool));
}

fn wrapReader(call: *Call, file: std.Io.File) !Value {
    const io = bindings.State.of(call.engine).io;
    errdefer file.close(io);
    const arena = handlerArena(call);
    const reader = try arena.create(Reader);
    reader.* = .{ .local = file.reader(io, try arena.alloc(u8, 8192)) };
    return call.engine.wrapResource(bindings.State.of(call.engine).net.classes.reader, reader);
}

// Closing Storage closes its local directory only. Local readers own their
// file descriptor and S3 readers reference the handler arena's client.
const Reader = union(enum) {
    local: std.Io.File.Reader,
    stored: Filesystem.Reader,
    file: struct { content: File.Content, io: std.Io },
    closed,

    pub fn release(reader: *Reader) void {
        switch (reader.*) {
            .local => |*local_reader| local_reader.file.close(local_reader.io),
            .stored => |*stored| stored.close(),
            .file => |*opened| opened.content.close(opened.io),
            .closed => return,
        }
        reader.* = .closed;
    }
    fn close(reader: *Reader, _: *Call) void {
        reader.release();
    }
    fn interface(reader: *Reader) !*std.Io.Reader {
        return switch (reader.*) {
            .local => |*local_reader| &local_reader.interface,
            .stored => |*stored| stored.interface(),
            .file => |*opened| opened.content.reader(),
            .closed => return error.Closed,
        };
    }
    fn read(reader: *Reader, arena: Allocator, limit: usize) !Bytes {
        const source = try reader.interface();
        var out: std.Io.Writer.Allocating = .init(arena);
        while (out.written().len < limit) {
            _ = source.stream(&out.writer, .limited(limit - out.written().len)) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
        }
        return out.written();
    }
};

/// Borrowed while the native call holds the script object.
pub fn readerOf(call: *Call, value: Value) !?*std.Io.Reader {
    const reader = try call.engine.unwrap(bindings.State.of(call.engine).net.classes.reader, value) orelse return null;
    return try reader.interface();
}

pub fn readValue(call: *Call, value: Value, max: i64) !?Bytes {
    const base = bindings.State.of(call.engine);
    const reader = try call.engine.unwrap(base.net.classes.reader, value) orelse return null;
    const limit = std.math.cast(usize, if (max == 0) 16 << 20 else @max(max, 0)) orelse return error.TooLarge;
    const pool = worker.io(base.io);
    var task = try pool.concurrent(Reader.read, .{ reader, call.arena, limit });
    return try task.await(pool);
}

fn directory(io: std.Io, path: Bytes) !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{});
}

pub fn openRoot(call: *Call, path: Bytes) !Value {
    const base = bindings.State.of(call.engine);
    const root = try base.arena.create(Root);
    const owned = try base.arena.dupe(u8, path);
    const pool = worker.io(base.io);
    var task = try pool.concurrent(directory, .{ base.io, path });
    root.* = .{ .io = base.io, .path = owned, .dir = try task.await(pool) };
    errdefer root.release();
    return call.engine.wrapResource(base.net.classes.root, root);
}

/// Once for each engine. It must not move.
pub const State = struct {
    classes: Classes = undefined,

    pub fn init(state: *State, engine: *Engine) !void {
        state.classes = .{
            .root = try engine.defineClass(Root, "Root"),
            .reader = try engine.defineClass(Reader, "Reader"),
            .net = try engine.defineClass(State, "Net"),
            .file = try engine.defineClass(File, "File"),
            .file_reader = try engine.defineClass(FileReader, "FileReader"),
            .filesystem = try engine.defineClass(Storage, "Filesystem"),
        };
        try engine.method(state.classes.root, "open", Root.open);
        try engine.method(state.classes.root, "fs", Root.fs);
        try engine.method(state.classes.root, "name", Root.name);
        try engine.method(state.classes.root, "close", Root.close);
        try engine.method(state.classes.reader, "close", Reader.close);
        const net = state.classes.net;
        inline for (.{
            .{ "send", httpSend },                          .{ "s3", s3 },
            .{ "local", local },                            .{ "fileFromPath", fileFromPath },
            .{ "fileFromBytes", fileFromBytes },            .{ "fileFromMultipart", fileFromMultipart },
            .{ "fileFromURL", fileFromUrl },                .{ "sendRecordPasswordReset", passwordReset },
            .{ "sendRecordVerification", verification },    .{ "sendRecordChangeEmail", changeEmail },
            .{ "sendRecordOTP", otp },                      .{ "sendRecordAuthAlert", authAlert },
        }) |item| try engine.method(net, item[0], item[1]);
        try engine.property(state.classes.file, "name", F.name, F.setName);
        try engine.property(state.classes.file, "originalName", F.originalName, F.setOriginalName);
        try engine.property(state.classes.file, "size", F.size, null);
        try engine.property(state.classes.file, "reader", F.reader, null);
        try engine.method(state.classes.file_reader, "open", FileReader.open);
        try engine.property(state.classes.file_reader, "bytes", FileReader.bytes, null);
        inline for (.{
            .{ "serve", S.serve }, .{ "uploadMultipart", S.uploadMultipart },
            .{ "getReader", S.getReader }, .{ "createThumb", S.createThumb },
            .{ "close", S.close },             .{ "exists", S.exists },
            .{ "attributes", S.attributes },   .{ "getReuploadableFile", S.getReuploadableFile },
            .{ "copy", S.copy },               .{ "list", S.list },
            .{ "upload", S.upload },           .{ "uploadFile", S.uploadFile },
            .{ "delete", S.delete },           .{ "deletePrefix", S.deletePrefix },
            .{ "isEmptyDir", S.isEmptyDir },
        }) |item| try engine.method(state.classes.filesystem, item[0], item[1]);

        const forms = try engine.compileFunction(form_data.script, "form_data.js");
        defer engine.free(forms);
        engine.free(try engine.call(forms, .undef, &.{}));
        const prelude = try engine.compileFunction(prelude_script, "net.js");
        defer engine.free(prelude);
        const object = try engine.wrapPermanent(net, state);
        defer engine.free(object);
        engine.free(try engine.call(prelude, .undef, &.{object}));
    }

    /// The file of a script value, null when it is none. For `record.set`.
    pub fn fileOf(state: *const State, engine: *Engine, value: Value) !?*const File {
        return try engine.unwrap(state.classes.file, value);
    }

    /// The value of a multiple file field that a script sets: null when the array has no file.
    pub fn fileItems(state: *const State, engine: *Engine, arena: Allocator, value: Value) !?[]const values.FileItem {
        if (!value.isArray()) return null;
        const items = try arena.alloc(values.FileItem, try engine.length(value));
        var found = false;
        for (items, 0..) |*item, i| {
            const element = try engine.getIndex(value, std.math.cast(u32, i) orelse return error.TooLarge);
            defer engine.free(element);
            if (try state.fileOf(engine, element)) |file| {
                item.* = .{ .file = file };
                found = true;
            } else item.* = .{ .name = try engine.string(arena, element) };
        }
        return if (found) items else null;
    }
};

const Classes = struct {
    root: Engine.Class(Root),
    reader: Engine.Class(Reader),
    net: Engine.Class(State),
    file: Engine.Class(File),
    file_reader: Engine.Class(FileReader),
    filesystem: Engine.Class(Storage),
};

const prelude_script =
    \\(function (net) {
    \\    "use strict"
    \\    const str = (v) => typeof v === "object" || typeof v === "undefined" ? "" : String(v)
    \\    Object.assign(globalThis, {
    \\        $http: {
    \\            send(params) {
    \\                const p = params ?? {}
    \\                const headers = Object.entries(p.headers ?? {}).flatMap(([k, v]) => [k, str(v)])
    \\                let body = "", form = null
    \\                if (p.data && Object.keys(p.data).length) body = JSON.stringify(p.data)
    \\                else if (p.body instanceof FormData) form = p.body.__pairs()
    \\                else if (p.body instanceof ArrayBuffer) body = p.body
    \\                else if (ArrayBuffer.isView(p.body)) body = p.body.buffer.slice(p.body.byteOffset, p.body.byteOffset + p.body.byteLength)
    \\                else body = str(p.body)
    \\                const result = net.send(str(p.method ?? "GET").toUpperCase(), str(p.url), headers, body, form, Number(p.timeout) || 0)
    \\                result.body = new Uint8Array(result.body)
    \\                return result
    \\            },
    \\        },
    \\        $filesystem: {
    \\            s3: (...args) => net.s3(...args),
    \\            local: (dir) => net.local(dir),
    \\            fileFromPath: (path) => net.fileFromPath(path),
    \\            fileFromBytes: (bytes, name) => net.fileFromBytes(bytes, name),
    \\            fileFromMultipart: (header) => net.fileFromMultipart(header, str(header?.filename), header?.body),
    \\            fileFromURL: (url, secTimeout) => net.fileFromURL(url, secTimeout),
    \\        },
    \\        $mails: {
    \\            sendRecordPasswordReset: (app, record) => net.sendRecordPasswordReset(app, record),
    \\            sendRecordVerification: (app, record) => net.sendRecordVerification(app, record),
    \\            sendRecordChangeEmail: (app, record, newEmail) => net.sendRecordChangeEmail(app, record, newEmail),
    \\            sendRecordOTP: (app, record, otpId, password) => net.sendRecordOTP(app, record, otpId, password),
    \\            sendRecordAuthAlert: (app, record, info) => net.sendRecordAuthAlert(app, record, info),
    \\        },
    \\    })
    \\})
;

// $http.

fn elementText(call: *Call, array: Value, index: u32) !Bytes {
    const item = try call.engine.getIndex(array, index);
    defer call.engine.free(item);
    return call.engine.string(call.arena, item);
}

fn partsOf(state: *State, call: *Call, form: Value) ![]const form_data.Part {
    const engine = call.engine;
    const parts = try call.arena.alloc(form_data.Part, try engine.length(form));
    for (parts, 0..) |*part, i| {
        const pair = try engine.getIndex(form, std.math.cast(u32, i) orelse return error.TooLarge);
        defer engine.free(pair);
        const value = try engine.getIndex(pair, 1);
        defer engine.free(value);
        part.name = try elementText(call, pair, 0);
        if (value.isString()) {
            part.value = .{ .text = try engine.string(call.arena, value) };
        } else if (try state.fileOf(engine, value)) |file| {
            part.value = .{ .file = file };
        } else part.value = .{ .text = "" };
    }
    return parts;
}

/// Go's canonical form of a header name: "x-custom" is "X-Custom".
fn canonical(arena: Allocator, name: Bytes) !Bytes {
    const out = try arena.dupe(u8, name);
    var upper = true;
    for (out) |*c| {
        c.* = if (upper) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
        upper = c.* == '-';
    }
    return out;
}

/// The cookie of a "Set-Cookie" line, as Go's `http.Cookie` shows in a script. Null for a line without a name.
fn cookie(arena: Allocator, line: Bytes) !?struct { name: Bytes, value: json.Value } {
    var parts = std.mem.splitScalar(u8, line, ';');
    const pair = std.mem.trim(u8, parts.first(), " \t");
    const equals = std.mem.findScalar(u8, pair, '=') orelse return null;
    const name = std.mem.trim(u8, pair[0..equals], " \t");
    if (name.len == 0) return null;
    var value = pair[equals + 1 ..];
    const quoted = value.len > 1 and value[0] == '"' and value[value.len - 1] == '"';
    if (quoted) value = value[1 .. value.len - 1];
    var path: Bytes = "";
    var domain: Bytes = "";
    var expires: Bytes = "";
    var max_age: i64 = 0;
    var secure = false;
    var http_only = false;
    var partitioned = false;
    var same_site: i64 = 0;
    var unparsed: std.ArrayList(json.Value) = .empty;
    while (parts.next()) |part| {
        const attribute = std.mem.trim(u8, part, " \t");
        if (attribute.len == 0) continue;
        const at = std.mem.findScalar(u8, attribute, '=') orelse attribute.len;
        const key = attribute[0..at];
        const v = attribute[@min(at + 1, attribute.len)..];
        if (std.ascii.eqlIgnoreCase(key, "path")) {
            path = v;
        } else if (std.ascii.eqlIgnoreCase(key, "domain")) {
            domain = v;
        } else if (std.ascii.eqlIgnoreCase(key, "expires")) {
            expires = v;
        } else if (std.ascii.eqlIgnoreCase(key, "max-age")) {
            const seconds = std.fmt.parseInt(i64, v, 10) catch continue;
            max_age = if (seconds <= 0) -1 else seconds;
        } else if (std.ascii.eqlIgnoreCase(key, "secure")) {
            secure = true;
        } else if (std.ascii.eqlIgnoreCase(key, "httponly")) {
            http_only = true;
        } else if (std.ascii.eqlIgnoreCase(key, "partitioned")) {
            partitioned = true;
        } else if (std.ascii.eqlIgnoreCase(key, "samesite")) {
            same_site = if (std.ascii.eqlIgnoreCase(v, "lax")) 2 else if (std.ascii.eqlIgnoreCase(v, "strict")) 3 else if (std.ascii.eqlIgnoreCase(v, "none")) 4 else 1;
        } else try unparsed.append(arena, .{ .string = attribute });
    }
    var object: json.Object = .empty;
    for ([_]struct { Bytes, json.Value }{
        .{ "name", .{ .string = name } },           .{ "value", .{ .string = value } },
        .{ "quoted", .{ .bool = quoted } },         .{ "path", .{ .string = path } },
        .{ "domain", .{ .string = domain } },       .{ "expires", .{ .string = expires } },
        .{ "rawExpires", .{ .string = expires } },  .{ "maxAge", .{ .integer = max_age } },
        .{ "secure", .{ .bool = secure } },         .{ "httpOnly", .{ .bool = http_only } },
        .{ "sameSite", .{ .integer = same_site } }, .{ "partitioned", .{ .bool = partitioned } },
        .{ "raw", .{ .string = line } },
    }) |item| try object.put(arena, item[0], item[1]);
    try object.put(arena, "unparsed", .{ .array = unparsed.items });
    return .{ .name = name, .value = .{ .object = object } };
}

fn httpSend(state: *State, call: *Call, method: Bytes, url: Bytes, headers: Value, body: Value, form: Value, timeout: i64) !Value {
    const engine = call.engine;
    const arena = call.arena;
    const app = bindings.State.of(engine).app;
    const client = app.shared.http orelse return error.NoHttpClient;

    var content: Bytes = "";
    var content_type: Bytes = "";
    if (!form.isNil()) {
        const made = try form_data.toMultipart(arena, app.io(), try partsOf(state, call, form));
        content = made.body;
        content_type = made.content_type;
    } else if (engine.arrayBuffer(body)) |bytes| {
        content = try arena.dupe(u8, bytes);
    } else content = try engine.string(arena, body);

    var sent: std.ArrayList(api.Header) = .empty;
    const count = try engine.length(headers);
    var i: u32 = 0;
    while (i + 1 < count) : (i += 2) {
        const name = try elementText(call, headers, i);
        // The type of a FormData body wins.
        if (content_type.len > 0 and std.ascii.eqlIgnoreCase(name, "content-type")) continue;
        try sent.append(arena, .{ .name = name, .value = try elementText(call, headers, i + 1) });
    }
    if (content_type.len > 0) try sent.append(arena, .{ .name = "Content-Type", .value = content_type });

    var reader: std.Io.Reader = .fixed(content);
    const verb = if (method.len == 0) "GET" else method;
    const known = std.meta.stringToEnum(std.http.Method, verb);
    const response = try client.send(client.ctx, arena, .{
        .method = known orelse .GET,
        .extension_method = if (known == null) verb else null,
        .url = url,
        .headers = sent.items,
        .body = if (content.len > 0) &reader else null,
        .content_length = content.len,
        .timeout = .fromSeconds(if (timeout > 0) timeout else 120),
    });
    defer response.close();
    const raw = try response.body.allocRemaining(arena, .limited(max_response + 1));

    var names: std.StringArrayHashMapUnmanaged(std.ArrayList(json.Value)) = .empty;
    var cookies: json.Object = .empty;
    for (response.headers) |h| {
        const entry = try names.getOrPut(arena, try canonical(arena, h.name));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, .{ .string = h.value });
        if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) {
            if (try cookie(arena, h.value)) |found| try cookies.put(arena, found.name, found.value);
        }
    }
    var header_object: json.Object = .empty;
    for (names.keys(), names.values()) |name, list| try header_object.put(arena, name, .{ .array = list.items });

    const parsed: json.Value = json.parse(arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .null,
    };
    var result: json.Object = .empty;
    try result.put(arena, "statusCode", .{ .integer = response.status });
    try result.put(arena, "headers", .{ .object = header_object });
    try result.put(arena, "cookies", .{ .object = cookies });
    try result.put(arena, "raw", .{ .string = raw });
    try result.put(arena, "json", parsed);
    const object = try engine.fromJson(.{ .object = result });
    errdefer engine.free(object);
    try engine.set(object, "body", try engine.newArrayBuffer(raw));
    return object;
}

// $filesystem.

/// What a file or filesystem of the running handler lives in.
fn handlerArena(call: *Call) Allocator {
    return bindings.State.of(call.engine).arena;
}

fn wrapFile(state: *State, call: *Call, file: *File) !Value {
    return call.engine.wrap(state.classes.file, file);
}

fn fileFromPath(state: *State, call: *Call, path: Bytes) !Value {
    return wrapFile(state, call, try File.fromPath(handlerArena(call), bindings.State.of(call.engine).io, path));
}

fn newFile(state: *State, call: *Call, content: Value, name: Bytes, may_be_empty: bool) !Value {
    const arena = handlerArena(call);
    const io = bindings.State.of(call.engine).io;
    const bytes = try @import("http_binds.zig").bytesOf(call.engine, arena, content);
    const owned = try arena.dupe(u8, name);
    if (!may_be_empty) return wrapFile(state, call, try File.fromBytes(arena, io, bytes, owned));
    const size = std.math.cast(i64, bytes.len) orelse return error.FileTooLarge;
    return wrapFile(state, call, try File.init(arena, io, .{ .bytes = bytes }, owned, size));
}

fn fileFromBytes(state: *State, call: *Call, buffer: Value, name: Bytes) !Value {
    return newFile(state, call, buffer, name, false);
}

fn fileFromMultipart(state: *State, call: *Call, header: Value, name: Bytes, buffer: Value) !Value {
    if (try @import("http_binds.zig").headerFile(call, header)) |file| return wrapFile(state, call, file);
    return newFile(state, call, buffer, name, true);
}

/// A client that gives each request a time limit.
const Timed = struct {
    inner: api.Client,
    timeout: std.Io.Duration,

    fn send(ctx: *anyopaque, arena: Allocator, request: api.Request) anyerror!api.Response {
        // Set by `fileFromUrl`.
        const timed: *Timed = @ptrCast(@alignCast(ctx));
        var limited = request;
        limited.timeout = timed.timeout;
        return timed.inner.send(timed.inner.ctx, arena, limited);
    }
};

fn fileFromUrl(state: *State, call: *Call, url: Bytes, seconds: i64) !Value {
    const app = bindings.State.of(call.engine).app;
    var timed: Timed = .{ .inner = app.shared.http orelse return error.NoHttpClient, .timeout = .fromSeconds(if (seconds > 0) seconds else 120) };
    const arena = handlerArena(call);
    return switch (try File.fromUrl(arena, app.io(), .{ .ctx = &timed, .send = Timed.send }, try arena.dupe(u8, url), .unlimited)) {
        .file => |file| wrapFile(state, call, file),
        .failed => error.FetchFailed,
    };
}

pub fn wrapStorage(state: *State, call: *Call, fs: Filesystem) !Value {
    var copy = fs;
    errdefer copy.close();
    const storage = try handlerArena(call).create(Storage);
    storage.* = .{ .fs = copy, .files = state.classes.file };
    return call.engine.wrapResource(state.classes.filesystem, storage);
}

fn local(state: *State, call: *Call, path: Bytes) !Value {
    const arena = handlerArena(call);
    return wrapStorage(state, call, try .openLocal(bindings.State.of(call.engine).io, try arena.dupe(u8, path)));
}

fn s3(state: *State, call: *Call, bucket: Bytes, region: Bytes, endpoint: Bytes, access_key: Bytes, secret_key: Bytes, use_path_style: bool) !Value {
    const app = bindings.State.of(call.engine).app;
    const arena = handlerArena(call);
    return wrapStorage(state, call, try .openS3(arena, app.shared.gpa, app.io(), app.shared.http orelse return error.NoHttpClient, .{
        .bucket = bucket,
        .region = region,
        .endpoint = endpoint,
        .access_key = access_key,
        .secret_key = secret_key,
        .use_path_style = use_path_style,
    }));
}

const F = struct {
    fn name(file: *File, _: *Call) Bytes {
        return file.name;
    }
    fn setName(file: *File, call: *Call, value: Bytes) !void {
        file.name = try handlerArena(call).dupe(u8, value);
    }
    fn originalName(file: *File, _: *Call) Bytes {
        return file.original_name;
    }
    fn setOriginalName(file: *File, call: *Call, value: Bytes) !void {
        file.original_name = try handlerArena(call).dupe(u8, value);
    }
    fn size(file: *File, _: *Call) i64 {
        return file.size;
    }
    fn reader(file: *File, call: *Call) !Value {
        const source = try handlerArena(call).create(FileReader);
        source.* = .{ .file = file };
        return call.engine.wrap(bindings.State.of(call.engine).net.classes.file_reader, source);
    }
};

/// Go's filesystem.FileReader of a file: each `open` reads it from the start.
const FileReader = struct {
    file: *const File,

    fn open(source: *FileReader, call: *Call) !Value {
        const io = bindings.State.of(call.engine).io;
        const arena = handlerArena(call);
        const reader = try arena.create(Reader);
        const buffer = try arena.alloc(u8, 8192);
        const pool = worker.io(io);
        var task = try pool.concurrent(File.open, .{ source.file, io, buffer });
        reader.* = .{ .file = .{ .content = try task.await(pool), .io = io } };
        errdefer reader.release();
        return call.engine.wrapResource(bindings.State.of(call.engine).net.classes.reader, reader);
    }
    /// Only Go's BytesReader has it.
    fn bytes(source: *FileReader, call: *Call) !Value {
        return if (source.file.source == .bytes) call.engine.newBytes(source.file.source.bytes) else .undef;
    }
};

const S = struct {
    fn open(storage: *Storage) !Filesystem {
        return storage.fs orelse error.FilesystemClosed;
    }
    fn close(storage: *Storage, _: *Call) void {
        storage.release();
    }
    fn serve(storage: *Storage, call: *Call, response: Value, request: Value, key: Bytes, name: Bytes) !void {
        const e = try @import("http_binds.zig").requestEvent(call, response, request);
        const fs = try open(storage);
        try @import("../../apis/file.zig").serveStorage(e, &fs, try e.arena.dupe(u8, key), try e.arena.dupe(u8, name));
    }
    fn uploadMultipart(storage: *Storage, call: *Call, header: Value, key: Bytes) !void {
        const file = try @import("http_binds.zig").headerFile(call, header) orelse return error.InvalidArgument;
        try (try open(storage)).uploadFile(file, key);
    }
    fn getReader(storage: *Storage, call: *Call, key: Bytes) !Value {
        const arena = handlerArena(call);
        const reader = try arena.create(Reader);
        reader.* = .{ .stored = try (try open(storage)).reader(arena, key, try arena.alloc(u8, 8192)) };
        errdefer reader.release();
        return call.engine.wrapResource(bindings.State.of(call.engine).net.classes.reader, reader);
    }
    fn createThumb(storage: *Storage, call: *Call, source: Bytes, destination: Bytes, size: Bytes) !void {
        const base = bindings.State.of(call.engine);
        const pool = worker.io(base.io);
        const shared = base.app.shared;
        var task = try pool.concurrent(Filesystem.createThumb, .{ try open(storage), call.arena, shared.gpa, source, destination, size, shared.thumbs.max_pixels });
        try task.await(pool);
    }
    fn exists(storage: *Storage, _: *Call, key: Bytes) !bool {
        return (try open(storage)).exists(key);
    }
    fn attributes(storage: *Storage, call: *Call, key: Bytes) !Value {
        const found = try (try open(storage)).attributes(call.arena, key);
        var metadata: json.Object = .empty;
        if (found.original_name.len > 0) try metadata.put(call.arena, "original-filename", .{ .string = found.original_name });
        var result: json.Object = .empty;
        try result.put(call.arena, "contentType", .{ .string = found.content_type });
        try result.put(call.arena, "size", .{ .integer = std.math.lossyCast(i64, found.size) });
        try result.put(call.arena, "metadata", .{ .object = metadata });
        return call.engine.fromJson(.{ .object = result });
    }
    fn getReuploadableFile(storage: *Storage, call: *Call, key: Bytes, preserve_name: bool) !Value {
        const arena = handlerArena(call);
        const file = try (try open(storage)).getFile(arena, try arena.dupe(u8, key), preserve_name);
        return call.engine.wrap(storage.files, file);
    }
    fn copy(storage: *Storage, call: *Call, source: Bytes, destination: Bytes) !void {
        try (try open(storage)).copy(call.arena, source, destination);
    }
    fn list(storage: *Storage, call: *Call, prefix: Bytes) !Value {
        const entries = try (try open(storage)).list(call.arena, prefix);
        const result = try call.arena.alloc(json.Value, entries.len);
        for (result, entries) |*to, entry| {
            var object: json.Object = .empty;
            try object.put(call.arena, "key", .{ .string = entry.key });
            try object.put(call.arena, "size", .{ .integer = std.math.lossyCast(i64, entry.size) });
            to.* = .{ .object = object };
        }
        return call.engine.fromJson(.{ .array = result });
    }
    fn upload(storage: *Storage, call: *Call, content: Value, key: Bytes) !void {
        try (try open(storage)).upload(try @import("http_binds.zig").bytesOf(call.engine, call.arena, content), key);
    }
    fn uploadFile(storage: *Storage, call: *Call, file: Value, key: Bytes) !void {
        const found = try call.engine.unwrap(storage.files, file) orelse return error.InvalidArgument;
        try (try open(storage)).uploadFile(found, key);
    }
    fn delete(storage: *Storage, _: *Call, key: Bytes) !void {
        try (try open(storage)).delete(key);
    }
    fn deletePrefix(storage: *Storage, call: *Call, prefix: Bytes) !void {
        try (try open(storage)).deletePrefix(call.arena, prefix);
    }
    fn isEmptyDir(storage: *Storage, call: *Call, folder: Bytes) !bool {
        return (try open(storage)).isEmptyDir(call.arena, folder);
    }
};

// $mails. Go's functions take the app (maybe a transaction) and the record.

const Target = struct { app: App, record: *Record };

fn targetOf(call: *Call, app: Value, record: Value) !Target {
    const base = bindings.State.of(call.engine);
    return .{
        .app = (try call.engine.unwrap(base.classes.app, app) orelse return error.InvalidArgument).*,
        .record = try call.engine.unwrap(base.classes.record, record) orelse return error.InvalidArgument,
    };
}

fn passwordReset(_: *State, call: *Call, app: Value, record: Value) !void {
    const t = try targetOf(call, app, record);
    try send.passwordReset(t.app, handlerArena(call), t.record);
}

fn verification(_: *State, call: *Call, app: Value, record: Value) !void {
    const t = try targetOf(call, app, record);
    try send.verification(t.app, handlerArena(call), t.record);
}

fn changeEmail(_: *State, call: *Call, app: Value, record: Value, new_email: Bytes) !void {
    const t = try targetOf(call, app, record);
    const arena = handlerArena(call);
    try send.changeEmail(t.app, arena, t.record, try arena.dupe(u8, new_email));
}

fn otp(_: *State, call: *Call, app: Value, record: Value, otp_id: Bytes, password: Bytes) !void {
    const t = try targetOf(call, app, record);
    const arena = handlerArena(call);
    try send.otp(t.app, arena, t.record, try arena.dupe(u8, otp_id), try arena.dupe(u8, password));
}

fn authAlert(_: *State, call: *Call, app: Value, record: Value, info: Bytes) !void {
    const t = try targetOf(call, app, record);
    const arena = handlerArena(call);
    try send.authAlert(t.app, arena, t.record, try arena.dupe(u8, info), send.background_timeout);
}
