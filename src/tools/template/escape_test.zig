// Ported from: html/template/escape_test.go, content_test.go, html_test.go, css_test.go, js_test.go, transition_test.go
const std = @import("std");
const Template = @import("Template.zig");
const parse = @import("parse.zig");
const escape = @import("escape.zig");
const escapers = @import("escapers.zig");
const transition = @import("transition.zig");
const Context = transition.Context;
const Value = Template.Value;
const testing = std.testing;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const Outcome = struct { output: Bytes, failed: ?Bytes };

/// Parses `input` as the html template `name` and executes it.
fn run(arena: Allocator, name: Bytes, input: Bytes, data: Value) !Outcome {
    var template: Template = .init(testing.allocator, .html);
    defer template.deinit();
    var diag: Template.Diagnostic = .{};
    var out: std.Io.Writer.Allocating = .init(arena);
    const result = blk: {
        template.parse(name, input, &diag) catch |err| break :blk err;
        template.prepare(name, &diag) catch |err| break :blk err;
        break :blk template.execute(arena, &out.writer, name, data, &diag);
    };
    result catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .output = out.written(), .failed = try arena.dupe(u8, diag.message) };
    };
    return .{ .output = out.written(), .failed = null };
}

/// The data of TestEscape, without the marshalers and the typed nil pointer.
const escape_data: Value = .{ .map = &.{
    .{ .name = "A", .value = .{ .array = &.{ .{ .string = "<a>" }, .{ .string = "<b>" } } } },
    .{ .name = "C", .value = .{ .string = "<Cincinnati>" } },
    .{ .name = "E", .value = .{ .array = &.{} } },
    .{ .name = "F", .value = .{ .bool = false } },
    .{ .name = "G", .value = .{ .string = "<Goodbye>" } },
    .{ .name = "H", .value = .{ .string = "<Hello>" } },
    .{ .name = "I", .value = .{ .string = "${ asd `` }" } },
    .{ .name = "N", .value = .{ .int = 42 } },
    .{ .name = "T", .value = .{ .bool = true } },
    .{ .name = "U", .value = .nil },
    .{ .name = "W", .value = Value.html("&iexcl;<b class=\"foo\">Hello</b>, <textarea>O'World</textarea>!") },
} };

