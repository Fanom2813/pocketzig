// Ported from: html/template/escape.go
//! Adds escapers to the pipelines of a template according to where in the page they write.
const std = @import("std");
const parse = @import("parse.zig");
const exec = @import("exec.zig");
const transition = @import("transition.zig");
const Escaper = @import("escapers.zig").Escaper;
const Context = transition.Context;
const Node = parse.Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

const Names = std.StringArrayHashMapUnmanaged(Context);
const RangeContext = struct {
    outer: ?*RangeContext,
    breaks: std.ArrayList(Context) = .empty,
    continues: std.ArrayList(Context) = .empty,
};

/// What one set of templates has escaped so far. Everything lives in `arena`, the arena of the set.
pub const State = struct {
    /// The output context of every escaped (mangled) template.
    output: Names = .empty,
    /// Templates that failed to escape; they can not be called any more.
    failed: std.StringArrayHashMapUnmanaged(Bytes) = .empty,
};

const Edits = struct {
    actions: std.AutoArrayHashMapUnmanaged(*parse.Pipe, []const Bytes) = .empty,
    templates: std.AutoArrayHashMapUnmanaged(*Node, Bytes) = .empty,
    texts: std.AutoArrayHashMapUnmanaged(*Node, Bytes) = .empty,
};

const Escape = struct {
    arena: Allocator,
    trees: *parse.Trees,
    state: *State,
    output: Names = .empty,
    derived: parse.Trees = .empty,
    called: std.StringArrayHashMapUnmanaged(void) = .empty,
    edits: Edits = .{},
    range: ?*RangeContext = null,
    /// The template whose nodes are being escaped, for messages.
    tree: *const parse.Tree,
    depth: usize = 0,
    /// Lists being escaped inside one another, over all templates on the way.
    nesting: usize = 0,

    const Error = Allocator.Error;

    fn location(e: *Escape, node: *const Node) Error!Bytes {
        const before = e.tree.text[0..@min(node.pos, e.tree.text.len)];
        const line = 1 + std.mem.countScalar(u8, before, '\n');
        const start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        return std.fmt.allocPrint(e.arena, "{s}:{d}:{d}", .{ e.tree.parse_name, line, before.len - start });
    }

    fn fail(e: *Escape, node: ?*const Node, line: u32, comptime format: []const u8, args: anytype) Error!Context {
        const c = try transition.failed(e.arena, format, args);
        // `failed` always sets the failure.
        c.failure.?.line = line;
        if (node) |n| c.failure.?.location = try e.location(n);
        return c;
    }

    fn nodeText(e: *Escape, node: *const Node) Error!Bytes {
        var out: Writer.Allocating = .init(e.arena);
        parse.writeNode(&out.writer, node, false) catch return error.OutOfMemory;
        return out.written();
    }

    fn node_(e: *Escape, c: Context, node: *Node) Error!Context {
        switch (node.data) {
            .action => |pipe| return e.action(c, node, pipe),
            .@"break", .@"continue" => {
                // The parser allows these only inside a range, so `range` and, later, `node` are set.
                var recorded = c;
                recorded.node = node;
                if (node.data == .@"break") try e.range.?.breaks.append(e.arena, recorded) else try e.range.?.continues.append(e.arena, recorded);
                return .{ .state = .dead };
            },
            .@"if" => |clause| return e.branches(c, node, clause, "if"),
            .range => |clause| return e.branches(c, node, clause, "range"),
            .with => |clause| return e.branches(c, node, clause, "with"),
            .template => |call| {
                const result = try e.escapeTree(c, node, call.name);
                if (!std.mem.eql(u8, result.name, call.name)) try e.edits.templates.put(e.arena, node, result.name);
                return result.context;
            },
            .text => |text| return e.textNode(c, node, text),
            else => return e.fail(node, node.line, "escaping {s} is unimplemented", .{try e.nodeText(node)}),
        }
    }

    fn action(e: *Escape, start: Context, node: *Node, pipe: *parse.Pipe) Error!Context {
        if (pipe.decl.items.len != 0) return start;
        var c = nudge(start);
        for (pipe.cmds.items, 0..) |command, position| {
            const first = command.args.items[0];
            if (first.data != .identifier or !isPredefined(first.data.identifier)) continue;
            if (position < pipe.cmds.items.len - 1 or
                c.state == .attr and c.delim == .space_or_tag_end and std.mem.eql(u8, first.data.identifier, "html"))
            {
                return e.fail(node, node.line, "predefined escaper \"{s}\" disallowed in template", .{first.data.identifier});
            }
        }
        var names: std.ArrayList(Bytes) = .empty;
        const a = e.arena;
        switch (c.state) {
            .err => return c,
            .url, .css_dq_str, .css_sq_str, .css_dq_url, .css_sq_url, .css_url => {
                switch (c.url_part) {
                    .none, .pre_query => {
                        if (c.url_part == .none) try names.append(a, Escaper.name(.urlfilter));
                        const css = c.state == .css_dq_str or c.state == .css_sq_str;
                        try names.append(a, if (css) Escaper.name(.cssescaper) else Escaper.name(.urlnormalizer));
                    },
                    .query_or_frag => try names.append(a, Escaper.name(.urlescaper)),
                    .unknown => return e.fail(node, node.line, "{s} appears in an ambiguous context within a URL", .{try e.nodeText(node)}),
                }
            },
            .meta_content, .attr => {},
            .meta_content_url => try names.append(a, Escaper.name(.urlfilter)),
            .js => {
                try names.append(a, Escaper.name(.jsvalescaper));
                // A slash after a value divides.
                c.js_ctx = .div_op;
            },
            .js_dq_str, .js_sq_str => try names.append(a, Escaper.name(.jsstrescaper)),
            .js_tmpl_lit => try names.append(a, Escaper.name(.jstmpllitescaper)),
            .js_regexp => try names.append(a, Escaper.name(.jsregexpescaper)),
            .css => try names.append(a, Escaper.name(.cssvaluefilter)),
            .text => try names.append(a, Escaper.name(.htmlescaper)),
            .rcdata => try names.append(a, Escaper.name(.rcdataescaper)),
            .attr_name, .tag => {
                c.state = .attr_name;
                try names.append(a, Escaper.name(.htmlnamefilter));
            },
            .srcset => try names.append(a, Escaper.name(.srcsetescaper)),
            else => if (c.state.isComment()) {
                try names.append(a, Escaper.name(.commentescaper));
            } else return e.fail(node, node.line, "unexpected state {t}", .{c.state}),
        }
        switch (c.delim) {
            .none => {},
            .space_or_tag_end => try names.append(a, Escaper.name(.nospaceescaper)),
            else => try names.append(a, Escaper.name(.attrescaper)),
        }
        try e.edits.actions.put(a, pipe, names.items);
        return c;
    }

    fn join(e: *Escape, a: Context, b: Context, node: *const Node, node_name: Bytes) Error!Context {
        if (a.state == .err) return a;
        if (b.state == .err) return b;
        if (a.state == .dead) return b;
        if (b.state == .dead) return a;
        if (a.eql(b)) return a;
        var c = a;
        c.url_part = b.url_part;
        if (c.eql(b)) {
            // Contexts that differ only in the part of the URL.
            c.url_part = .unknown;
            return c;
        }
        c = a;
        c.js_ctx = b.js_ctx;
        if (c.eql(b)) {
            c.js_ctx = .unknown;
            return c;
        }
        const x = nudge(a);
        const y = nudge(b);
        if (!(x.eql(a) and y.eql(b))) {
            const joined = try e.join(x, y, node, node_name);
            if (joined.state != .err) return joined;
        }
        return e.fail(node, 0, "{{{{{s}}}}} branches end in different contexts: {f}, {f}", .{ node_name, a, b });
    }

    fn branches(e: *Escape, c: Context, node: *Node, b: parse.Branch, name: Bytes) Error!Context {
        const is_range = node.data == .range;
        if (is_range) try e.pushRange();
        var c0 = try e.list(c, b.list);
        if (is_range) {
            if (c0.state != .err) c0 = try e.joinRange(c0, e.range.?);
            e.range = e.range.?.outer;
            if (c0.state == .err) return c0;
            // The list may run again, starting where it ended.
            try e.pushRange();
            const c1 = (try e.conditionally(c0, b.list, null)).context;
            c0 = try e.join(c0, c1, node, name);
            if (c0.state == .err) {
                e.range = e.range.?.outer;
                return e.prefixed(c0, "on range loop re-entry: ", node.line);
            }
            c0 = try e.joinRange(c0, e.range.?);
            e.range = e.range.?.outer;
            if (c0.state == .err) return c0;
        }
        const c1 = if (b.else_list) |other| try e.list(c, other) else c;
        return e.join(c0, c1, node, name);
    }

    fn pushRange(e: *Escape) Error!void {
        const range = try e.arena.create(RangeContext);
        range.* = .{ .outer = e.range };
        e.range = range;
    }

    fn prefixed(e: *Escape, c: Context, prefix: Bytes, line: u32) Error!Context {
        // Only called with a context in the state err, which `failed` made.
        const failure = c.failure.?;
        failure.line = line;
        failure.description = try std.mem.concat(e.arena, u8, &.{ prefix, failure.description });
        return c;
    }

    fn joinRange(e: *Escape, start: Context, range: *RangeContext) Error!Context {
        var c0 = start;
        for (range.breaks.items) |c| {
            c0 = try e.join(c0, c, c.node.?, "range");
            if (c0.state == .err) return e.prefixed(c0, "at range loop break: ", c.node.?.line);
        }
        for (range.continues.items) |c| {
            c0 = try e.join(c0, c, c.node.?, "range");
            if (c0.state == .err) return e.prefixed(c0, "at range loop continue: ", c.node.?.line);
        }
        return c0;
    }

    fn list(e: *Escape, start: Context, l: *const parse.List) Error!Context {
        var c = start;
        if (e.nesting >= exec.max_nesting) return e.fail(null, 0, "templates are nested too deeply", .{});
        e.nesting += 1;
        defer e.nesting -= 1;
        for (l.items) |node| {
            c = try e.node_(c, node);
            // After a failure nothing is kept, so the rest is not looked at.
            if (c.state == .dead or c.state == .err) break;
        }
        return c;
    }

    const Accept = struct { at: Context, name: Bytes };

    /// Escapes `l` apart, and keeps what that did only when the result fits `accept`.
    fn conditionally(e: *Escape, c: Context, l: *const parse.List, accept: ?Accept) Error!struct { context: Context, ok: bool } {
        var sub: Escape = .{ .arena = e.arena, .trees = e.trees, .state = e.state, .range = e.range, .tree = e.tree, .depth = e.depth, .nesting = e.nesting };
        sub.output = try e.output.clone(e.arena);
        const result = try sub.list(c, l);
        var ok = false;
        if (accept) |a| {
            ok = result.state != .err and (!sub.called.contains(a.name) or a.at.eql(result));
        }
        if (ok) {
            const a = e.arena;
            for (sub.output.keys(), sub.output.values()) |k, v| try e.output.put(a, k, v);
            for (sub.derived.keys(), sub.derived.values()) |k, v| try e.derived.put(a, k, v);
            for (sub.called.keys()) |k| try e.called.put(a, k, {});
            for (sub.edits.actions.keys(), sub.edits.actions.values()) |k, v| try e.edits.actions.put(a, k, v);
            for (sub.edits.templates.keys(), sub.edits.templates.values()) |k, v| try e.edits.templates.put(a, k, v);
            for (sub.edits.texts.keys(), sub.edits.texts.values()) |k, v| try e.edits.texts.put(a, k, v);
        }
        return .{ .context = result, .ok = ok };
    }

    fn template(e: *Escape, name: Bytes) ?*parse.Tree {
        if (e.state.failed.contains(name)) return null;
        return e.trees.get(name) orelse e.derived.get(name);
    }

    fn escapeTree(e: *Escape, c: Context, node: ?*const Node, name: Bytes) Error!struct { context: Context, name: Bytes } {
        const mangled = try c.mangle(e.arena, name);
        try e.called.put(e.arena, mangled, {});
        if (e.output.get(mangled)) |out| return .{ .context = out, .name = mangled };
        const line: u32 = if (node) |n| n.line else 0;
        var tree = e.template(name) orelse {
            const failure = if (e.trees.contains(name))
                try e.fail(node, line, "\"{s}\" is an incomplete or empty template", .{name})
            else
                try e.fail(node, line, "no such template \"{s}\"", .{name});
            return .{ .context = failure, .name = mangled };
        };
        if (!std.mem.eql(u8, mangled, name)) {
            tree = e.template(mangled) orelse blk: {
                const copy = try e.arena.create(parse.Tree);
                copy.* = .{ .name = mangled, .parse_name = tree.parse_name, .text = tree.text, .root = try parse.copyList(e.arena, tree.root) };
                try e.derived.put(e.arena, mangled, copy);
                break :blk copy;
            };
        }
        // Every context a template is called in escapes it once, so the depth is that of the calls.
        if (e.depth > exec.max_template_depth) return .{ .context = try e.fail(node, line, "template calls are nested too deeply", .{}), .name = mangled };
        const caller = e.tree;
        e.tree = tree;
        e.depth += 1;
        defer {
            e.tree = caller;
            e.depth -= 1;
        }
        return .{ .context = try e.outputContext(c, tree), .name = mangled };
    }

    fn outputContext(e: *Escape, c: Context, tree: *parse.Tree) Error!Context {
        // A recursive template is first assumed to end where it starts, then where that attempt ended.
        var first = try e.body(c, tree);
        // From a failed context nothing can come right; trying again would double the work at every call.
        if (!first.ok and first.context.state != .err) {
            const second = try e.body(first.context, tree);
            if (second.ok) first = second;
        }
        if (!first.ok and first.context.state != .err) {
            const root: Node = .{ .pos = if (tree.root.items.len > 0) tree.root.items[0].pos else 0, .data = .end };
            return e.fail(&root, 0, "cannot compute output context for template {s}", .{tree.name});
        }
        return first.context;
    }

    const Result = struct { context: Context, ok: bool };

    fn body(e: *Escape, c: Context, tree: *parse.Tree) Error!Result {
        try e.output.put(e.arena, tree.name, c);
        const result = try e.conditionally(c, tree.root, .{ .at = c, .name = tree.name });
        return .{ .context = result.context, .ok = result.ok };
    }

    fn textNode(e: *Escape, start: Context, node: *Node, s: Bytes) Error!Context {
        const a = e.arena;
        var c = start;
        var written: usize = 0;
        var i: usize = 0;
        var out: std.ArrayList(u8) = .empty;
        while (i != s.len) {
            const after = try contextAfterText(a, c, s[i..]);
            const c1 = after.context;
            const next = i + after.read;
            if (c.state == .text or c.state == .rcdata) {
                var end = next;
                if (c1.state != c.state) {
                    var j = end;
                    while (j > i) : (j -= 1) if (s[j - 1] == '<') {
                        end = j - 1;
                        break;
                    };
                }
                for (i..end) |j| {
                    if (s[j] == '<' and !std.ascii.startsWithIgnoreCase(s[j..], "<!DOCTYPE")) {
                        try out.appendSlice(a, s[written..j]);
                        try out.appendSlice(a, "&lt;");
                        written = j + 1;
                    }
                }
            } else if (c.state.isComment() and c.delim == .none) {
                switch (c.state) {
                    .js_block_cmt => {
                        const chunk = s[written..next];
                        const newline = std.mem.findAny(u8, chunk, "\n\r") != null or std.mem.find(u8, chunk, "\u{2028}") != null or std.mem.find(u8, chunk, "\u{2029}") != null;
                        try out.append(a, if (newline) '\n' else ' ');
                    },
                    .css_block_cmt => try out.append(a, ' '),
                    else => {},
                }
                written = next;
            }
            if (c.state != c1.state and c1.state.isComment() and c1.delim == .none) {
                var comment_start = next - 2;
                if (c1.state == .html_cmt or c1.state == .js_html_open_cmt) comment_start -= 2 else if (c1.state == .js_html_close_cmt) comment_start -= 1;
                try out.appendSlice(a, s[written..comment_start]);
                written = next;
            }
            if (c.state.inScriptLiteral() and containsScriptTag(s[i..next])) {
                try out.appendSlice(a, s[written..i]);
                try escapeScriptTags(a, &out, s[i..next]);
                written = next;
            }
            if (i == next and c.state == c1.state) return e.fail(node, 0, "no progress on {f}", .{c});
            c = c1;
            i = next;
        }
        if (written != 0 and c.state != .err) {
            if (!c.state.isComment() or c.delim != .none) try out.appendSlice(a, s[written..]);
            try e.edits.texts.put(a, node, out.items);
        }
        return c;
    }

    fn commit(e: *Escape) Error!void {
        const a = e.arena;
        for (e.output.keys(), e.output.values()) |k, v| try e.state.output.put(a, k, v);
        for (e.derived.keys(), e.derived.values()) |k, v| try e.trees.put(a, k, v);
        for (e.edits.actions.keys(), e.edits.actions.values()) |pipe, names| try ensurePipelineContains(a, pipe, names);
        for (e.edits.templates.keys(), e.edits.templates.values()) |node, name| node.data.template.name = name;
        for (e.edits.texts.keys(), e.edits.texts.values()) |node, text| node.data = .{ .text = text };
    }
};

