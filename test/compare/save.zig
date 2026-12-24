//! Replays the saves and deletes of gen_save.go and compares the errors, the changed rows and schema, and the saved
//! models. compare-save <answers> <work dir with base/> [<world> to show only that one]
const std = @import("std");
const pz = @import("pocketzig");
const core = pz.core;
const json = pz.tools.json;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const App = core.App;

/// The tokens that both sides had before the run or got as input. Other ids and secrets are random.
const Known = std.StringHashMapUnmanaged(void);

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

fn learn(arena: Allocator, known: *Known, text: Bytes) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (!isWord(text[i])) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < text.len and isWord(text[end])) end += 1;
        try known.put(arena, text[i..end], {});
        i = end;
    }
    // Token keys and secrets may hold "_".
    var words = std.mem.splitAny(u8, text, " \t\n\"'`|,:;()[]{}=<>.\\/-+");
    while (words.next()) |word| if (word.len >= 40) try known.put(arena, word, {});
}

/// A field id: the type, then digits of the name's checksum.
fn isFieldId(token: Bytes) bool {
    var i: usize = 0;
    while (i < token.len and std.ascii.isAlphabetic(token[i])) i += 1;
    if (i == 0 or token.len - i < 6) return false;
    for (token[i..]) |c| if (!std.ascii.isDigit(c)) return false;
    for ([_]Bytes{ "text", "editor", "number", "bool", "email", "url", "date", "autodate", "select", "file", "relation", "json", "password", "geoPoint" }) |kind| {
        if (std.mem.eql(u8, token[0..i], kind)) return true;
    }
    return false;
}

fn isLong(c: u8) bool {
    return isWord(c) or c == '_';
}

fn longRun(text: Bytes) usize {
    var end: usize = 0;
    while (end < text.len and isLong(text[end])) end += 1;
    return end;
}

/// The value that a refused autogenerate pattern gave as its example.
fn maskExample(arena: Allocator, text: Bytes) !Bytes {
    const head = "could produce invalid field values, ex.: ";
    const at = std.mem.find(u8, text, head) orelse return text;
    const from = at + head.len;
    const end = std.mem.findScalarPos(u8, text, from, '}') orelse text.len;
    return std.mem.concat(arena, u8, &.{ text[0..from], "<example>", try maskExample(arena, text[end..]) });
}

/// Secrets have digits or capitals; error codes and names that are as long do not.
fn hasMixed(text: Bytes) bool {
    for (text) |c| if (std.ascii.isDigit(c) or std.ascii.isUpper(c)) return true;
    return false;
}

/// Without times of today, password hashes and random ids.
fn mask(arena: Allocator, known: *const Known, today: Bytes, text: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const tail = text[i..];
        if (tail.len >= 24 and std.mem.startsWith(u8, tail, today) and tail[23] == 'Z') {
            try out.appendSlice(arena, "<now>");
            i += 24;
        } else if (tail.len >= 60 and tail[0] == '$' and tail[1] == '2' and tail[3] == '$') {
            try out.appendSlice(arena, "<hash>");
            i += 60;
        } else if (longRun(tail) >= 40 and hasMixed(tail[0..longRun(tail)]) and (i == 0 or !isLong(text[i - 1]))) {
            const token = tail[0..longRun(tail)];
            try out.appendSlice(arena, if (known.contains(token)) token else "<secret>");
            i += token.len;
        } else if (isWord(tail[0])) {
            var end: usize = 0;
            while (end < tail.len and isWord(tail[end])) end += 1;
            const token = tail[0..end];
            const suffix = end == 10 and i > 0 and text[i - 1] == '_' and end < tail.len and tail[end] == '.';
            // "<short name><10 random>_<10 random>.ext" of an uploaded file.
            const bare = end == 10 and i > 4 and text[i - 1] == '_' and end < tail.len and (tail[end] == '"' or tail[end] == '\'') and std.mem.startsWith(u8, text[i -| 5..], "_ext_");
            const generated = end == 5 and i >= 4 and std.mem.eql(u8, text[i - 4 .. i], "pre_") and !known.contains(token);
            const username = end >= 10 and std.mem.startsWith(u8, token, "users") and std.ascii.isDigit(token[5]) and !known.contains(token);
            const stem = end >= 10 and end + 11 < tail.len and tail[end] == '_' and tail[end + 11] == '.';
            const clone = end == 4 and i >= 7 and std.mem.eql(u8, text[i - 7 .. i], "_clone_");
            const random = clone or (!known.contains(token) and !isFieldId(token) and (end == 15 or suffix or stem or bare) or username or generated);
            try out.appendSlice(arena, if (random) "<rnd>" else token);
            i += end;
        } else {
            try out.append(arena, tail[0]);
            i += 1;
        }
    }
    return out.items;
}