test "Escape" {
    var failures: usize = 0;
    for (escape_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try run(arena.allocator(), case[0], case[1], escape_data);
        if (got.failed != null or !std.mem.eql(u8, got.output, case[2])) {
            std.debug.print("{s}: want {s} got {s} {s}\n", .{ case[0], case[2], got.output, got.failed orelse "" });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

test "Errors" {
    var failures: usize = 0;
    for (error_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try run(arena.allocator(), "z", case[0], .nil);
        const good = if (case[1].len == 0) got.failed == null else got.failed != null and std.mem.find(u8, got.failed.?, case[1]) != null;
        if (!good) {
            std.debug.print("{s}: want {s} got {s}\n", .{ case[0], case[1], got.failed orelse "no error" });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

test "EscapeText" {
    var failures: usize = 0;
    for (text_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try escape.contextOf(arena.allocator(), case.input);
        if (!case.output.eql(got)) {
            std.debug.print("{s}: want {f} got {f}\n", .{ case.input, case.output, got });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

test "EnsurePipelineContains" {
    var failures: usize = 0;
    for (pipeline_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var trees: parse.Trees = .empty;
        var diag: parse.Diagnostic = .{};
        try parse.parse(a, "test", case.input, .{}, &trees, &diag);
        const pipe = trees.get("test").?.root.items[0].data.action;
        try escape.ensurePipelineContains(a, pipe, case.ids);
        var out: std.Io.Writer.Allocating = .init(a);
        try parse.writePipe(&out.writer, pipe);
        if (!std.mem.eql(u8, case.output, out.written())) {
            std.debug.print("{s}: want {s} got {s}\n", .{ case.input, case.output, out.written() });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

test "TypedContent" {
    var failures: usize = 0;
    for (typed_cases) |case| {
        const before = std.mem.find(u8, case.input, "{{.}}").?;
        const after = case.input.len - (before + 5);
        for (typed_data, case.want) |data, want| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const got = try run(arena.allocator(), "x", case.input, data);
            if (got.failed != null or !std.mem.eql(u8, got.output[before .. got.output.len - after], want)) {
                std.debug.print("{s} with {s}: want {s} got {s} {s}\n", .{ case.input, data.text().?, want, got.output, got.failed orelse "" });
                failures += 1;
            }
        }
    }
    try testing.expectEqual(0, failures);
}

const SetCase = struct { inputs: []const [2]Bytes, want: Bytes };

fn predecessor(_: ?*anyopaque, _: Allocator, args: []const Value) anyerror!Value {
    if (args.len == 1 and args[0] == .int and args[0].int > 0) return .{ .int = args[0].int - 1 };
    return error.UndefinedPredecessor;
}

test "EscapeSet" {
    const sets = [_]SetCase{
        .{ .inputs = &.{.{ "main", "" }}, .want = "" },
        .{ .inputs = &.{ .{ "main", "Hello, {{template \"helper\"}}!" }, .{ "helper", "{{\"<World>\"}}" } }, .want = "Hello, &lt;World&gt;!" },
        .{ .inputs = &.{ .{ "main", "<a onclick='a = {{template \"helper\"}};'>" }, .{ "helper", "{{\"<a>\"}}<b" } }, .want = "<a onclick='a = &#34;\\u003ca\\u003e&#34;<b;'>" },
        .{ .inputs = &.{.{ "main", "{{range .Children}}{{template \"main\" .}}{{else}}{{.X}} {{end}}" }}, .want = "foo &lt;bar&gt; baz " },
        .{ .inputs = &.{ .{ "main", "{{template \"helper\" .}}" }, .{ "helper", "{{if .Children}}<ul>{{range .Children}}<li>{{template \"main\" .}}</li>{{end}}</ul>{{else}}{{.X}}{{end}}" } }, .want = "<ul><li>foo</li><li>&lt;bar&gt;</li><li><ul><li>baz</li></ul></li></ul>" },
        .{ .inputs = &.{ .{ "main", "<blockquote>{{range .Children}}{{template \"helper\" .}}{{end}}</blockquote>" }, .{ "helper", "{{if .Children}}{{template \"main\" .}}{{else}}{{.X}}<br>{{end}}" } }, .want = "<blockquote>foo<br>&lt;bar&gt;<br><blockquote>baz<br></blockquote></blockquote>" },
        .{ .inputs = &.{ .{ "main", "<button onclick=\"title='{{template \"helper\"}}'; ...\">{{template \"helper\"}}</button>" }, .{ "helper", "{{11}} of {{\"<100>\"}}" } }, .want = "<button onclick=\"title='11 of \\u003c100\\u003e'; ...\">11 of &lt;100&gt;</button>" },
        .{ .inputs = &.{ .{ "main", "<script>var x={{template \"helper\"}}/{{\"42\"}};</script>" }, .{ "helper", "{{126}}" } }, .want = "<script>var x= 126 /\"42\";</script>" },
        .{ .inputs = &.{ .{ "main", "<script>var x=[{{template \"countdown\" 4}}];</script>" }, .{ "countdown", "{{.}}{{if .}},{{template \"countdown\" . | pred}}{{end}}" } }, .want = "<script>var x=[ 4 , 3 , 2 , 1 , 0 ];</script>" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = @import("../json.zig");
    const data: Value = .from(try json.parse(a, "{\"Children\":[{\"X\":\"foo\"},{\"X\":\"<bar>\"},{\"Children\":[{\"X\":\"baz\"}]}]}", .{}));
    for (sets) |set| {
        var source: std.ArrayList(u8) = .empty;
        for (set.inputs) |input| try source.appendSlice(a, try std.fmt.allocPrint(a, "{{{{define \"{s}\"}}}}{s}{{{{end}}}} ", .{ input[0], input[1] }));
        var template: Template = .init(testing.allocator, .html);
        defer template.deinit();
        try template.addFunc("pred", .{ .call = predecessor });
        var diag: Template.Diagnostic = .{};
        try template.parse("root", source.items, &diag);
        template.prepare("main", &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.message});
            return err;
        };
        var out: std.Io.Writer.Allocating = .init(a);
        try template.execute(a, &out.writer, "main", data, &diag);
        try testing.expectEqualStrings(set.want, out.written());
    }
}

fn expectPage(input: Bytes, data: Value, want: Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try run(arena.allocator(), "test", input, data);
    if (got.failed) |message| std.debug.print("{s}\n", .{message});
    try testing.expect(got.failed == null);
    try testing.expectEqualStrings(want, got.output);
}

// TestEscapeMap
test "EscapeMap" {
    const data: Value = .{ .map = &.{
        .{ .name = "html", .value = .{ .string = "<h1>Hi!</h1>" } },
        .{ .name = "urlquery", .value = .{ .string = "http://www.foo.com/index.html?title=main" } },
    } };
    try expectPage("{{.html | print}}", data, "&lt;h1&gt;Hi!&lt;/h1&gt;");
    try expectPage("{{.urlquery | print}}", data, "http://www.foo.com/index.html?title=main");
}

// TestEscapeMalformedPipelines, TestEscapeErrorsNotIgnorable, TestEscapeSetErrorsNotIgnorable, TestErrorOnUndefined
test "Refusals" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "{{ 0 | $ }}", "{{ 0 | $ | urlquery }}", "{{ 0 | (nil) }}", "{{ 0 | (nil) | html }}", "<a", "{{define \"test\"}}<a{{end}}{{template \"test\"}}" }) |input| {
        const got = try run(a, "test", input, .nil);
        try testing.expect(got.failed != null);
        try testing.expectEqual(0, got.output.len);
    }
    var template: Template = .init(testing.allocator, .html);
    defer template.deinit();
    var diag: Template.Diagnostic = .{};
    var out: std.Io.Writer.Allocating = .init(a);
    try testing.expectError(error.TemplateExec, template.prepare("undefined", &diag));
    try testing.expectError(error.TemplateExec, template.execute(a, &out.writer, "undefined", .nil, &diag));
    // A set that was parsed but not prepared writes nothing.
    try template.parse("x", "{{.}}", &diag);
    try testing.expectError(error.TemplateExec, template.execute(a, &out.writer, "x", .{ .string = "<" }, &diag));
    try testing.expectEqual(0, out.written().len);
}

// TestIdempotentExecute
test "IdempotentExecute" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var template: Template = .init(testing.allocator, .html);
    defer template.deinit();
    var diag: Template.Diagnostic = .{};
    try template.parse("", "{{define \"main\"}}<body>{{template \"hello\"}}</body>{{end}}", &diag);
    try template.parse("", "{{define \"hello\"}}Hello, {{\"Ladies & Gentlemen!\"}}{{end}}", &diag);
    try template.prepare("hello", &diag);
    try template.prepare("hello", &diag);
    try template.prepare("main", &diag);
    var out: std.Io.Writer.Allocating = .init(a);
    try template.execute(a, &out.writer, "hello", .nil, &diag);
    try template.execute(a, &out.writer, "main", .nil, &diag);
    try testing.expectEqualStrings("Hello, Ladies &amp; Gentlemen!<body>Hello, Ladies &amp; Gentlemen!</body>", out.written());
}

// TestCVE202656858
test "RegexpAfterBrace" {
    const cases = [_][3]Bytes{
        .{ "<script>if(true){/{{.}}/g.test(\"x\")}</script>", "a.b", "<script>if(true){/a\\.b/g.test(\"x\")}</script>" },
        .{ "<script>if(true){x=1}/{{.}}/g.test(\"x\")</script>", "a.b", "<script>if(true){x=1}/a\\.b/g.test(\"x\")</script>" },
        .{ "<script>if(true){/{{.}}/g.test(\"x\")}</script>", "./;alert(1);var q=/.", "<script>if(true){/\\.\\/;alert\\(1\\);var q=\\/\\./g.test(\"x\")}</script>" },
        .{ "<script>`${ (function(){/{{.}}/g.test(x)}) }`</script>", "a.b", "<script>`${ (function(){/a\\.b/g.test(x)}) }`</script>" },
        .{ "<script>`${ (function(){}/{{.}}/g.test(x)) }`</script>", "a.b", "<script>`${ (function(){}/a\\.b/g.test(x)) }`</script>" },
    };
    for (cases) |case| try expectPage(case[0], .{ .string = case[1] }, case[2]);
}

test "StripTags" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (strip_cases) |case| try testing.expectEqualStrings(case[1], try escapers.stripTags(arena.allocator(), case[0]));
}

fn expectEscaper(escaper: escapers.Escaper, cases: []const [2]Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| try testing.expectEqualStrings(case[1], try escaper.apply(arena.allocator(), &.{.{ .string = case[0] }}));
}

test "EscaperTables" {
    try expectEscaper(.cssvaluefilter, &css_value_cases);
    try expectEscaper(.jsstrescaper, &js_str_cases);
    try expectEscaper(.jsregexpescaper, &js_regexp_cases);
}

// TestRedundantFuncs
test "RedundantFuncs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ascii: [128]u8 = undefined;
    for (&ascii, 0..) |*byte, i| byte.* = @intCast(i);
    const inputs = typed_data ++ [_]Value{.{ .string = try std.mem.concat(a, u8, &.{ &ascii, "\u{a0}\u{100}\u{2028}\u{2029}\u{feff}\u{fdec}\u{fffd}\u{ffff}\u{1d11e}&amp;%22\\" }) }};
    const pairs = [_][2]escapers.Escaper{
        .{ .commentescaper, .attrescaper },     .{ .commentescaper, .htmlescaper }, .{ .cssescaper, .attrescaper },
        .{ .jsregexpescaper, .attrescaper },    .{ .jsstrescaper, .attrescaper },   .{ .jstmpllitescaper, .attrescaper },
        .{ .urlescaper, .urlnormalizer },
    };
    for (pairs) |pair| for (inputs) |input| {
        const want = try pair[0].apply(a, &.{input});
        try testing.expectEqualStrings(want, try pair[1].apply(a, &.{.{ .string = want }}));
    };
}

test "FindEndTag" {
    for (end_tag_cases) |case| {
        const got = transition.tSpecialTagEnd(.{ .element = std.meta.stringToEnum(transition.Element, case.tag) orelse continue }, case.s);
        try testing.expectEqual(case.want orelse case.s.len, got.read);
    }
}

test "NextJsCtx" {
    for (js_ctx_cases) |case| {
        try testing.expectEqual(case.ctx, transition.nextJsCtx(case.s, .regexp));
        try testing.expectEqual(case.ctx, transition.nextJsCtx(case.s, .div_op));
    }
    try testing.expectEqual(.regexp, transition.nextJsCtx("   ", .regexp));
    try testing.expectEqual(.div_op, transition.nextJsCtx("   ", .div_op));
}

const escape_cases = [_][3]Bytes{
    .{ "if", "{{if .T}}Hello{{end}}, {{.C}}!", "Hello, &lt;Cincinnati&gt;!" },
    .{ "else", "{{if .F}}{{.H}}{{else}}{{.G}}{{end}}!", "&lt;Goodbye&gt;!" },
    .{ "overescaping1", "Hello, {{.C | html}}!", "Hello, &lt;Cincinnati&gt;!" },
    .{ "overescaping2", "Hello, {{html .C}}!", "Hello, &lt;Cincinnati&gt;!" },
    .{ "overescaping3", "{{with .C}}{{$msg := .}}Hello, {{$msg}}!{{end}}", "Hello, &lt;Cincinnati&gt;!" },
    .{ "assignment", "{{if $x := .H}}{{$x}}{{end}}", "&lt;Hello&gt;" },
    .{ "withBody", "{{with .H}}{{.}}{{end}}", "&lt;Hello&gt;" },
    .{ "withElse", "{{with .E}}{{.}}{{else}}{{.H}}{{end}}", "&lt;Hello&gt;" },
    .{ "rangeBody", "{{range .A}}{{.}}{{end}}", "&lt;a&gt;&lt;b&gt;" },
    .{ "rangeElse", "{{range .E}}{{.}}{{else}}{{.H}}{{end}}", "&lt;Hello&gt;" },
    .{ "nonStringValue", "{{.T}}", "true" },
    .{ "untypedNilValue", "{{.U}}", "" },
    .{ "constant", "<a href=\"/search?q={{\"'a<b'\"}}\">", "<a href=\"/search?q=%27a%3cb%27\">" },
    .{ "multipleAttrs", "<a b=1 c={{.H}}>", "<a b=1 c=&lt;Hello&gt;>" },
    .{ "urlStartRel", "<a href='{{\"/foo/bar?a=b&c=d\"}}'>", "<a href='/foo/bar?a=b&amp;c=d'>" },
    .{ "urlStartAbsOk", "<a href='{{\"http://example.com/foo/bar?a=b&c=d\"}}'>", "<a href='http://example.com/foo/bar?a=b&amp;c=d'>" },
    .{ "protocolRelativeURLStart", "<a href='{{\"//example.com:8000/foo/bar?a=b&c=d\"}}'>", "<a href='//example.com:8000/foo/bar?a=b&amp;c=d'>" },
    .{ "pathRelativeURLStart", "<a href=\"{{\"/javascript:80/foo/bar\"}}\">", "<a href=\"/javascript:80/foo/bar\">" },
    .{ "dangerousURLStart", "<a href='{{\"javascript:alert(%22pwned%22)\"}}'>", "<a href='#ZgotmplZ'>" },
    .{ "dangerousURLStart2", "<a href='  {{\"javascript:alert(%22pwned%22)\"}}'>", "<a href='  #ZgotmplZ'>" },
    .{ "nonHierURL", "<a href={{\"mailto:Muhammed \\\"The Greatest\\\" Ali <m.ali@example.com>\"}}>", "<a href=mailto:Muhammed%20%22The%20Greatest%22%20Ali%20%3cm.ali@example.com%3e>" },
    .{ "urlPath", "<a href='http://{{\"javascript:80\"}}/foo'>", "<a href='http://javascript:80/foo'>" },
    .{ "urlQuery", "<a href='/search?q={{.H}}'>", "<a href='/search?q=%3cHello%3e'>" },
    .{ "urlFragment", "<a href='/faq#{{.H}}'>", "<a href='/faq#%3cHello%3e'>" },
    .{ "urlBranch", "<a href=\"{{if .F}}/foo?a=b{{else}}/bar{{end}}\">", "<a href=\"/bar\">" },
    .{ "urlBranchConflictMoot", "<a href=\"{{if .T}}/foo?a={{else}}/bar#{{end}}{{.C}}\">", "<a href=\"/foo?a=%3cCincinnati%3e\">" },
    .{ "jsStrValue", "<button onclick='alert({{.H}})'>", "<button onclick='alert(&#34;\\u003cHello\\u003e&#34;)'>" },
    .{ "jsNumericValue", "<button onclick='alert({{.N}})'>", "<button onclick='alert( 42 )'>" },
    .{ "jsBoolValue", "<button onclick='alert({{.T}})'>", "<button onclick='alert( true )'>" },
    .{ "jsNilValueUntyped", "<button onclick='alert(typeof{{.U}})'>", "<button onclick='alert(typeof null )'>" },
    .{ "jsObjValue", "<button onclick='alert({{.A}})'>", "<button onclick='alert([&#34;\\u003ca\\u003e&#34;,&#34;\\u003cb\\u003e&#34;])'>" },
    .{ "jsObjValueScript", "<script>alert({{.A}})</script>", "<script>alert([\"\\u003ca\\u003e\",\"\\u003cb\\u003e\"])</script>" },
    .{ "scriptTypeSpace", "<script type=\" \">{{.H}}</script>", "<script type=\" \">\"\\u003cHello\\u003e\"</script>" },
    .{ "scriptTypeTab", "<script type=\"\t\">{{.H}}</script>", "<script type=\"\t\">\"\\u003cHello\\u003e\"</script>" },
    .{ "scriptTypeEmpty", "<script type=\"\">{{.H}}</script>", "<script type=\"\">\"\\u003cHello\\u003e\"</script>" },
    .{ "jsObjValueNotOverEscaped", "<button onclick='alert({{.A | html}})'>", "<button onclick='alert([&#34;\\u003ca\\u003e&#34;,&#34;\\u003cb\\u003e&#34;])'>" },
    .{ "jsStr", "<button onclick='alert(&quot;{{.H}}&quot;)'>", "<button onclick='alert(&quot;\\u003cHello\\u003e&quot;)'>" },
    .{ "jsStrNotUnderEscaped", "<button onclick='alert({{.C | urlquery}})'>", "<button onclick='alert(&#34;%3CCincinnati%3E&#34;)'>" },
    .{ "jsRe", "<button onclick='alert(/{{\"foo+bar\"}}/.test(\"\"))'>", "<button onclick='alert(/foo\\u002bbar/.test(\"\"))'>" },
    .{ "jsReBlank", "<script>alert(/{{\"\"}}/.test(\"\"));</script>", "<script>alert(/(?:)/.test(\"\"));</script>" },
    .{ "jsReAmbigOk", "<script>{{if true}}var x = 1{{end}}</script>", "<script>var x = 1</script>" },
    .{ "styleBidiKeywordPassed", "<p style=\"dir: {{\"ltr\"}}\">", "<p style=\"dir: ltr\">" },
    .{ "styleBidiPropNamePassed", "<p style=\"border-{{\"left\"}}: 0; border-{{\"right\"}}: 1in\">", "<p style=\"border-left: 0; border-right: 1in\">" },
    .{ "styleExpressionBlocked", "<p style=\"width: {{\"expression(alert(1337))\"}}\">", "<p style=\"width: ZgotmplZ\">" },
    .{ "styleTagSelectorPassed", "<style>{{\"p\"}} { color: pink }</style>", "<style>p { color: pink }</style>" },
    .{ "styleIDPassed", "<style>p{{\"#my-ID\"}} { font: Arial }</style>", "<style>p#my-ID { font: Arial }</style>" },
    .{ "styleClassPassed", "<style>p{{\".my_class\"}} { font: Arial }</style>", "<style>p.my_class { font: Arial }</style>" },
    .{ "styleQuantityPassed", "<a style=\"left: {{\"2em\"}}; top: {{0}}\">", "<a style=\"left: 2em; top: 0\">" },
    .{ "stylePctPassed", "<table style=width:{{\"100%\"}}>", "<table style=width:100%>" },
    .{ "styleColorPassed", "<p style=\"color: {{\"#8ff\"}}; background: {{\"#000\"}}\">", "<p style=\"color: #8ff; background: #000\">" },
    .{ "styleObfuscatedExpressionBlocked", "<p style=\"width: {{\"  e\\\\78preS\\x00Sio/**/n(alert(1337))\"}}\">", "<p style=\"width: ZgotmplZ\">" },
    .{ "styleMozBindingBlocked", "<p style=\"{{\"-moz-binding(alert(1337))\"}}: ...\">", "<p style=\"ZgotmplZ: ...\">" },
    .{ "styleObfuscatedMozBindingBlocked", "<p style=\"{{\"  -mo\\\\7a-B\\x00I/**/nding(alert(1337))\"}}: ...\">", "<p style=\"ZgotmplZ: ...\">" },
    .{ "styleFontNameString", "<p style='font-family: \"{{\"Times New Roman\"}}\"'>", "<p style='font-family: \"Times New Roman\"'>" },
    .{ "styleFontNameString", "<p style='font-family: \"{{\"Times New Roman\"}}\", \"{{\"sans-serif\"}}\"'>", "<p style='font-family: \"Times New Roman\", \"sans-serif\"'>" },
    .{ "styleFontNameUnquoted", "<p style='font-family: {{\"Times New Roman\"}}'>", "<p style='font-family: Times New Roman'>" },
    .{ "styleURLQueryEncoded", "<p style=\"background: url(/img?name={{\"O'Reilly Animal(1)<2>.png\"}})\">", "<p style=\"background: url(/img?name=O%27Reilly%20Animal%281%29%3c2%3e.png)\">" },
    .{ "styleQuotedURLQueryEncoded", "<p style=\"background: url('/img?name={{\"O'Reilly Animal(1)<2>.png\"}}')\">", "<p style=\"background: url('/img?name=O%27Reilly%20Animal%281%29%3c2%3e.png')\">" },
    .{ "styleStrQueryEncoded", "<p style=\"background: '/img?name={{\"O'Reilly Animal(1)<2>.png\"}}'\">", "<p style=\"background: '/img?name=O%27Reilly%20Animal%281%29%3c2%3e.png'\">" },
    .{ "styleURLBadProtocolBlocked", "<a style=\"background: url('{{\"javascript:alert(1337)\"}}')\">", "<a style=\"background: url('#ZgotmplZ')\">" },
    .{ "styleStrBadProtocolBlocked", "<a style=\"background: '{{\"vbscript:alert(1337)\"}}'\">", "<a style=\"background: '#ZgotmplZ'\">" },
    .{ "styleStrEncodedProtocolEncoded", "<a style=\"background: '{{\"javascript\\\\3a alert(1337)\"}}'\">", "<a style=\"background: 'javascript\\\\3a alert\\28 1337\\29 '\">" },
    .{ "styleURLGoodProtocolPassed", "<a style=\"background: url('{{\"http://oreilly.com/O'Reilly Animals(1)<2>;{}.html\"}}')\">", "<a style=\"background: url('http://oreilly.com/O%27Reilly%20Animals%281%29%3c2%3e;%7b%7d.html')\">" },
    .{ "styleStrGoodProtocolPassed", "<a style=\"background: '{{\"http://oreilly.com/O'Reilly Animals(1)<2>;{}.html\"}}'\">", "<a style=\"background: 'http\\3a\\2f\\2foreilly.com\\2fO\\27Reilly Animals\\28 1\\29\\3c 2\\3e\\3b\\7b\\7d.html'\">" },
    .{ "styleURLEncodedForHTMLInAttr", "<a style=\"background: url('{{\"/search?img=foo&size=icon\"}}')\">", "<a style=\"background: url('/search?img=foo&amp;size=icon')\">" },
    .{ "styleURLNotEncodedForHTMLInCdata", "<style>body { background: url('{{\"/search?img=foo&size=icon\"}}') }</style>", "<style>body { background: url('/search?img=foo&size=icon') }</style>" },
    .{ "styleURLMixedCase", "<p style=\"background: URL(#{{.H}})\">", "<p style=\"background: URL(#%3cHello%3e)\">" },
    .{ "stylePropertyPairPassed", "<a style='{{\"color: red\"}}'>", "<a style='color: red'>" },
    .{ "styleStrSpecialsEncoded", "<a style=\"font-family: '{{\"/**/'\\\";:// \\\\\"}}', &quot;{{\"/**/'\\\";:// \\\\\"}}&quot;\">", "<a style=\"font-family: '\\2f**\\2f\\27\\22\\3b\\3a\\2f\\2f  \\\\', &quot;\\2f**\\2f\\27\\22\\3b\\3a\\2f\\2f  \\\\&quot;\">" },
    .{ "styleURLSpecialsEncoded", "<a style=\"border-image: url({{\"/**/'\\\";:// \\\\\"}}), url(&quot;{{\"/**/'\\\";:// \\\\\"}}&quot;), url('{{\"/**/'\\\";:// \\\\\"}}'), 'http://www.example.com/?q={{\"/**/'\\\";:// \\\\\"}}''\">", "<a style=\"border-image: url(/**/%27%22;://%20%5c), url(&quot;/**/%27%22;://%20%5c&quot;), url('/**/%27%22;://%20%5c'), 'http://www.example.com/?q=%2f%2a%2a%2f%27%22%3b%3a%2f%2f%20%5c''\">" },
    .{ "HTML comment", "<b>Hello, <!-- name of world -->{{.C}}</b>", "<b>Hello, &lt;Cincinnati&gt;</b>" },
    .{ "HTML comment not first < in text node.", "<<!-- -->!--", "&lt;!--" },
    .{ "HTML normalization 1", "a < b", "a &lt; b" },
    .{ "HTML normalization 2", "a << b", "a &lt;&lt; b" },
    .{ "HTML normalization 3", "a<<!-- --><!-- -->b", "a&lt;b" },
    .{ "HTML doctype not normalized", "<!DOCTYPE html>Hello, World!", "<!DOCTYPE html>Hello, World!" },
    .{ "HTML doctype not case-insensitive", "<!doCtYPE htMl>Hello, World!", "<!doCtYPE htMl>Hello, World!" },
    .{ "No doctype injection", "<!{{\"DOCTYPE\"}}", "&lt;!DOCTYPE" },
    .{ "Split HTML comment", "<b>Hello, <!-- name of {{if .T}}city -->{{.C}}{{else}}world -->{{.W}}{{end}}</b>", "<b>Hello, &lt;Cincinnati&gt;</b>" },
    .{ "JS line comment", "<script>for (;;) { if (c()) break// foo not a label\nfoo({{.T}});}</script>", "<script>for (;;) { if (c()) break\nfoo( true );}</script>" },
    .{ "JS multiline block comment", "<script>for (;;) { if (c()) break/* foo not a label\n */foo({{.T}});}</script>", "<script>for (;;) { if (c()) break\nfoo( true );}</script>" },
    .{ "JS single-line block comment", "<script>for (;;) {\nif (c()) break/* foo a label */foo;x({{.T}});}</script>", "<script>for (;;) {\nif (c()) break foo;x( true );}</script>" },
    .{ "JS block comment flush with mathematical division", "<script>var a/*b*//c\nd</script>", "<script>var a /c\nd</script>" },
    .{ "JS mixed comments", "<script>var a/*b*///c\nd</script>", "<script>var a \nd</script>" },
    .{ "JS HTML-like comments", "<script>before <!-- beep\nbetween\nbefore-->boop\n</script>", "<script>before \nbetween\nbefore\n</script>" },
    .{ "JS hashbang comment", "<script>#! beep\n</script>", "<script>\n</script>" },
    .{ "Special tags in <script> string literals", "<script>var a = \"asd < 123 <!-- 456 < fgh <script jkl < 789 </script\"</script>", "<script>var a = \"asd < 123 \\x3C!-- 456 < fgh \\x3Cscript jkl < 789 \\x3C/script\"</script>" },
    .{ "Special tags in <script> string literals (mixed case)", "<script>var a = \"<!-- <ScripT </ScripT\"</script>", "<script>var a = \"\\x3C!-- \\x3CScripT \\x3C/ScripT\"</script>" },
    .{ "Special tags in <script> regex literals (mixed case)", "<script>var a = /<!-- <ScripT </ScripT/</script>", "<script>var a = /\\x3C!-- \\x3CScripT \\x3C/ScripT/</script>" },
    .{ "CSS comments", "<style>p// paragraph\n{border: 1px/* color */{{\"#00f\"}}}</style>", "<style>p\n{border: 1px #00f}</style>" },
    .{ "JS attr block comment", "<a onclick=\"f(&quot;&quot;); /* alert({{.H}}) */\">", "<a onclick=\"f(&quot;&quot;); /* alert() */\">" },
    .{ "JS attr line comment", "<a onclick=\"// alert({{.G}})\">", "<a onclick=\"// alert()\">" },
    .{ "CSS attr block comment", "<a style=\"/* color: {{.H}} */\">", "<a style=\"/* color:  */\">" },
    .{ "CSS attr line comment", "<a style=\"// color: {{.G}}\">", "<a style=\"// color: \">" },
    .{ "HTML substitution commented out", "<p><!-- {{.H}} --></p>", "<p></p>" },
    .{ "Comment ends flush with start", "<!--{{.}}--><script>/*{{.}}*///{{.}}\n</script><style>/*{{.}}*///{{.}}\n</style><a onclick='/*{{.}}*///{{.}}' style='/*{{.}}*///{{.}}'>", "<script> \n</script><style> \n</style><a onclick='/**///' style='/**///'>" },
    .{ "typed HTML in text", "{{.W}}", "&iexcl;<b class=\"foo\">Hello</b>, <textarea>O'World</textarea>!" },
    .{ "typed HTML in attribute", "<div title=\"{{.W}}\">", "<div title=\"&iexcl;Hello, O&#39;World!\">" },
    .{ "typed HTML in script", "<button onclick=\"alert({{.W}})\">", "<button onclick=\"alert(&#34;\\u0026iexcl;\\u003cb class=\\&#34;foo\\&#34;\\u003eHello\\u003c/b\\u003e, \\u003ctextarea\\u003eO&#39;World\\u003c/textarea\\u003e!&#34;)\">" },
    .{ "typed HTML in RCDATA", "<textarea>{{.W}}</textarea>", "<textarea>&iexcl;&lt;b class=&#34;foo&#34;&gt;Hello&lt;/b&gt;, &lt;textarea&gt;O&#39;World&lt;/textarea&gt;!</textarea>" },
    .{ "range in textarea", "<textarea>{{range .A}}{{.}}{{end}}</textarea>", "<textarea>&lt;a&gt;&lt;b&gt;</textarea>" },
    .{ "No tag injection", "{{\"10$\"}}<{{\"script src,evil.org/pwnd.js\"}}...", "10$&lt;script src,evil.org/pwnd.js..." },
    .{ "No comment injection", "<{{\"!--\"}}", "&lt;!--" },
    .{ "No RCDATA end tag injection", "<textarea><{{\"/textarea \"}}...</textarea>", "<textarea>&lt;/textarea ...</textarea>" },
    .{ "optional attrs", "<img class=\"{{\"iconClass\"}}\"{{if .T}} id=\"{{\"<iconId>\"}}\"{{end}} src={{if .T}}\"?{{\"<iconPath>\"}}\"{{else}}\"images/cleardot.gif\"{{end}}{{if .T}}title=\"{{\"<title>\"}}\"{{end}} alt=\"{{if .T}}{{\"<alt>\"}}{{else}}{{if .F}}{{\"<title>\"}}{{end}}{{end}}\">", "<img class=\"iconClass\" id=\"&lt;iconId&gt;\" src=\"?%3ciconPath%3e\"title=\"&lt;title&gt;\" alt=\"&lt;alt&gt;\">" },
    .{ "conditional valueless attr name", "<input{{if .T}} checked{{end}} name=n>", "<input checked name=n>" },
    .{ "conditional dynamic valueless attr name 1", "<input{{if .T}} {{\"checked\"}}{{end}} name=n>", "<input checked name=n>" },
    .{ "conditional dynamic valueless attr name 2", "<input {{if .T}}{{\"checked\"}} {{end}}name=n>", "<input checked name=n>" },
    .{ "dynamic attribute name", "<img on{{\"load\"}}=\"alert({{\"loaded\"}})\">", "<img onload=\"alert(&#34;loaded&#34;)\">" },
    .{ "bad dynamic attribute name 1", "<input {{\"onchange\"}}=\"{{\"doEvil()\"}}\">", "<input ZgotmplZ=\"doEvil()\">" },
    .{ "bad dynamic attribute name 2", "<div {{\"sTyle\"}}=\"{{\"color: expression(alert(1337))\"}}\">", "<div ZgotmplZ=\"color: expression(alert(1337))\">" },
    .{ "bad dynamic attribute name 3", "<img {{\"src\"}}=\"{{\"javascript:doEvil()\"}}\">", "<img ZgotmplZ=\"javascript:doEvil()\">" },
    .{ "bad dynamic attribute name 4", "<input checked {{\"\"}}=\"Whose value am I?\">", "<input checked ZgotmplZ=\"Whose value am I?\">" },
    .{ "dynamic element name", "<h{{3}}><table><t{{\"head\"}}>...</h{{3}}>", "<h3><table><thead>...</h3>" },
    .{ "bad dynamic element name", "<{{\"script\"}}>{{\"doEvil()\"}}</{{\"script\"}}>", "&lt;script>doEvil()&lt;/script>" },
    .{ "srcset bad URL in second position", "<img srcset=\"{{\"/not-an-image#,javascript:alert(1)\"}}\">", "<img srcset=\"/not-an-image#,#ZgotmplZ\">" },
    .{ "srcset buffer growth", "<img srcset={{\",,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,\"}}>", "<img srcset=,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,,>" },
    .{ "unquoted empty attribute value (plaintext)", "<p name={{.U}}>", "<p name=ZgotmplZ>" },
    .{ "unquoted empty attribute value (url)", "<p href={{.U}}>", "<p href=ZgotmplZ>" },
    .{ "quoted empty attribute value", "<p name=\"{{.U}}\">", "<p name=\"\">" },
    .{ "JS template lit special characters", "<script>var a = `{{.I}}`</script>", "<script>var a = `\\u0024\\u007b asd \\u0060\\u0060 \\u007d`</script>" },
    .{ "JS template lit special characters, nested lit", "<script>var a = `${ `{{.I}}` }`</script>", "<script>var a = `${ `\\u0024\\u007b asd \\u0060\\u0060 \\u007d` }`</script>" },
    .{ "JS template lit, nested JS", "<script>var a = `${ var a = \"{{\"a \\\" d\"}}\" }`</script>", "<script>var a = `${ var a = \"a \\u0022 d\" }`</script>" },
    .{ "meta content attribute url", "<meta http-equiv=\"refresh\" content=\"asd; url={{\"javascript:alert(1)\"}}; asd; url={{\"vbscript:alert(1)\"}}; asd\">", "<meta http-equiv=\"refresh\" content=\"asd; url=#ZgotmplZ; asd; url=#ZgotmplZ; asd\">" },
    .{ "meta content string", "<meta http-equiv=\"refresh\" content=\"{{\"asd: 123\"}}\">", "<meta http-equiv=\"refresh\" content=\"asd: 123\">" },
    .{ "meta content url with whitespace before equals", "<meta http-equiv=\"refresh\" content=\"0;url ={{\"javascript:alert(1)\"}}\">", "<meta http-equiv=\"refresh\" content=\"0;url =#ZgotmplZ\">" },
    .{ "meta content url with tab before equals", "<meta http-equiv=\"refresh\" content=\"0;url\t={{\"javascript:alert(1)\"}}\">", "<meta http-equiv=\"refresh\" content=\"0;url\t=#ZgotmplZ\">" },
    .{ "meta content url with space after equals", "<meta http-equiv=\"refresh\" content=\"0;url= {{\"javascript:alert(1)\"}}\">", "<meta http-equiv=\"refresh\" content=\"0;url= #ZgotmplZ\">" },
    .{ "meta content url with whitespace both sides of equals", "<meta http-equiv=\"refresh\" content=\"0;url \t= {{\"javascript:alert(1)\"}}\">", "<meta http-equiv=\"refresh\" content=\"0;url \t= #ZgotmplZ\">" },
};

const error_cases = [_][2]Bytes{
    .{ "{{if .Cond}}<a>{{else}}<b>{{end}}", "" },
    .{ "{{if .Cond}}<a>{{end}}", "" },
    .{ "{{if .Cond}}{{else}}<b>{{end}}", "" },
    .{ "{{with .Cond}}<div>{{end}}", "" },
    .{ "{{range .Items}}<a>{{end}}", "" },
    .{ "<a href='/foo?{{range .Items}}&{{.K}}={{.V}}{{end}}'>", "" },
    .{ "{{range .Items}}<a{{if .X}}{{end}}>{{end}}", "" },
    .{ "{{range .Items}}<a{{if .X}}{{end}}>{{continue}}{{end}}", "" },
    .{ "{{range .Items}}<a{{if .X}}{{end}}>{{break}}{{end}}", "" },
    .{ "{{range .Items}}<a{{if .X}}{{end}}>{{if .X}}{{break}}{{end}}{{end}}", "" },
    .{ "<script>var a = `${a+b}`</script>`", "" },
    .{ "<script>var tmpl = `asd`;</script>", "" },
    .{ "<script>var tmpl = `${1}`;</script>", "" },
    .{ "<script>var tmpl = `${return ``}`;</script>", "" },
    .{ "<script>var tmpl = `${return {{.}} }`;</script>", "" },
    .{ "<script>var tmpl = `${ let a = {1:1} {{.}} }`;</script>", "" },
    .{ "<script>var tmpl = `asd ${return \"{\"}`;</script>", "" },
    .{ "{{if eq \"\" \"\"}}<meta>{{end}}", "" },
    .{ "{{if eq \"\" \"\"}}<meta content=\"url={{\"asd\"}}\">{{end}}", "" },
    .{ "{{if .Cond}}<a{{end}}", "z:1:5: {{if}} branches" },
    .{ "{{if .Cond}}\n{{else}}\n<a{{end}}", "z:1:5: {{if}} branches" },
    .{ "{{if .Cond}}<a href=\"foo\">{{else}}<a href=\"bar>{{end}}", "z:1:5: {{if}} branches" },
    .{ "<a {{if .Cond}}href='{{else}}title='{{end}}{{.X}}'>", "z:1:8: {{if}} branches" },
    .{ "\n{{with .X}}<a{{end}}", "z:2:7: {{with}} branches" },
    .{ "\n{{with .X}}<a>{{else}}<a{{end}}", "z:2:7: {{with}} branches" },
    .{ "{{range .Items}}<a{{end}}", "z:1: on range loop re-entry: \"<\" in attribute name: \"<a\"" },
    .{ "\n{{range .Items}} x='<a{{end}}", "z:2:8: on range loop re-entry: {{range}} branches" },
    .{ "{{range .Items}}<a{{if .X}}{{break}}{{end}}>{{end}}", "z:1:29: at range loop break: {{range}} branches end in different contexts" },
    .{ "{{range .Items}}<a{{if .X}}{{continue}}{{end}}>{{end}}", "z:1:29: at range loop continue: {{range}} branches end in different contexts" },
    .{ "{{range .Items}}{{if .X}}{{break}}{{end}}<a{{if .Y}}{{continue}}{{end}}>{{if .Z}}{{continue}}{{end}}{{end}}", "z:1:54: at range loop continue: {{range}} branches end in different contexts" },
    .{ "<a b=1 c={{.H}}", "z: ends in a non-text context: {stateAttr delimSpaceOrTagEnd" },
    .{ "<script>foo();", "z: ends in a non-text context: {stateJS" },
    .{ "<a href=\"{{if .F}}/foo?a={{else}}/bar/{{end}}{{.H}}\">", "z:1:47: {{.H}} appears in an ambiguous context within a URL" },
    .{ "<a onclick=\"alert('Hello \\", "unfinished escape sequence in JS string: \"Hello \\\\\"" },
    .{ "<a onclick='alert(\"Hello\\, World\\", "unfinished escape sequence in JS string: \"Hello\\\\, World\\\\\"" },
    .{ "<a onclick='alert(/x+\\", "unfinished escape sequence in JS string: \"x+\\\\\"" },
    .{ "<a onclick=\"/foo[\\]/", "unfinished JS regexp charset: \"foo[\\\\]/\"" },
    .{ "<script>{{if false}}var x = 1{{end}}/-{{\"1.5\"}}/i.test(x)</script>", "'/' could start a division or regexp: \"/-\"" },
    .{ "{{template \"foo\"}}", "z:1:11: no such template \"foo\"" },
    .{ "<div{{template \"y\"}}>{{define \"y\"}} foo<b{{end}}", "\"<\" in attribute name: \" foo<b\"" },
    .{ "<script>reverseList = [{{template \"t\"}}]</script>{{define \"t\"}}{{if .Tail}}{{template \"t\" .Tail}}{{end}}{{.Head}}\",{{end}}", ": cannot compute output context for template t$htmltemplate_stateJS_elementScript" },
    .{ "<input type=button value=onclick=>", "html/template:z: \"=\" in unquoted attr: \"onclick=\"" },
    .{ "<input type=button value= onclick=>", "html/template:z: \"=\" in unquoted attr: \"onclick=\"" },
    .{ "<input type=button value= 1+1=2>", "html/template:z: \"=\" in unquoted attr: \"1+1=2\"" },
    .{ "<a class=`foo>", "html/template:z: \"`\" in unquoted attr: \"`foo\"" },
    .{ "<a style=font:'Arial'>", "html/template:z: \"'\" in unquoted attr: \"font:'Arial'\"" },
    .{ "<a=foo>", ": expected space, attr name, or end of tag, but got \"=foo>\"" },
    .{ "Hello, {{. | urlquery | print}}!", "predefined escaper \"urlquery\" disallowed in template" },
    .{ "Hello, {{. | html | print}}!", "predefined escaper \"html\" disallowed in template" },
    .{ "Hello, {{html . | print}}!", "predefined escaper \"html\" disallowed in template" },
    .{ "<div class={{. | html}}>Hello<div>", "predefined escaper \"html\" disallowed in template" },
    .{ "Hello, {{. | urlquery | html}}!", "predefined escaper \"urlquery\" disallowed in template" },
    .{ "<script>var a = `{{if .X}}`{{end}}", "{{if}} branches end in different contexts" },
    .{ "<script>var a = `{{if .X}}a{{else}}`{{end}}", "{{if}} branches end in different contexts" },
    .{ "<script>var a = `{{if .X}}a{{else}}b{{end}}`</script>", "" },
};

const text_cases = [_]struct { input: Bytes, output: Context }{
    .{ .input = "", .output = .{  } },
    .{ .input = "Hello, World!", .output = .{  } },
    .{ .input = "I <3 Ponies!", .output = .{  } },
    .{ .input = "<a", .output = .{ .state = .tag } },
    .{ .input = "<a ", .output = .{ .state = .tag } },
    .{ .input = "<a>", .output = .{ .state = .text } },
    .{ .input = "<a href", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a on", .output = .{ .state = .attr_name, .attr = .script } },
    .{ .input = "<a href ", .output = .{ .state = .after_name, .attr = .url } },
    .{ .input = "<a style  =  ", .output = .{ .state = .before_value, .attr = .style } },
    .{ .input = "<a href=", .output = .{ .state = .before_value, .attr = .url } },
    .{ .input = "<a href=x", .output = .{ .state = .url, .delim = .space_or_tag_end, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href=x ", .output = .{ .state = .tag } },
    .{ .input = "<a href=>", .output = .{ .state = .text } },
    .{ .input = "<a href=x>", .output = .{ .state = .text } },
    .{ .input = "<a href ='", .output = .{ .state = .url, .delim = .single_quote, .attr = .url } },
    .{ .input = "<a href=''", .output = .{ .state = .tag } },
    .{ .input = "<a href= \"", .output = .{ .state = .url, .delim = .double_quote, .attr = .url } },
    .{ .input = "<a href=\"\"", .output = .{ .state = .tag } },
    .{ .input = "<a title=\"", .output = .{ .state = .attr, .delim = .double_quote } },
    .{ .input = "<a HREF='http:", .output = .{ .state = .url, .delim = .single_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a Href='/", .output = .{ .state = .url, .delim = .single_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href='\"", .output = .{ .state = .url, .delim = .single_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href=\"'", .output = .{ .state = .url, .delim = .double_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href='&apos;", .output = .{ .state = .url, .delim = .single_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href=\"&quot;", .output = .{ .state = .url, .delim = .double_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href=\"&#34;", .output = .{ .state = .url, .delim = .double_quote, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<a href=&quot;", .output = .{ .state = .url, .delim = .space_or_tag_end, .url_part = .pre_query, .attr = .url } },
    .{ .input = "<img alt=\"1\">", .output = .{ .state = .text } },
    .{ .input = "<img alt=\"1>\"", .output = .{ .state = .tag } },
    .{ .input = "<img alt=\"1>\">", .output = .{ .state = .text } },
    .{ .input = "<input checked type=\"checkbox\"", .output = .{ .state = .tag } },
    .{ .input = "<a onclick=\"", .output = .{ .state = .js, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"//foo", .output = .{ .state = .js_line_cmt, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick='//\n", .output = .{ .state = .js, .delim = .single_quote, .attr = .script } },
    .{ .input = "<a onclick='//\r\n", .output = .{ .state = .js, .delim = .single_quote, .attr = .script } },
    .{ .input = "<a onclick='//\u{2028}", .output = .{ .state = .js, .delim = .single_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/*", .output = .{ .state = .js_block_cmt, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/*/", .output = .{ .state = .js_block_cmt, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/**/", .output = .{ .state = .js, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onkeypress=\"&quot;", .output = .{ .state = .js_dq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick='&quot;foo&quot;", .output = .{ .state = .js, .delim = .single_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<a onclick=&#39;foo&#39;", .output = .{ .state = .js, .delim = .space_or_tag_end, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<a onclick=&#39;foo", .output = .{ .state = .js_sq_str, .delim = .space_or_tag_end, .attr = .script } },
    .{ .input = "<a onclick=\"&quot;foo'", .output = .{ .state = .js_dq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"'foo&quot;", .output = .{ .state = .js_sq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"`foo", .output = .{ .state = .js_tmpl_lit, .delim = .double_quote, .attr = .script } },
    .{ .input = "<A ONCLICK=\"'", .output = .{ .state = .js_sq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/", .output = .{ .state = .js_regexp, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"'foo'", .output = .{ .state = .js, .delim = .double_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<a onclick=\"'foo\\'", .output = .{ .state = .js_sq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"'foo\\'", .output = .{ .state = .js_sq_str, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/foo/", .output = .{ .state = .js, .delim = .double_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<script>/foo/ /=", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<a onclick=\"1 /foo", .output = .{ .state = .js, .delim = .double_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<a onclick=\"1 /*c*/ /foo", .output = .{ .state = .js, .delim = .double_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<a onclick=\"/foo[/]", .output = .{ .state = .js_regexp, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/foo\\/", .output = .{ .state = .js_regexp, .delim = .double_quote, .attr = .script } },
    .{ .input = "<a onclick=\"/foo/", .output = .{ .state = .js, .delim = .double_quote, .js_ctx = .div_op, .attr = .script } },
    .{ .input = "<input checked style=\"", .output = .{ .state = .css, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"//", .output = .{ .state = .css_line_cmt, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"//</script>", .output = .{ .state = .css_line_cmt, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style='//\n", .output = .{ .state = .css, .delim = .single_quote, .attr = .style } },
    .{ .input = "<a style='//\r", .output = .{ .state = .css, .delim = .single_quote, .attr = .style } },
    .{ .input = "<a style=\"/*", .output = .{ .state = .css_block_cmt, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"/*/", .output = .{ .state = .css_block_cmt, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"/**/", .output = .{ .state = .css, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: '", .output = .{ .state = .css_sq_str, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: &quot;", .output = .{ .state = .css_dq_str, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: '/foo?img=", .output = .{ .state = .css_sq_str, .delim = .double_quote, .url_part = .query_or_frag, .attr = .style } },
    .{ .input = "<a style=\"background: '/", .output = .{ .state = .css_sq_str, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url(&#x22;/", .output = .{ .state = .css_dq_url, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url('/", .output = .{ .state = .css_sq_url, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url('/)", .output = .{ .state = .css_sq_url, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url('/ ", .output = .{ .state = .css_sq_url, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url(/", .output = .{ .state = .css_url, .delim = .double_quote, .url_part = .pre_query, .attr = .style } },
    .{ .input = "<a style=\"background: url( ", .output = .{ .state = .css_url, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: url( /image?name=", .output = .{ .state = .css_url, .delim = .double_quote, .url_part = .query_or_frag, .attr = .style } },
    .{ .input = "<a style=\"background: url(x)", .output = .{ .state = .css, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: url('x'", .output = .{ .state = .css, .delim = .double_quote, .attr = .style } },
    .{ .input = "<a style=\"background: url( x ", .output = .{ .state = .css, .delim = .double_quote, .attr = .style } },
    .{ .input = "<!-- foo", .output = .{ .state = .html_cmt } },
    .{ .input = "<!-->", .output = .{ .state = .html_cmt } },
    .{ .input = "<!--->", .output = .{ .state = .html_cmt } },
    .{ .input = "<!-- foo -->", .output = .{ .state = .text } },
    .{ .input = "<script", .output = .{ .state = .tag, .element = .script } },
    .{ .input = "<script ", .output = .{ .state = .tag, .element = .script } },
    .{ .input = "<script src=\"foo.js\" ", .output = .{ .state = .tag, .element = .script } },
    .{ .input = "<script src='foo.js' ", .output = .{ .state = .tag, .element = .script } },
    .{ .input = "<script type=text/javascript ", .output = .{ .state = .tag, .element = .script } },
    .{ .input = "<script>", .output = .{ .state = .js, .js_ctx = .regexp, .element = .script } },
    .{ .input = "<script>foo", .output = .{ .state = .js, .js_ctx = .div_op, .element = .script } },
    .{ .input = "<script>foo</script>", .output = .{ .state = .text } },
    .{ .input = "<script>foo</script><!--", .output = .{ .state = .html_cmt } },
    .{ .input = "<script>document.write(\"<p>foo</p>\");", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>document.write(\"<p>foo<\\/script>\");", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>document.write(\"<script>alert(1)</script>\");", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>document.write(\"<script>", .output = .{ .state = .js_dq_str, .element = .script } },
    .{ .input = "<script>document.write(\"<script>alert(1)</script>", .output = .{ .state = .js_dq_str, .element = .script } },
    .{ .input = "<script>document.write(\"<script>alert(1)<!--", .output = .{ .state = .js_dq_str, .element = .script } },
    .{ .input = "<script>document.write(\"<script>alert(1)</Script>\");", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>document.write(\"<!--\");", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>let a = /</script", .output = .{ .state = .js_regexp, .element = .script } },
    .{ .input = "<script>let a = /</script/", .output = .{ .state = .js, .element = .script, .js_ctx = .div_op } },
    .{ .input = "<script type=\"text/template\">", .output = .{ .state = .text } },
    .{ .input = "<script type=\"TEXT/JAVASCRIPT\">", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script TYPE=\"text/template\">", .output = .{ .state = .text } },
    .{ .input = "<script type=\"notjs\">", .output = .{ .state = .text } },
    .{ .input = "<Script>", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<SCRIPT>foo", .output = .{ .state = .js, .js_ctx = .div_op, .element = .script } },
    .{ .input = "<textarea>value", .output = .{ .state = .rcdata, .element = .textarea } },
    .{ .input = "<textarea>value</TEXTAREA>", .output = .{ .state = .text } },
    .{ .input = "<textarea name=html><b", .output = .{ .state = .rcdata, .element = .textarea } },
    .{ .input = "<title>value", .output = .{ .state = .rcdata, .element = .title } },
    .{ .input = "<style>value", .output = .{ .state = .css, .element = .style } },
    .{ .input = "<a xlink:href", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a xmlns", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a xmlns:foo", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a xmlnsxyz", .output = .{ .state = .attr_name } },
    .{ .input = "<a data-url", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a data-iconUri", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a data-urlItem", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a g:", .output = .{ .state = .attr_name } },
    .{ .input = "<a g:url", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a g:iconUri", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a g:urlItem", .output = .{ .state = .attr_name, .attr = .url } },
    .{ .input = "<a g:value", .output = .{ .state = .attr_name } },
    .{ .input = "<a svg:style='", .output = .{ .state = .css, .delim = .single_quote, .attr = .style } },
    .{ .input = "<svg:font-face", .output = .{ .state = .tag } },
    .{ .input = "<svg:a svg:onclick=\"", .output = .{ .state = .js, .delim = .double_quote, .attr = .script } },
    .{ .input = "<svg:a svg:onclick=\"x()\">", .output = .{  } },
    .{ .input = "<script>var a = `", .output = .{ .state = .js_tmpl_lit, .element = .script } },
    .{ .input = "<script>var a = `${", .output = .{ .state = .js, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${}", .output = .{ .state = .js_tmpl_lit, .element = .script } },
    .{ .input = "<script>var a = `${`", .output = .{ .state = .js_tmpl_lit, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${var a = \"", .output = .{ .state = .js_dq_str, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${var a = \"`", .output = .{ .state = .js_dq_str, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${var a = \"}", .output = .{ .state = .js_dq_str, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${``", .output = .{ .state = .js, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${`}", .output = .{ .state = .js_tmpl_lit, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>`${ {} } asd`</script><script>`${ {} }", .output = .{ .state = .js_tmpl_lit, .element = .script } },
    .{ .input = "<script>var foo = `${ (_ => { return \"x\" })() + \"${", .output = .{ .state = .js_dq_str, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var a = `${ {</script><script>var b = `${ x }", .output = .{ .state = .js_tmpl_lit, .element = .script, .js_ctx = .div_op } },
    .{ .input = "<script>var foo = `x` + \"${", .output = .{ .state = .js_dq_str, .element = .script } },
    .{ .input = "<script>function f() { var a = `${}`; }", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>{`${}`}", .output = .{ .state = .js, .element = .script } },
    .{ .input = "<script>`${ function f() { return `${1}` }() }`", .output = .{ .state = .js, .element = .script, .js_ctx = .div_op } },
    .{ .input = "<script>function f() {`${ function f() { `${1}` } }`}", .output = .{ .state = .js, .element = .script, .js_ctx = .regexp } },
    .{ .input = "<script>`${ { `` }", .output = .{ .state = .js, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>`${ { }`", .output = .{ .state = .js_tmpl_lit, .element = .script, .js_brace_depth = &.{0} } },
    .{ .input = "<script>var foo = `${ foo({ a: { c: `${", .output = .{ .state = .js, .element = .script, .js_brace_depth = &.{2, 0} } },
    .{ .input = "<script>var foo = `${ foo({ a: { c: `${ {{.}} }` }, b: ", .output = .{ .state = .js, .element = .script, .js_brace_depth = &.{1} } },
    .{ .input = "<script>`${ `}", .output = .{ .state = .js_tmpl_lit, .element = .script, .js_brace_depth = &.{0} } },
};

const pipeline_cases = [_]struct { input: Bytes, output: Bytes, ids: []const Bytes }{
    .{ .input = "{{.X}}", .output = ".X", .ids = &.{} },
    .{ .input = "{{.X | html}}", .output = ".X | html", .ids = &.{} },
    .{ .input = "{{.X}}", .output = ".X | html", .ids = &.{"html"} },
    .{ .input = "{{html .X}}", .output = "_eval_args_ .X | html | urlquery", .ids = &.{"html", "urlquery"} },
    .{ .input = "{{html .X .Y .Z}}", .output = "_eval_args_ .X .Y .Z | html | urlquery", .ids = &.{"html", "urlquery"} },
    .{ .input = "{{.X | print}}", .output = ".X | print | urlquery", .ids = &.{"urlquery"} },
    .{ .input = "{{.X | print | urlquery}}", .output = ".X | print | urlquery", .ids = &.{"urlquery"} },
    .{ .input = "{{.X | urlquery}}", .output = ".X | html | urlquery", .ids = &.{"html", "urlquery"} },
    .{ .input = "{{.X | print 2 | .f 3}}", .output = ".X | print 2 | .f 3 | urlquery | html", .ids = &.{"urlquery", "html"} },
    .{ .input = "{{.X | println.x }}", .output = ".X | println.x | urlquery | html", .ids = &.{"urlquery", "html"} },
    .{ .input = "{{.X | (print 12 | println).x }}", .output = ".X | (print 12 | println).x | urlquery | html", .ids = &.{"urlquery", "html"} },
    .{ .input = "{{.X | urlquery}}", .output = ".X | _html_template_urlfilter | urlquery", .ids = &.{"_html_template_urlfilter", "_html_template_urlnormalizer"} },
    .{ .input = "{{.X | urlquery}}", .output = ".X | urlquery | _html_template_urlfilter | _html_template_cssescaper", .ids = &.{"_html_template_urlfilter", "_html_template_cssescaper"} },
    .{ .input = "{{.X | urlquery}}", .output = ".X | urlquery", .ids = &.{"_html_template_urlnormalizer"} },
    .{ .input = "{{.X | urlquery}}", .output = ".X | urlquery", .ids = &.{"_html_template_urlescaper"} },
    .{ .input = "{{.X | html}}", .output = ".X | html", .ids = &.{"_html_template_htmlescaper"} },
    .{ .input = "{{.X | html}}", .output = ".X | html", .ids = &.{"_html_template_rcdataescaper"} },
};

const typed_data = [_]Value{
    .{ .string = "<b> \"foo%\" O'Reilly &bar;" },
    .{ .safe = .{ .kind = .css, .text = "a[href =~ \"//example.com\"]#foo" } },
    .{ .safe = .{ .kind = .html, .text = "Hello, <b>World</b> &amp;tc!" } },
    .{ .safe = .{ .kind = .html_attr, .text = " dir=\"ltr\"" } },
    .{ .safe = .{ .kind = .js, .text = "c && alert(\"Hello, World!\");" } },
    .{ .safe = .{ .kind = .js_str, .text = "Hello, World & O'Reilly\\u0021" } },
    .{ .safe = .{ .kind = .url, .text = "greeting=H%69,&addressee=(World)" } },
    .{ .safe = .{ .kind = .srcset, .text = "greeting=H%69,&addressee=(World) 2x, https://golang.org/favicon.ico 500.5w" } },
    .{ .safe = .{ .kind = .url, .text = ",foo/," } },
};

const typed_cases = [_]struct { input: Bytes, want: [typed_data.len]Bytes }{
    .{ .input = "<style>{{.}} { color: blue }</style>", .want = .{ "ZgotmplZ", "a[href =~ \"//example.com\"]#foo", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ" } },
    .{ .input = "<div style=\"{{.}}\">", .want = .{ "ZgotmplZ", "a[href =~ &#34;//example.com&#34;]#foo", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ" } },
    .{ .input = "{{.}}", .want = .{ "&lt;b&gt; &#34;foo%&#34; O&#39;Reilly &amp;bar;", "a[href =~ &#34;//example.com&#34;]#foo", "Hello, <b>World</b> &amp;tc!", " dir=&#34;ltr&#34;", "c &amp;&amp; alert(&#34;Hello, World!&#34;);", "Hello, World &amp; O&#39;Reilly\\u0021", "greeting=H%69,&amp;addressee=(World)", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", ",foo/," } },
    .{ .input = "<a{{.}}>", .want = .{ "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", " dir=\"ltr\"", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ", "ZgotmplZ" } },
    .{ .input = "<a title={{.}}>", .want = .{ "&lt;b&gt;&#32;&#34;foo%&#34;&#32;O&#39;Reilly&#32;&amp;bar;", "a[href&#32;&#61;~&#32;&#34;//example.com&#34;]#foo", "Hello,&#32;World&#32;&amp;tc!", "&#32;dir&#61;&#34;ltr&#34;", "c&#32;&amp;&amp;&#32;alert(&#34;Hello,&#32;World!&#34;);", "Hello,&#32;World&#32;&amp;&#32;O&#39;Reilly\\u0021", "greeting&#61;H%69,&amp;addressee&#61;(World)", "greeting&#61;H%69,&amp;addressee&#61;(World)&#32;2x,&#32;https://golang.org/favicon.ico&#32;500.5w", ",foo/," } },
    .{ .input = "<a title='{{.}}'>", .want = .{ "&lt;b&gt; &#34;foo%&#34; O&#39;Reilly &amp;bar;", "a[href =~ &#34;//example.com&#34;]#foo", "Hello, World &amp;tc!", " dir=&#34;ltr&#34;", "c &amp;&amp; alert(&#34;Hello, World!&#34;);", "Hello, World &amp; O&#39;Reilly\\u0021", "greeting=H%69,&amp;addressee=(World)", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", ",foo/," } },
    .{ .input = "<textarea>{{.}}</textarea>", .want = .{ "&lt;b&gt; &#34;foo%&#34; O&#39;Reilly &amp;bar;", "a[href =~ &#34;//example.com&#34;]#foo", "Hello, &lt;b&gt;World&lt;/b&gt; &amp;tc!", " dir=&#34;ltr&#34;", "c &amp;&amp; alert(&#34;Hello, World!&#34;);", "Hello, World &amp; O&#39;Reilly\\u0021", "greeting=H%69,&amp;addressee=(World)", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", ",foo/," } },
    .{ .input = "<script>alert({{.}})</script>", .want = .{ "\"\\u003cb\\u003e \\\"foo%\\\" O'Reilly \\u0026bar;\"", "\"a[href =~ \\\"//example.com\\\"]#foo\"", "\"Hello, \\u003cb\\u003eWorld\\u003c/b\\u003e \\u0026amp;tc!\"", "\" dir=\\\"ltr\\\"\"", "c && alert(\"Hello, World!\");", "\"Hello, World & O'Reilly\\u0021\"", "\"greeting=H%69,\\u0026addressee=(World)\"", "\"greeting=H%69,\\u0026addressee=(World) 2x, https://golang.org/favicon.ico 500.5w\"", "\",foo/,\"" } },
    .{ .input = "<button onclick=\"alert({{.}})\">", .want = .{ "&#34;\\u003cb\\u003e \\&#34;foo%\\&#34; O&#39;Reilly \\u0026bar;&#34;", "&#34;a[href =~ \\&#34;//example.com\\&#34;]#foo&#34;", "&#34;Hello, \\u003cb\\u003eWorld\\u003c/b\\u003e \\u0026amp;tc!&#34;", "&#34; dir=\\&#34;ltr\\&#34;&#34;", "c &amp;&amp; alert(&#34;Hello, World!&#34;);", "&#34;Hello, World &amp; O&#39;Reilly\\u0021&#34;", "&#34;greeting=H%69,\\u0026addressee=(World)&#34;", "&#34;greeting=H%69,\\u0026addressee=(World) 2x, https://golang.org/favicon.ico 500.5w&#34;", "&#34;,foo/,&#34;" } },
    .{ .input = "<script>alert(\"{{.}}\")</script>", .want = .{ "\\u003cb\\u003e \\u0022foo%\\u0022 O\\u0027Reilly \\u0026bar;", "a[href =~ \\u0022\\/\\/example.com\\u0022]#foo", "Hello, \\u003cb\\u003eWorld\\u003c\\/b\\u003e \\u0026amp;tc!", " dir=\\u0022ltr\\u0022", "c \\u0026\\u0026 alert(\\u0022Hello, World!\\u0022);", "Hello, World \\u0026 O\\u0027Reilly\\u0021", "greeting=H%69,\\u0026addressee=(World)", "greeting=H%69,\\u0026addressee=(World) 2x, https:\\/\\/golang.org\\/favicon.ico 500.5w", ",foo\\/," } },
    .{ .input = "<script type=\"text/javascript\">alert(\"{{.}}\")</script>", .want = .{ "\\u003cb\\u003e \\u0022foo%\\u0022 O\\u0027Reilly \\u0026bar;", "a[href =~ \\u0022\\/\\/example.com\\u0022]#foo", "Hello, \\u003cb\\u003eWorld\\u003c\\/b\\u003e \\u0026amp;tc!", " dir=\\u0022ltr\\u0022", "c \\u0026\\u0026 alert(\\u0022Hello, World!\\u0022);", "Hello, World \\u0026 O\\u0027Reilly\\u0021", "greeting=H%69,\\u0026addressee=(World)", "greeting=H%69,\\u0026addressee=(World) 2x, https:\\/\\/golang.org\\/favicon.ico 500.5w", ",foo\\/," } },
    .{ .input = "<script type=\"text/javascript\">alert({{.}})</script>", .want = .{ "\"\\u003cb\\u003e \\\"foo%\\\" O'Reilly \\u0026bar;\"", "\"a[href =~ \\\"//example.com\\\"]#foo\"", "\"Hello, \\u003cb\\u003eWorld\\u003c/b\\u003e \\u0026amp;tc!\"", "\" dir=\\\"ltr\\\"\"", "c && alert(\"Hello, World!\");", "\"Hello, World & O'Reilly\\u0021\"", "\"greeting=H%69,\\u0026addressee=(World)\"", "\"greeting=H%69,\\u0026addressee=(World) 2x, https://golang.org/favicon.ico 500.5w\"", "\",foo/,\"" } },
    .{ .input = "<script type=\"text/template\">{{.}}</script>", .want = .{ "&lt;b&gt; &#34;foo%&#34; O&#39;Reilly &amp;bar;", "a[href =~ &#34;//example.com&#34;]#foo", "Hello, <b>World</b> &amp;tc!", " dir=&#34;ltr&#34;", "c &amp;&amp; alert(&#34;Hello, World!&#34;);", "Hello, World &amp; O&#39;Reilly\\u0021", "greeting=H%69,&amp;addressee=(World)", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", ",foo/," } },
    .{ .input = "<button onclick='alert(\"{{.}}\")'>", .want = .{ "\\u003cb\\u003e \\u0022foo%\\u0022 O\\u0027Reilly \\u0026bar;", "a[href =~ \\u0022\\/\\/example.com\\u0022]#foo", "Hello, \\u003cb\\u003eWorld\\u003c\\/b\\u003e \\u0026amp;tc!", " dir=\\u0022ltr\\u0022", "c \\u0026\\u0026 alert(\\u0022Hello, World!\\u0022);", "Hello, World \\u0026 O\\u0027Reilly\\u0021", "greeting=H%69,\\u0026addressee=(World)", "greeting=H%69,\\u0026addressee=(World) 2x, https:\\/\\/golang.org\\/favicon.ico 500.5w", ",foo\\/," } },
    .{ .input = "<a href=\"?q={{.}}\">", .want = .{ "%3cb%3e%20%22foo%25%22%20O%27Reilly%20%26bar%3b", "a%5bhref%20%3d~%20%22%2f%2fexample.com%22%5d%23foo", "Hello%2c%20%3cb%3eWorld%3c%2fb%3e%20%26amp%3btc%21", "%20dir%3d%22ltr%22", "c%20%26%26%20alert%28%22Hello%2c%20World%21%22%29%3b", "Hello%2c%20World%20%26%20O%27Reilly%5cu0021", "greeting=H%69,&amp;addressee=%28World%29", "greeting%3dH%2569%2c%26addressee%3d%28World%29%202x%2c%20https%3a%2f%2fgolang.org%2ffavicon.ico%20500.5w", ",foo/," } },
    .{ .input = "<style>body { background: url('?img={{.}}') }</style>", .want = .{ "%3cb%3e%20%22foo%25%22%20O%27Reilly%20%26bar%3b", "a%5bhref%20%3d~%20%22%2f%2fexample.com%22%5d%23foo", "Hello%2c%20%3cb%3eWorld%3c%2fb%3e%20%26amp%3btc%21", "%20dir%3d%22ltr%22", "c%20%26%26%20alert%28%22Hello%2c%20World%21%22%29%3b", "Hello%2c%20World%20%26%20O%27Reilly%5cu0021", "greeting=H%69,&addressee=%28World%29", "greeting%3dH%2569%2c%26addressee%3d%28World%29%202x%2c%20https%3a%2f%2fgolang.org%2ffavicon.ico%20500.5w", ",foo/," } },
    .{ .input = "<img srcset=\"{{.}}\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset={{.}}>", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", "&#32;dir&#61;%22ltr%22", "#ZgotmplZ,&#32;World!%22%29;", "Hello,#ZgotmplZ", "greeting&#61;H%69%2c&amp;addressee&#61;%28World%29", "greeting&#61;H%69,&amp;addressee&#61;(World)&#32;2x,&#32;https://golang.org/favicon.ico&#32;500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset=\"{{.}} 2x, https://golang.org/ 500.5w\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset=\"http://godoc.org/ {{.}}, https://golang.org/ 500.5w\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset=\"http://godoc.org/?q={{.}} 2x, https://golang.org/ 500.5w\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset=\"http://godoc.org/ 2x, {{.}} 500.5w\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
    .{ .input = "<img srcset=\"http://godoc.org/ 2x, https://golang.org/ {{.}}\">", .want = .{ "#ZgotmplZ", "#ZgotmplZ", "Hello,#ZgotmplZ", " dir=%22ltr%22", "#ZgotmplZ, World!%22%29;", "Hello,#ZgotmplZ", "greeting=H%69%2c&amp;addressee=%28World%29", "greeting=H%69,&amp;addressee=(World) 2x, https://golang.org/favicon.ico 500.5w", "%2cfoo/%2c" } },
};

const strip_cases = [_][2]Bytes{
    .{ "", "" },
    .{ "Hello, World!", "Hello, World!" },
    .{ "foo&amp;bar", "foo&amp;bar" },
    .{ "Hello <a href=\"www.example.com/\">World</a>!", "Hello World!" },
    .{ "Foo <textarea>Bar</textarea> Baz", "Foo Bar Baz" },
    .{ "Foo <!-- Bar --> Baz", "Foo  Baz" },
    .{ "<", "<" },
    .{ "foo < bar", "foo < bar" },
    .{ "Foo<script type=\"text/javascript\">alert(1337)</script>Bar", "FooBar" },
    .{ "Foo<div title=\"1>2\">Bar", "FooBar" },
    .{ "I <3 Ponies!", "I <3 Ponies!" },
    .{ "<script>foo()</script>", "" },
};

const css_value_cases = [_][2]Bytes{
    .{ "", "" },
    .{ "foo", "foo" },
    .{ "0", "0" },
    .{ "0px", "0px" },
    .{ "-5px", "-5px" },
    .{ "1.25in", "1.25in" },
    .{ "+.33em", "+.33em" },
    .{ "100%", "100%" },
    .{ "12.5%", "12.5%" },
    .{ ".foo", ".foo" },
    .{ "#bar", "#bar" },
    .{ "corner-radius", "corner-radius" },
    .{ "-moz-corner-radius", "-moz-corner-radius" },
    .{ "#000", "#000" },
    .{ "#48f", "#48f" },
    .{ "#123456", "#123456" },
    .{ "U+00-FF, U+980-9FF", "U+00-FF, U+980-9FF" },
    .{ "color: red", "color: red" },
    .{ "<!--", "ZgotmplZ" },
    .{ "-->", "ZgotmplZ" },
    .{ "<![CDATA[", "ZgotmplZ" },
    .{ "]]>", "ZgotmplZ" },
    .{ "</style", "ZgotmplZ" },
    .{ "\"", "ZgotmplZ" },
    .{ "'", "ZgotmplZ" },
    .{ "`", "ZgotmplZ" },
    .{ "\x00", "ZgotmplZ" },
    .{ "/* foo */", "ZgotmplZ" },
    .{ "//", "ZgotmplZ" },
    .{ "[href=~", "ZgotmplZ" },
    .{ "expression(alert(1337))", "ZgotmplZ" },
    .{ "-expression(alert(1337))", "ZgotmplZ" },
    .{ "expression", "ZgotmplZ" },
    .{ "Expression", "ZgotmplZ" },
    .{ "EXPRESSION", "ZgotmplZ" },
    .{ "-moz-binding", "ZgotmplZ" },
    .{ "-expr\x00ession(alert(1337))", "ZgotmplZ" },
    .{ "-expr\\0ession(alert(1337))", "ZgotmplZ" },
    .{ "-express\\69on(alert(1337))", "ZgotmplZ" },
    .{ "-express\\69 on(alert(1337))", "ZgotmplZ" },
    .{ "-exp\\72 ession(alert(1337))", "ZgotmplZ" },
    .{ "-exp\\52 ession(alert(1337))", "ZgotmplZ" },
    .{ "-exp\\000052 ession(alert(1337))", "ZgotmplZ" },
    .{ "-expre\\0000073sion", "-expre\x073sion" },
    .{ "@import url evil.css", "ZgotmplZ" },
    .{ "<", "ZgotmplZ" },
    .{ ">", "ZgotmplZ" },
};

const js_str_cases = [_][2]Bytes{
    .{ "", "" },
    .{ "foo", "foo" },
    .{ "\x00", "\\u0000" },
    .{ "\t", "\\t" },
    .{ "\n", "\\n" },
    .{ "\r", "\\r" },
    .{ "\u{2028}", "\\u2028" },
    .{ "\u{2029}", "\\u2029" },
    .{ "\\", "\\\\" },
    .{ "\\n", "\\\\n" },
    .{ "foo\r\nbar", "foo\\r\\nbar" },
    .{ "\"", "\\u0022" },
    .{ "'", "\\u0027" },
    .{ "&amp;", "\\u0026amp;" },
    .{ "</script>", "\\u003c\\/script\\u003e" },
    .{ "<![CDATA[", "\\u003c![CDATA[" },
    .{ "]]>", "]]\\u003e" },
    .{ "<!--", "\\u003c!--" },
    .{ "-->", "--\\u003e" },
    .{ "+ADw-script+AD4-alert(1)+ADw-/script+AD4-", "\\u002bADw-script\\u002bAD4-alert(1)\\u002bADw-\\/script\\u002bAD4-" },
    .{ "foo\xa0bar", "foo\xa0bar" },
    .{ "foo\xed\xa0\x80bar", "foo\xed\xa0\x80bar" },
};

const js_regexp_cases = [_][2]Bytes{
    .{ "", "(?:)" },
    .{ "foo", "foo" },
    .{ "\x00", "\\u0000" },
    .{ "\t", "\\t" },
    .{ "\n", "\\n" },
    .{ "\r", "\\r" },
    .{ "\u{2028}", "\\u2028" },
    .{ "\u{2029}", "\\u2029" },
    .{ "\\", "\\\\" },
    .{ "\\n", "\\\\n" },
    .{ "foo\r\nbar", "foo\\r\\nbar" },
    .{ "\"", "\\u0022" },
    .{ "'", "\\u0027" },
    .{ "&amp;", "\\u0026amp;" },
    .{ "</script>", "\\u003c\\/script\\u003e" },
    .{ "<![CDATA[", "\\u003c!\\[CDATA\\[" },
    .{ "]]>", "\\]\\]\\u003e" },
    .{ "<!--", "\\u003c!\\-\\-" },
    .{ "-->", "\\-\\-\\u003e" },
    .{ "*", "\\*" },
    .{ "+", "\\u002b" },
    .{ "?", "\\?" },
    .{ "[](){}", "\\[\\]\\(\\)\\{\\}" },
    .{ "$foo|x.y", "\\$foo\\|x\\.y" },
    .{ "x^y", "x\\^y" },
};

const end_tag_cases = [_]struct { s: Bytes, tag: Bytes, want: ?usize }{
    .{ .s = "", .tag = "tag", .want = null },
    .{ .s = "hello </textarea> hello", .tag = "textarea", .want = 6 },
    .{ .s = "hello </TEXTarea> hello", .tag = "textarea", .want = 6 },
    .{ .s = "hello </textAREA>", .tag = "textarea", .want = 6 },
    .{ .s = "hello </textarea", .tag = "textareax", .want = null },
    .{ .s = "hello </textarea>", .tag = "tag", .want = null },
    .{ .s = "hello tag </textarea", .tag = "tag", .want = null },
    .{ .s = "hello </tag> </other> </textarea> <other>", .tag = "textarea", .want = 22 },
    .{ .s = "</textarea> <other>", .tag = "textarea", .want = 0 },
    .{ .s = "<div> </div> </TEXTAREA>", .tag = "textarea", .want = 13 },
    .{ .s = "<div> </div> </TEXTAREA\t>", .tag = "textarea", .want = 13 },
    .{ .s = "<div> </div> </TEXTAREA >", .tag = "textarea", .want = 13 },
    .{ .s = "<div> </div> </TEXTAREAfoo", .tag = "textarea", .want = null },
    .{ .s = "</TEXTAREAfoo </textarea>", .tag = "textarea", .want = 14 },
    .{ .s = "<</script >", .tag = "script", .want = 1 },
    .{ .s = "</script>", .tag = "textarea", .want = null },
};

const js_ctx_cases = [_]struct { ctx: transition.JsCtx, s: Bytes }{
    .{ .ctx = .regexp, .s = ";" },
    .{ .ctx = .regexp, .s = "}" },
    .{ .ctx = .div_op, .s = ")" },
    .{ .ctx = .div_op, .s = "]" },
    .{ .ctx = .regexp, .s = "(" },
    .{ .ctx = .regexp, .s = "[" },
    .{ .ctx = .regexp, .s = "{" },
    .{ .ctx = .regexp, .s = "=" },
    .{ .ctx = .regexp, .s = "+=" },
    .{ .ctx = .regexp, .s = "*=" },
    .{ .ctx = .regexp, .s = "*" },
    .{ .ctx = .regexp, .s = "!" },
    .{ .ctx = .regexp, .s = "+" },
    .{ .ctx = .regexp, .s = "-" },
    .{ .ctx = .div_op, .s = "--" },
    .{ .ctx = .div_op, .s = "++" },
    .{ .ctx = .div_op, .s = "x--" },
    .{ .ctx = .regexp, .s = "x---" },
    .{ .ctx = .regexp, .s = "return" },
    .{ .ctx = .regexp, .s = "return " },
    .{ .ctx = .regexp, .s = "return\t" },
    .{ .ctx = .regexp, .s = "return\n" },
    .{ .ctx = .regexp, .s = "return\u{2028}" },
    .{ .ctx = .div_op, .s = "x" },
    .{ .ctx = .div_op, .s = "x " },
    .{ .ctx = .div_op, .s = "x\t" },
    .{ .ctx = .div_op, .s = "x\n" },
    .{ .ctx = .div_op, .s = "x\u{2028}" },
    .{ .ctx = .div_op, .s = "preturn" },
    .{ .ctx = .div_op, .s = "0" },
    .{ .ctx = .div_op, .s = "0." },
    .{ .ctx = .regexp, .s = "=\u{a0}" },
};