fn scriptTagAt(s: Bytes) bool {
    for ([_]Bytes{ "<script", "</script", "<!--" }) |tag| if (std.ascii.startsWithIgnoreCase(s, tag)) return true;
    return false;
}

fn containsScriptTag(s: Bytes) bool {
    for (0..s.len) |i| if (scriptTagAt(s[i..])) return true;
    return false;
}

fn escapeScriptTags(arena: Allocator, out: *std.ArrayList(u8), s: Bytes) Allocator.Error!void {
    for (s, 0..) |byte, i| {
        if (byte == '<' and scriptTagAt(s[i..])) try out.appendSlice(arena, "\\x3C") else try out.append(arena, byte);
    }
}

fn contextAfterText(arena: Allocator, start: Context, s: Bytes) Allocator.Error!transition.Step {
    var c = start;
    if (c.delim == .none) {
        const end = transition.tSpecialTagEnd(c, s);
        // A special end tag such as </script> is here.
        if (end.read == 0) return end;
        return transition.step(arena, c, s[0..end.read]);
    }
    // Inside an attribute value.
    const found = std.mem.findAny(u8, s, c.delim.ends());
    const i = found orelse s.len;
    if (c.delim == .space_or_tag_end) {
        if (std.mem.findAny(u8, s[0..i], "\"'<=`")) |j| {
            var out: Writer.Allocating = .init(arena);
            @import("value.zig").quote(&out.writer, s[0..i]) catch return error.OutOfMemory;
            return .{ .context = try transition.failed(arena, "\"{s}{c}\" in unquoted attr: {s}", .{ if (s[j] == '"') "\\" else "", s[j], out.written() }), .read = s.len };
        }
    }
    if (found == null) {
        // The whole value is still to come; see it as the browser will.
        var u = try transition.unescapeHtml(arena, s);
        while (u.len != 0) {
            const after = try transition.step(arena, c, u);
            if (after.read == 0 and after.context.state == c.state) return .{ .context = try transition.failed(arena, "no progress in an attribute", .{}), .read = s.len };
            c = after.context;
            u = u[after.read..];
        }
        return .{ .context = c, .read = s.len };
    }
    var element = c.element;
    if (c.state == .attr and c.element == .script and c.attr == .script_type and !transition.isJsType(s[0..i])) element = .none;
    return .{ .context = .{ .state = .tag, .element = element }, .read = if (c.delim != .space_or_tag_end) i + 1 else i };
}