fn column(app: App, arena: Allocator, sql: Bytes, into: *std.ArrayList(Bytes)) !void {
    var lease = try app.reader();
    defer lease.release();
    const statement = lease.connection.prepare(sql) catch {
        try into.append(arena, try std.mem.concat(arena, u8, &.{ "unreadable: ", sql }));
        return;
    };
    defer statement.finish();
    while (try statement.step()) try into.append(arena, try arena.dupe(u8, statement.column(0).text));
}

/// The same lines as state() of gen_save.go.
fn state(app: App, arena: Allocator) ![]const Bytes {
    var lines: std.ArrayList(Bytes) = .empty;
    try column(app, arena, "SELECT 'S|'||type||'|'||name||'|'||tbl_name||'|'||sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type,name", &lines);
    var tables: std.ArrayList(Bytes) = .empty;
    try column(app, arena, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name", &tables);
    for (tables.items) |t| {
        var names: std.ArrayList(Bytes) = .empty;
        try column(app, arena, try arena.print("SELECT name FROM pragma_table_info('{s}') ORDER BY cid", .{t}), &names);
        for (names.items) |*name| name.* = try arena.print("quote(`{s}`)", .{name.*});
        const list = try std.mem.join(arena, "||'|'||", names.items);
        try column(app, arena, try arena.print("SELECT 'R|{s}|'||{s} FROM `{s}`", .{ t, list, t }), &lines);
    }
    return lines.items;
}

fn diff(arena: Allocator, before: []const Bytes, after: []const Bytes) ![]const Bytes {
    var count: std.StringArrayHashMapUnmanaged(i32) = .empty;
    for ([_]struct { []const Bytes, i32 }{ .{ before, -1 }, .{ after, 1 } }) |side| {
        for (side[0]) |line| {
            const entry = try count.getOrPut(arena, line);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += side[1];
        }
    }
    var result: std.ArrayList(Bytes) = .empty;
    for (count.keys(), count.values()) |line, n| {
        const sign: Bytes = if (n > 0) "+" else "-";
        for (0..@abs(n)) |_| try result.append(arena, try std.mem.concat(arena, u8, &.{ sign, line }));
    }
    return result.items;
}

fn masked(arena: Allocator, known: *const Known, today: Bytes, lines: []const Bytes) ![]const Bytes {
    const result = try arena.alloc(Bytes, lines.len);
    for (result, lines) |*to, line| to.* = try mask(arena, known, today, line);
    std.mem.sort(Bytes, result, {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return changes(arena, result);
}

/// Without the rows that differ only in what is masked. A row that is saved twice within one tick of the clock of
/// the test machine keeps its `updated`, so whether such a row shows up at all is chance, on both sides.
fn changes(arena: Allocator, lines: []const Bytes) ![]const Bytes {
    var removed: std.StringHashMapUnmanaged(usize) = .empty;
    for (lines) |line| if (line[0] == '-') {
        (try removed.getOrPutValue(arena, line[1..], 0)).value_ptr.* += 1;
    };
    var paired: std.StringHashMapUnmanaged(usize) = .empty;
    var result: std.ArrayList(Bytes) = .empty;
    for (lines) |line| {
        if (line[0] == '+') if (removed.getPtr(line[1..])) |n| if (n.* > 0) {
            n.* -= 1;
            (try paired.getOrPutValue(arena, line[1..], 0)).value_ptr.* += 1;
            continue;
        };
        try result.append(arena, line);
    }
    var kept: std.ArrayList(Bytes) = .empty;
    for (result.items) |line| {
        if (line[0] == '-') if (paired.getPtr(line[1..])) |n| if (n.* > 0) {
            n.* -= 1;
            continue;
        };
        try kept.append(arena, line);
    }
    return kept.items;
}

/// Go lists the referencing collections in the order of a map, which changes from run to run: compared as a set.
fn sortReferences(arena: Allocator, text: Bytes) !Bytes {
    const head = "existing relation references: ";
    const at = std.mem.find(u8, text, head) orelse return text;
    const from = at + head.len;
    const end = std.mem.findScalarPos(u8, text, from, '"') orelse text.len;
    var names: std.ArrayList(Bytes) = .empty;
    var parts = std.mem.splitSequence(u8, text[from..end], ", ");
    while (parts.next()) |name| try names.append(arena, name);
    std.mem.sort(Bytes, names.items, {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.concat(arena, u8, &.{ text[0..from], try std.mem.join(arena, ", ", names.items), text[end..] });
}

const Outcome = struct {
    failed: ?anyerror = null,
    failure: core.events.Failure = .{},
    model: Bytes = "",
};

fn member(object: json.Value, name: Bytes) !json.Value {
    return object.get(name) orelse error.BadOperation;
}
fn string(object: json.Value, name: Bytes) !Bytes {
    const value = try member(object, name);
    return if (value == .string) value.string else error.BadOperation;
}

fn upload(arena: Allocator, io: std.Io, source: json.Value) !?*const pz.tools.filesystem.File {
    if (source != .object) return null;
    const name = source.get("$file") orelse return null;
    return try pz.tools.filesystem.File.fromBytes(arena, io, try string(source, "c"), name.string);
}

fn argument(arena: Allocator, io: std.Io, source: json.Value) !core.value.Value {
    if (try upload(arena, io, source)) |file| return .{ .file = file };
    if (source == .array) {
        for (source.array) |item| {
            if (try upload(arena, io, item) != null) break;
        } else return .fromJson(source);
        var items: std.ArrayList(core.value.FileItem) = .empty;
        for (source.array) |entry| {
            // Like Go's toSliceValue, an inner list counts when it has one item.
            if (entry == .array and entry.array.len != 1) continue;
            const item = if (entry == .array) entry.array[0] else entry;
            if (try upload(arena, io, item)) |file| {
                try items.append(arena, .{ .file = file });
            } else try items.append(arena, .{ .name = try core.value.Value.fromJson(item).toString(arena) });
        }
        return .{ .files = items.items };
    }
    return .fromJson(source);
}

fn recordJson(arena: Allocator, record: *core.Record) !Bytes {
    record.ignore_email_visibility = true;
    for (record.collection.fields.items()) |*f| try record.unhide(&.{f.name()});
    var out: std.Io.Writer.Allocating = .init(arena);
    try record.writeJson(&out.writer);
    return out.written();
}

fn execute(app: App, arena: Allocator, op: json.Value, outcome: *Outcome) !void {
    const kind = try string(op, "op");
    const failure = &outcome.failure;
    const eql = std.mem.eql;
    if (eql(u8, kind, "create") or eql(u8, kind, "update") or eql(u8, kind, "delete")) {
        const snapshot = try app.collections();
        // Kept until the world ends: the record of the answer reads it.
        const collection = snapshot.find(try string(op, "c")) orelse return error.NoRows;
        const record = if (eql(u8, kind, "create"))
            try core.Record.init(arena, app.io(), collection)
        else
            try core.record_query.findRecordById(app, arena, collection, try string(op, "id"));
        defer snapshot.release();
        if (eql(u8, kind, "delete")) return core.db.delete(app, arena, .{ .record = record }, failure);
        for ((try member(op, "data")).array) |pair| {
            try record.set(pair.array[0].string, try argument(arena, app.io(), pair.array[1]));
        }
        try core.db.save(app, arena, .{ .record = record }, failure);
        outcome.model = try recordJson(arena, record);
    } else if (eql(u8, kind, "ccreate") or eql(u8, kind, "cupdate")) {
        const c = if (eql(u8, kind, "cupdate"))
            try core.collections.findByNameOrId(app, arena, try string(op, "name"))
        else blk: {
            const fresh = try arena.create(core.Collection);
            fresh.* = .{};
            break :blk fresh;
        };
        c.fromJson(arena, app.io(), try member(op, "json")) catch |err| {
            failure.message = "unmarshal";
            return err;
        };
        try core.db.save(app, arena, .{ .collection = c }, failure);
        const snapshot = try app.collections();
        defer snapshot.release();
        const saved = snapshot.find(c.id) orelse return error.NoRows;
        var out: std.Io.Writer.Allocating = .init(arena);
        try saved.writeJson(arena, &out.writer);
        outcome.model = out.written();
    } else if (eql(u8, kind, "cdelete")) {
        const c = try core.collections.findByNameOrId(app, arena, try string(op, "name"));
        try core.db.delete(app, arena, .{ .collection = c }, failure);
    } else if (eql(u8, kind, "truncate")) {
        const c = try core.collections.findByNameOrId(app, arena, try string(op, "name"));
        try core.collection_model.truncate(app, arena, c, failure);
    } else if (eql(u8, kind, "import")) {
        const items = try member(op, "items");
        try core.collection_import.importCollections(app, arena, items.array, (try member(op, "deleteMissing")).bool, failure);
    } else return error.BadOperation;
}

fn canonical(arena: Allocator, text: Bytes) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try (try json.parse(arena, text, .strict)).writeOrdered(arena, &out.writer, true);
    return out.written();
}

/// As errorText of gen_save.go.
fn errorText(arena: Allocator, outcome: Outcome) !Bytes {
    const err = outcome.failed orelse return "";
    if (outcome.failure.errors.entries.items.len > 0) {
        return canonical(arena, try std.mem.concat(arena, u8, &.{ "{\"v\":", try outcome.failure.errors.json(arena, .pocketbase), "}" }));
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"m\":");
    try json.writeString(&out.writer, try core.db.describe(arena, err, outcome.failure));
    try out.writer.writeByte('}');
    return out.written();
}

fn rest(line: Bytes, prefix: Bytes) !Bytes {
    if (!std.mem.startsWith(u8, line, prefix)) return error.BadAnswers;
    return line[prefix.len..];
}

fn show(what: Bytes, go: Bytes, zig: Bytes) void {
    const at = std.mem.findDiff(u8, go, zig) orelse 0;
    const from = at -| 100;
    std.debug.print("  {s}\n    go  {s}\n    zig {s}\n", .{ what, go[from..@min(go.len, from + 360)], zig[from..@min(zig.len, from + 360)] });
}

/// The first row of each side that the other does not have, shown from where they part.
fn showPair(go: []const Bytes, zig: []const Bytes) void {
    const x = unmatched(go, zig) orelse return;
    const y = unmatched(zig, go) orelse return;
    show("first rows that differ", x, y);
}

fn unmatched(lines: []const Bytes, others: []const Bytes) ?Bytes {
    next: for (lines) |line| {
        for (others) |other| if (std.mem.eql(u8, line, other)) continue :next;
        return line;
    }
    return null;
}

fn showLines(go: []const Bytes, zig: []const Bytes) void {
    for ([_]struct { Bytes, []const Bytes, []const Bytes }{ .{ "only go ", go, zig }, .{ "only zig", zig, go } }) |side| {
        var shown: usize = 0;
        next: for (side[1]) |line| {
            for (side[2]) |other| if (std.mem.eql(u8, line, other)) continue :next;
            std.debug.print("    {s} {s}\n", .{ side[0], line[0..@min(line.len, 420)] });
            shown += 1;
            if (shown == 4) break;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .unlimited);
    const only: ?usize = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else null;
    var time: [48]u8 = undefined;
    const today = try arena.dupe(u8, pz.tools.DateTime.now(io).string(&time)[0..10]);

    var base = try std.Io.Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ args[2], "base" }), .{});
    defer base.close(io);
    const directory = try std.fs.path.join(arena, &.{ args[2], "zig" });

    var operations: usize = 0;
    var worlds: usize = 0;
    var wrong: usize = 0;
    var messages: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line = lines.next();
    while (line) |head| {
        if (head.len == 0) break;
        const number = try std.fmt.parseInt(usize, try rest(head, "W\t"), 10);
        line = lines.next();
        const skip = only != null and only.? != number;
        if (skip) {
            while (line) |l| : (line = lines.next()) if (std.mem.startsWith(u8, l, "W\t")) break;
            continue;
        }
        worlds += 1;

        var world: std.heap.ArenaAllocator = .init(gpa);
        defer world.deinit();
        try std.Io.Dir.cwd().deleteTree(io, directory);
        try std.Io.Dir.cwd().createDirPath(io, directory);
        {
            var target = try std.Io.Dir.cwd().openDir(io, directory, .{});
            defer target.close(io);
            for ([_]Bytes{ "data.db", "auxiliary.db" }) |name| try std.Io.Dir.copyFile(base, name, target, name, io, .{});
        }
        const app = try App.open(gpa, io, directory, .{ .max_readers = 4 });
        defer app.close();
        try core.settings_query.reload(app, world.allocator());

        var known: Known = .empty;
        var before = try state(app, world.allocator());
        for (before) |l| try learn(world.allocator(), &known, l);
        var diverged = false;
        var step: usize = 0;
        while (line) |first| : (line = lines.next()) {
            if (std.mem.startsWith(u8, first, "W\t")) break;
            if (first.len == 0) continue;
            const raw = try rest(first, "O\t");
            const want_error = try rest(lines.next() orelse return error.BadAnswers, "E\t");
            const want_diff = try rest(lines.next() orelse return error.BadAnswers, "D\t");
            const want_model = try rest(lines.next() orelse return error.BadAnswers, "J\t");
            step += 1;
            // What follows a difference compares two different databases.
            if (diverged) continue;
            operations += 1;
            const a = world.allocator();
            try learn(a, &known, raw);
            if (only != null) std.debug.print("{d}: {s}\n", .{ step, raw[0..@min(raw.len, 3000)] });
            const op = try json.parse(a, raw, .strict);
            var outcome: Outcome = .{};
            execute(app, a, op, &outcome) catch |err| {
                outcome.failed = err;
                if (only != null) if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            };
            const now = try state(app, a);
            const got_diff = try masked(a, &known, today, try diff(a, before, now));
            before = now;
            var go_lines: std.ArrayList(Bytes) = .empty;
            for ((try json.parse(a, want_diff, .strict)).array) |item| try go_lines.append(a, item.string);
            const go_diff = try masked(a, &known, today, go_lines.items);

            const got_error = try maskExample(a, try mask(a, &known, today, try errorText(a, outcome)));
            const go_error = try maskExample(a, try mask(a, &known, today, if (want_error.len == 0) "" else try canonical(a, want_error)));
            const got_model = try mask(a, &known, today, outcome.model);
            const go_model = try mask(a, &known, today, want_model);

            const got_message = try sortReferences(a, got_error);
            const go_message = try sortReferences(a, go_error);
            const both_messages = std.mem.startsWith(u8, got_error, "{\"m\":") and std.mem.startsWith(u8, go_error, "{\"m\":");
            const error_differs = !std.mem.eql(u8, got_error, go_error) and !both_messages;
            const diff_differs = go_diff.len != got_diff.len or for (go_diff, got_diff) |x, y| {
                if (!std.mem.eql(u8, x, y)) break true;
            } else false;
            const model_differs = !std.mem.eql(u8, got_model, go_model);
            // "unmarshal: ..." is a collection that the API refused to read; a client is not told why.
            if (both_messages and !std.mem.eql(u8, got_message, go_message) and !std.mem.startsWith(u8, go_message, "{\"m\":\"unmarshal")) {
                messages += 1;
                if (messages <= 60 or only != null) {
                    std.debug.print("message of world {d} step {d} ({s})\n", .{ number, step, try string(op, "op") });
                    show("error", go_message, got_message);
                }
            }
            if (error_differs or diff_differs or model_differs) {
                diverged = true;
                wrong += 1;
                if (wrong <= 200 or only != null) {
                    std.debug.print("world {d} step {d}: {s}\n", .{ number, step, raw[0..@min(raw.len, 500)] });
                    if (error_differs or diff_differs) show("error", go_error, got_error);
                    if (diff_differs) {
                        showLines(go_diff, got_diff);
                        showPair(go_diff, got_diff);
                        // With one world asked for: every changed row of both sides.
                        if (only != null) {
                            for (go_diff) |l| std.debug.print("  GO {s}\n", .{l});
                            for (got_diff) |l| std.debug.print("  ZIG {s}\n", .{l});
                        }
                    }
                    if (model_differs) show("model", go_model, got_model);
                }
            }
        }
    }
    std.debug.print("{d} operations in {d} worlds: {d} worlds differ, {d} other messages\n", .{ operations, worlds, wrong, messages });
    if (wrong != 0) return error.Different;
}