fn nudge(c: Context) Context {
    var next = c;
    switch (c.state) {
        .tag => next.state = .attr_name,
        .before_value => {
            next.state = transition.attrStartState(c.attr);
            next.delim = .space_or_tag_end;
            next.attr = .none;
        },
        .after_name => {
            next.state = .attr_name;
            next.attr = .none;
        },
        else => {},
    }
    return next;
}

fn isPredefined(name: Bytes) bool {
    return std.mem.eql(u8, name, "html") or std.mem.eql(u8, name, "urlquery");
}

/// The predefined escaper that does the same job, if there is one.
fn normalized(name: Bytes) Bytes {
    const escaper = Escaper.named(name) orelse return name;
    return switch (escaper) {
        .attrescaper, .htmlescaper, .rcdataescaper => "html",
        .urlescaper, .urlnormalizer => "urlquery",
        else => name,
    };
}

fn redundant(last: Bytes, next: Bytes) bool {
    const a = Escaper.named(last) orelse return false;
    const b = Escaper.named(next) orelse return false;
    return switch (a) {
        .commentescaper => b == .attrescaper or b == .htmlescaper,
        .cssescaper, .jsregexpescaper, .jsstrescaper, .jstmpllitescaper => b == .attrescaper,
        .urlescaper => b == .urlnormalizer,
        else => false,
    };
}

fn identifierCommand(arena: Allocator, name: Bytes, pos: u32) Allocator.Error!parse.Command {
    const node = try arena.create(Node);
    node.* = .{ .pos = pos, .data = .{ .identifier = name } };
    var command: parse.Command = .{};
    try command.args.append(arena, node);
    return command;
}

fn appendCommand(arena: Allocator, commands: *std.ArrayList(parse.Command), command: parse.Command) Allocator.Error!void {
    if (commands.items.len > 0) {
        const last = commands.items[commands.items.len - 1].args.items[0];
        const next = command.args.items[0];
        if (last.data == .identifier and next.data == .identifier and redundant(last.data.identifier, next.data.identifier)) return;
    }
    try commands.append(arena, command);
}

/// Appends the escapers in `names` to the pipeline, unless it ends in one that does the same.
pub fn ensurePipelineContains(arena: Allocator, pipe: *parse.Pipe, names: []const Bytes) Allocator.Error!void {
    if (names.len == 0) return;
    const wanted = try arena.dupe(Bytes, names);
    var length = pipe.cmds.items.len;
    if (length > 0) {
        const last = pipe.cmds.items[length - 1];
        const first = last.args.items[0];
        if (first.data == .identifier and isPredefined(first.data.identifier)) {
            const name = first.data.identifier;
            if (pipe.cmds.items.len == 1 and last.args.items.len > 1) {
                // {{ html . .X }} becomes {{ _eval_args_ . .X | html }}.
                var args = try last.args.clone(arena);
                args.items[0] = (try identifierCommand(arena, Escaper.name(.eval_args), first.pos)).args.items[0];
                pipe.cmds.items[length - 1] = .{ .args = args };
                try appendCommand(arena, &pipe.cmds, try identifierCommand(arena, name, pipe.pos));
                length += 1;
            }
            var duplicate = false;
            for (wanted) |*other| if (std.mem.eql(u8, name, normalized(other.*))) {
                other.* = name;
                duplicate = true;
            };
            if (duplicate) length -= 1;
        }
    }
    var commands: std.ArrayList(parse.Command) = .empty;
    try commands.appendSlice(arena, pipe.cmds.items[0..length]);
    const inserted = commands.items.len;
    for (wanted) |name| {
        const present = for (commands.items[0..inserted]) |command| {
            const first = command.args.items[0];
            if (first.data == .identifier and std.mem.eql(u8, normalized(first.data.identifier), normalized(name))) break true;
        } else false;
        if (!present) try appendCommand(arena, &commands, try identifierCommand(arena, name, pipe.pos));
    }
    pipe.cmds = commands;
}

/// The context after a page that is `text`, for tests.
pub fn contextOf(arena: Allocator, text: Bytes) Allocator.Error!Context {
    var trees: parse.Trees = .empty;
    var state: State = .{};
    var root: parse.List = .empty;
    const tree: parse.Tree = .{ .name = "", .parse_name = "", .text = text, .root = &root };
    var e: Escape = .{ .arena = arena, .trees = &trees, .state = &state, .tree = &tree };
    var node: Node = .{ .pos = 0, .data = .{ .text = text } };
    return e.textNode(.{}, &node, text);
}

/// Escapes the template `name`, which must start and end in text, and everything it calls.
/// Gives the message when it can not, and then the template can not be executed.
pub fn escape(arena: Allocator, trees: *parse.Trees, state: *State, name: Bytes) Allocator.Error!?Bytes {
    if (state.failed.get(name)) |message| return message;
    // The caller checked that the set has `name`.
    var e: Escape = .{ .arena = arena, .trees = trees, .state = state, .tree = trees.get(name).? };
    e.output = try state.output.clone(arena);
    const result = try e.escapeTree(.{}, null, name);
    const c = result.context;
    var message: ?Bytes = null;
    if (c.failure) |failure| {
        failure.name = name;
        message = try failure.message(arena);
    } else if (c.state != .text) {
        message = try std.fmt.allocPrint(arena, "html/template:{s}: ends in a non-text context: {f}", .{ name, c });
    }
    if (message) |m| {
        try state.failed.put(arena, name, m);
        return m;
    }
    try e.commit();
    return null;
}
