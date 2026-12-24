// Ported from: text/template/parse/parse_test.go
const std = @import("std");
const parse = @import("parse.zig");
const testing = std.testing;
const Bytes = []const u8;

const Case = struct { name: Bytes, input: Bytes, ok: bool, result: Bytes };

const builtins: parse.Functions = .{ .custom = &.{ "printf", "contains" }, .max_depth = 3 };

fn parsed(arena: std.mem.Allocator, name: Bytes, input: Bytes, functions: parse.Functions, diag: *parse.Diagnostic) !parse.Trees {
    var trees: parse.Trees = .empty;
    try parse.parse(arena, name, input, functions, &trees, diag);
    return trees;
}

fn listText(arena: std.mem.Allocator, list: *const parse.List) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try parse.writeList(&out.writer, list, true);
    return out.written();
}

const parse_cases = [_]Case{
    .{ .name = "empty", .input = "", .ok = true, .result = "" },
    .{ .name = "comment", .input = "{{/*\n\n\n*/}}", .ok = true, .result = "" },
    .{ .name = "spaces", .input = " \t\n", .ok = true, .result = "\" \\t\\n\"" },
    .{ .name = "text", .input = "some text", .ok = true, .result = "\"some text\"" },
    .{ .name = "emptyAction", .input = "{{}}", .ok = false, .result = "{{}}" },
    .{ .name = "field", .input = "{{.X}}", .ok = true, .result = "{{.X}}" },
    .{ .name = "simple command", .input = "{{printf}}", .ok = true, .result = "{{printf}}" },
    .{ .name = "$ invocation", .input = "{{$}}", .ok = true, .result = "{{$}}" },
    .{ .name = "variable invocation", .input = "{{with $x := 3}}{{$x 23}}{{end}}", .ok = true, .result = "{{with $x := 3}}{{$x 23}}{{end}}" },
    .{ .name = "variable with fields", .input = "{{$.I}}", .ok = true, .result = "{{$.I}}" },
    .{ .name = "multi-word command", .input = "{{printf `%d` 23}}", .ok = true, .result = "{{printf `%d` 23}}" },
    .{ .name = "pipeline", .input = "{{.X|.Y}}", .ok = true, .result = "{{.X | .Y}}" },
    .{ .name = "pipeline with decl", .input = "{{$x := .X|.Y}}", .ok = true, .result = "{{$x := .X | .Y}}" },
    .{ .name = "nested pipeline", .input = "{{.X (.Y .Z) (.A | .B .C) (.E)}}", .ok = true, .result = "{{.X (.Y .Z) (.A | .B .C) (.E)}}" },
    .{ .name = "field applied to parentheses", .input = "{{(.Y .Z).Field}}", .ok = true, .result = "{{(.Y .Z).Field}}" },
    .{ .name = "simple if", .input = "{{if .X}}hello{{end}}", .ok = true, .result = "{{if .X}}\"hello\"{{end}}" },
    .{ .name = "if with else", .input = "{{if .X}}true{{else}}false{{end}}", .ok = true, .result = "{{if .X}}\"true\"{{else}}\"false\"{{end}}" },
    .{ .name = "if with else if", .input = "{{if .X}}true{{else if .Y}}false{{end}}", .ok = true, .result = "{{if .X}}\"true\"{{else}}{{if .Y}}\"false\"{{end}}{{end}}" },
    .{ .name = "if else chain", .input = "+{{if .X}}X{{else if .Y}}Y{{else if .Z}}Z{{end}}+", .ok = true, .result = "\"+\"{{if .X}}\"X\"{{else}}{{if .Y}}\"Y\"{{else}}{{if .Z}}\"Z\"{{end}}{{end}}{{end}}\"+\"" },
    .{ .name = "simple range", .input = "{{range .X}}hello{{end}}", .ok = true, .result = "{{range .X}}\"hello\"{{end}}" },
    .{ .name = "chained field range", .input = "{{range .X.Y.Z}}hello{{end}}", .ok = true, .result = "{{range .X.Y.Z}}\"hello\"{{end}}" },
    .{ .name = "nested range", .input = "{{range .X}}hello{{range .Y}}goodbye{{end}}{{end}}", .ok = true, .result = "{{range .X}}\"hello\"{{range .Y}}\"goodbye\"{{end}}{{end}}" },
    .{ .name = "range with else", .input = "{{range .X}}true{{else}}false{{end}}", .ok = true, .result = "{{range .X}}\"true\"{{else}}\"false\"{{end}}" },
    .{ .name = "range over pipeline", .input = "{{range .X|.M}}true{{else}}false{{end}}", .ok = true, .result = "{{range .X | .M}}\"true\"{{else}}\"false\"{{end}}" },
    .{ .name = "range []int", .input = "{{range .SI}}{{.}}{{end}}", .ok = true, .result = "{{range .SI}}{{.}}{{end}}" },
    .{ .name = "range 1 var", .input = "{{range $x := .SI}}{{.}}{{end}}", .ok = true, .result = "{{range $x := .SI}}{{.}}{{end}}" },
    .{ .name = "range 2 vars", .input = "{{range $x, $y := .SI}}{{.}}{{end}}", .ok = true, .result = "{{range $x, $y := .SI}}{{.}}{{end}}" },
    .{ .name = "range with break", .input = "{{range .SI}}{{.}}{{break}}{{end}}", .ok = true, .result = "{{range .SI}}{{.}}{{break}}{{end}}" },
    .{ .name = "range with continue", .input = "{{range .SI}}{{.}}{{continue}}{{end}}", .ok = true, .result = "{{range .SI}}{{.}}{{continue}}{{end}}" },
    .{ .name = "constants", .input = "{{range .SI 1 -3.2i true false 'a' nil}}{{end}}", .ok = false, .result = "" },
    .{ .name = "template", .input = "{{template `x`}}", .ok = true, .result = "{{template \"x\"}}" },
    .{ .name = "template with arg", .input = "{{template `x` .Y}}", .ok = true, .result = "{{template \"x\" .Y}}" },
    .{ .name = "with", .input = "{{with .X}}hello{{end}}", .ok = true, .result = "{{with .X}}\"hello\"{{end}}" },
    .{ .name = "with with else", .input = "{{with .X}}hello{{else}}goodbye{{end}}", .ok = true, .result = "{{with .X}}\"hello\"{{else}}\"goodbye\"{{end}}" },
    .{ .name = "with with else with", .input = "{{with .X}}hello{{else with .Y}}goodbye{{end}}", .ok = true, .result = "{{with .X}}\"hello\"{{else}}{{with .Y}}\"goodbye\"{{end}}{{end}}" },
    .{ .name = "with else chain", .input = "{{with .X}}X{{else with .Y}}Y{{else with .Z}}Z{{end}}", .ok = true, .result = "{{with .X}}\"X\"{{else}}{{with .Y}}\"Y\"{{else}}{{with .Z}}\"Z\"{{end}}{{end}}{{end}}" },
    .{ .name = "trim left", .input = "x \r\n\t{{- 3}}", .ok = true, .result = "\"x\"{{3}}" },
    .{ .name = "trim right", .input = "{{3 -}}\n\n\ty", .ok = true, .result = "{{3}}\"y\"" },
    .{ .name = "trim left and right", .input = "x \r\n\t{{- 3 -}}\n\n\ty", .ok = true, .result = "\"x\"{{3}}\"y\"" },
    .{ .name = "trim with extra spaces", .input = "x\n{{-  3   -}}\ny", .ok = true, .result = "\"x\"{{3}}\"y\"" },
    .{ .name = "comment trim left", .input = "x \r\n\t{{- /* hi */}}", .ok = true, .result = "\"x\"" },
    .{ .name = "comment trim right", .input = "{{/* hi */ -}}\n\n\ty", .ok = true, .result = "\"y\"" },
    .{ .name = "comment trim left and right", .input = "x \r\n\t{{- /* */ -}}\n\n\ty", .ok = true, .result = "\"x\"\"y\"" },
    .{ .name = "block definition", .input = "{{block \"foo\" .}}hello{{end}}", .ok = true, .result = "{{template \"foo\" .}}" },
    .{ .name = "newline in assignment", .input = "{{ $x \n := \n 1 \n }}", .ok = true, .result = "{{$x := 1}}" },
    .{ .name = "newline in empty action", .input = "{{\n}}", .ok = false, .result = "{{\n}}" },
    .{ .name = "newline in pipeline", .input = "{{\n\"x\"\n|\nprintf\n}}", .ok = true, .result = "{{\"x\" | printf}}" },
    .{ .name = "newline in comment", .input = "{{/*\nhello\n*/}}", .ok = true, .result = "" },
    .{ .name = "newline in comment", .input = "{{-\n/*\nhello\n*/\n-}}", .ok = true, .result = "" },
    .{ .name = "spaces around continue", .input = "{{range .SI}}{{.}}{{ continue }}{{end}}", .ok = true, .result = "{{range .SI}}{{.}}{{continue}}{{end}}" },
    .{ .name = "spaces around break", .input = "{{range .SI}}{{.}}{{ break }}{{end}}", .ok = true, .result = "{{range .SI}}{{.}}{{break}}{{end}}" },
    .{ .name = "unclosed action", .input = "hello{{range", .ok = false, .result = "" },
    .{ .name = "unmatched end", .input = "{{end}}", .ok = false, .result = "" },
    .{ .name = "unmatched else", .input = "{{else}}", .ok = false, .result = "" },
    .{ .name = "unmatched else after if", .input = "{{if .X}}hello{{end}}{{else}}", .ok = false, .result = "" },
    .{ .name = "multiple else", .input = "{{if .X}}1{{else}}2{{else}}3{{end}}", .ok = false, .result = "" },
    .{ .name = "missing end", .input = "hello{{range .x}}", .ok = false, .result = "" },
    .{ .name = "missing end after else", .input = "hello{{range .x}}{{else}}", .ok = false, .result = "" },
    .{ .name = "undefined function", .input = "hello{{undefined}}", .ok = false, .result = "" },
    .{ .name = "undefined variable", .input = "{{$x}}", .ok = false, .result = "" },
    .{ .name = "variable undefined after end", .input = "{{with $x := 4}}{{end}}{{$x}}", .ok = false, .result = "" },
    .{ .name = "variable undefined in template", .input = "{{template $v}}", .ok = false, .result = "" },
    .{ .name = "declare with field", .input = "{{with $x.Y := 4}}{{end}}", .ok = false, .result = "" },
    .{ .name = "template with field ref", .input = "{{template .X}}", .ok = false, .result = "" },
    .{ .name = "template with var", .input = "{{template $v}}", .ok = false, .result = "" },
    .{ .name = "invalid punctuation", .input = "{{printf 3, 4}}", .ok = false, .result = "" },
    .{ .name = "multidecl outside range", .input = "{{with $v, $u := 3}}{{end}}", .ok = false, .result = "" },
    .{ .name = "too many decls in range", .input = "{{range $u, $v, $w := 3}}{{end}}", .ok = false, .result = "" },
    .{ .name = "dot applied to parentheses", .input = "{{printf (printf .).}}", .ok = false, .result = "" },
    .{ .name = "adjacent args", .input = "{{printf 3`x`}}", .ok = false, .result = "" },
    .{ .name = "adjacent args with .", .input = "{{printf `x`.}}", .ok = false, .result = "" },
    .{ .name = "extra end after if", .input = "{{if .X}}a{{else if .Y}}b{{end}}{{end}}", .ok = false, .result = "" },
    .{ .name = "break outside range", .input = "{{range .}}{{end}} {{break}}", .ok = false, .result = "" },
    .{ .name = "continue outside range", .input = "{{range .}}{{end}} {{continue}}", .ok = false, .result = "" },
    .{ .name = "break in range else", .input = "{{range .}}{{else}}{{break}}{{end}}", .ok = false, .result = "" },
    .{ .name = "continue in range else", .input = "{{range .}}{{else}}{{continue}}{{end}}", .ok = false, .result = "" },
    .{ .name = "bug0a", .input = "{{$x := 0}}{{$x}}", .ok = true, .result = "{{$x := 0}}{{$x}}" },
    .{ .name = "bug0b", .input = "{{$x += 1}}{{$x}}", .ok = false, .result = "" },
    .{ .name = "bug0c", .input = "{{$x ! 2}}{{$x}}", .ok = false, .result = "" },
    .{ .name = "bug0d", .input = "{{$x % 3}}{{$x}}", .ok = false, .result = "" },
    .{ .name = "bug0e", .input = "{{range $x := $y := 3}}{{end}}", .ok = false, .result = "" },
    .{ .name = "bug1a", .input = "{{$x:=.}}{{$x!2}}", .ok = false, .result = "" },
    .{ .name = "bug1b", .input = "{{$x:=.}}{{$x+2}}", .ok = false, .result = "" },
    .{ .name = "bug1c", .input = "{{$x:=.}}{{$x +2}}", .ok = true, .result = "{{$x := .}}{{$x +2}}" },
    .{ .name = "bug2a", .input = "{{range $x := 0}}{{$x}}{{end}}", .ok = true, .result = "{{range $x := 0}}{{$x}}{{end}}" },
    .{ .name = "bug2b", .input = "{{range $x = 0}}{{$x}}{{end}}", .ok = true, .result = "{{range $x = 0}}{{$x}}{{end}}" },
    .{ .name = "dot after integer", .input = "{{1.E}}", .ok = false, .result = "" },
    .{ .name = "dot after float", .input = "{{0.1.E}}", .ok = false, .result = "" },
    .{ .name = "dot after boolean", .input = "{{true.E}}", .ok = false, .result = "" },
    .{ .name = "dot after char", .input = "{{'a'.any}}", .ok = false, .result = "" },
    .{ .name = "dot after string", .input = "{{\"hello\".guys}}", .ok = false, .result = "" },
    .{ .name = "dot after dot", .input = "{{..E}}", .ok = false, .result = "" },
    .{ .name = "dot after nil", .input = "{{nil.E}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline dot", .input = "{{12|.}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline number", .input = "{{.|12|printf}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline string", .input = "{{.|printf|\"error\"}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline char", .input = "{{12|printf|'e'}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline boolean", .input = "{{.|true}}", .ok = false, .result = "" },
    .{ .name = "wrong pipeline nil", .input = "{{'c'|nil}}", .ok = false, .result = "" },
    .{ .name = "empty pipeline", .input = "{{printf \"%d\" ( ) }}", .ok = false, .result = "" },
    .{ .name = "block definition", .input = "{{block \"foo\"}}hello{{end}}", .ok = false, .result = "" },
    .{ .name = "paren nesting normal", .input = "{{ (( 1 )) }}", .ok = true, .result = "{{((1))}}" },
    .{ .name = "paren nesting at limit", .input = "{{ ((( 1 ))) }}", .ok = true, .result = "{{(((1)))}}" },
    .{ .name = "paren nesting exceeds limit", .input = "{{ (((( 1 )))) }}", .ok = false, .result = "template: test:1: max expression depth exceeded" },
    .{ .name = "paren nesting in pipeline", .input = "{{ ((( 1 ))) | printf }}", .ok = true, .result = "{{(((1))) | printf}}" },
    .{ .name = "paren nesting in pipeline exceeds limit", .input = "{{ (((( 1 )))) | printf }}", .ok = false, .result = "template: test:1: max expression depth exceeded" },
    .{ .name = "paren nesting with other constructs", .input = "{{ if ((( true ))) }}YES{{ end }}", .ok = true, .result = "{{if (((true)))}}\"YES\"{{end}}" },
    .{ .name = "paren nesting with other constructs exceeds limit", .input = "{{ if (((( true )))) }}YES{{ end }}", .ok = false, .result = "template: test:1: max expression depth exceeded" },
};

// TestParse and TestParseCopy. The one case with a complex number is expected to be refused.
test "Parse" {
    var failures: usize = 0;
    for (parse_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diag: parse.Diagnostic = .{};
        const trees = parsed(a, case.name, case.input, builtins, &diag) catch {
            if (case.ok) {
                std.debug.print("{s}: unexpected error: {s}\n", .{ case.name, diag.message });
                failures += 1;
            }
            continue;
        };
        if (!case.ok) {
            std.debug.print("{s}: expected an error\n", .{case.name});
            failures += 1;
            continue;
        }
        const root = trees.get(case.name).?.root;
        for ([_]*const parse.List{ root, try parse.copyList(a, root) }) |list| {
            const got = try listText(a, list);
            if (!std.mem.eql(u8, got, case.result)) {
                std.debug.print("{s}: got {s} expected {s}\n", .{ case.name, got, case.result });
                failures += 1;
                break;
            }
        }
    }
    try testing.expectEqual(0, failures);
}

const error_cases = [_]Case{
    .{ .name = "unclosed1", .input = "line1\n{{", .ok = false, .result = "unclosed1:2: unclosed action" },
    .{ .name = "unclosed2", .input = "line1\n{{define `x`}}line2\n{{", .ok = false, .result = "unclosed2:3: unclosed action" },
    .{ .name = "unclosed3", .input = "line1\n{{\"x\"\n\"y\"\n", .ok = false, .result = "unclosed3:4: unclosed action started at unclosed3:2" },
    .{ .name = "unclosed4", .input = "{{\n\n\n\n\n", .ok = false, .result = "unclosed4:6: unclosed action started at unclosed4:1" },
    .{ .name = "var1", .input = "line1\n{{\nx\n}}", .ok = false, .result = "var1:3: function \"x\" not defined" },
    .{ .name = "function", .input = "{{foo}}", .ok = false, .result = "function \"foo\" not defined" },
    .{ .name = "comment1", .input = "{{/*}}", .ok = false, .result = "comment1:1: unclosed comment" },
    .{ .name = "comment2", .input = "{{/*\nhello\n}}", .ok = false, .result = "comment2:1: unclosed comment" },
    .{ .name = "lparen", .input = "{{.X (1 2 3}}", .ok = false, .result = "unclosed left paren" },
    .{ .name = "rparen", .input = "{{.X 1 2 3 ) }}", .ok = false, .result = "unexpected right paren" },
    .{ .name = "rparen2", .input = "{{(.X 1 2 3", .ok = false, .result = "unclosed action" },
    .{ .name = "space", .input = "{{`x`3}}", .ok = false, .result = "in operand" },
    .{ .name = "idchar", .input = "{{a#}}", .ok = false, .result = "'#'" },
    .{ .name = "charconst", .input = "{{'a}}", .ok = false, .result = "unterminated character constant" },
    .{ .name = "stringconst", .input = "{{\"a}}", .ok = false, .result = "unterminated quoted string" },
    .{ .name = "rawstringconst", .input = "{{`a}}", .ok = false, .result = "unterminated raw quoted string" },
    .{ .name = "number", .input = "{{0xi}}", .ok = false, .result = "number syntax" },
    .{ .name = "multidefine", .input = "{{define `a`}}a{{end}}{{define `a`}}b{{end}}", .ok = false, .result = "multiple definition of template" },
    .{ .name = "eof", .input = "{{range .X}}", .ok = false, .result = "unexpected EOF" },
    .{ .name = "variable", .input = "{{$x := 23}}{{with $x.y := 3}}{{$x 23}}{{end}}", .ok = false, .result = "unexpected \":=\"" },
    .{ .name = "multidecl", .input = "{{$a,$b,$c := 23}}", .ok = false, .result = "too many declarations" },
    .{ .name = "undefvar", .input = "{{$a}}", .ok = false, .result = "undefined variable" },
    .{ .name = "wrongdot", .input = "{{true.any}}", .ok = false, .result = "unexpected . after term" },
    .{ .name = "wrongpipeline", .input = "{{12|false}}", .ok = false, .result = "non executable command in pipeline" },
    .{ .name = "emptypipeline", .input = "{{ ( ) }}", .ok = false, .result = "missing value for parenthesized pipeline" },
    .{ .name = "multilinerawstring", .input = "{{ $v := `\n` }} {{", .ok = false, .result = "multilinerawstring:2: unclosed action" },
    .{ .name = "rangeundefvar", .input = "{{range $k}}{{end}}", .ok = false, .result = "undefined variable" },
    .{ .name = "rangeundefvars", .input = "{{range $k, $v}}{{end}}", .ok = false, .result = "undefined variable" },
    .{ .name = "rangemissingvalue1", .input = "{{range $k,}}{{end}}", .ok = false, .result = "missing value for range" },
    .{ .name = "rangemissingvalue2", .input = "{{range $k, $v := }}{{end}}", .ok = false, .result = "missing value for range" },
    .{ .name = "rangenotvariable1", .input = "{{range $k, .}}{{end}}", .ok = false, .result = "range can only initialize variables" },
    .{ .name = "rangenotvariable2", .input = "{{range $k, 123 := .}}{{end}}", .ok = false, .result = "range can only initialize variables" },
};

test "Errors" {
    var failures: usize = 0;
    for (error_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var diag: parse.Diagnostic = .{};
        if (parsed(arena.allocator(), case.name, case.input, .{}, &diag)) |_| {
            std.debug.print("{s}: expected an error\n", .{case.name});
            failures += 1;
        } else |_| if (std.mem.find(u8, diag.message, case.result) == null) {
            std.debug.print("{s}: {s} does not contain {s}\n", .{ case.name, diag.message, case.result });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

const empty_cases = [_]struct { Bytes, bool }{
    .{ "", true },
    .{ "hello", false },
    .{ " \t\n \t\n", true },
    .{ "{{/* comment */}}", true },
    .{ "{{define \"x\"}}something{{end}}", true },
    .{ "{{define `x`}}something{{end}}\n\n{{define `y`}}something{{end}}\n\n", true },
    .{ "{{define `x`}}something{{end}}\nx\n{{define `y`}}something{{end}}\ny\n", false },
    .{ "{{define `x`}}something{{end}}{{if 3}}foo{{end}}", false },
};

test "IsEmpty" {
    for (empty_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var diag: parse.Diagnostic = .{};
        const trees = try parsed(arena.allocator(), "root", case[0], .{}, &diag);
        try testing.expectEqual(case[1], parse.isEmpty(trees.get("root").?.root));
    }
}

test "KeywordsAndFuncs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: parse.Diagnostic = .{};
    const input = "{{range .X}}{{break 20}}{{end}}";
    _ = try parsed(arena.allocator(), "", input, .{ .custom = &.{"break"} }, &diag);
    try testing.expectError(error.TemplateParse, parsed(arena.allocator(), "", input, .{}, &diag));
}

test "Block" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: parse.Diagnostic = .{};
    const trees = try parsed(a, "outer", "a{{block \"inner\" .}}bar{{.}}baz{{end}}b", .{}, &diag);
    var out: std.Io.Writer.Allocating = .init(a);
    try parse.writeList(&out.writer, trees.get("outer").?.root, false);
    try testing.expectEqualStrings("a{{template \"inner\" .}}b", out.written());
    out = .init(a);
    try parse.writeList(&out.writer, trees.get("inner").?.root, false);
    try testing.expectEqualStrings("bar{{.}}baz", out.written());
}

test "LineNum" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: parse.Diagnostic = .{};
    const trees = try parsed(arena.allocator(), "bench", "{{printf 1234}}\n{{printf 1234}}\n{{printf 1234}}\n", builtins, &diag);
    const nodes = trees.get("bench").?.root.items;
    var i: usize = 0;
    while (i < nodes.len) : (i += 2) {
        try testing.expectEqual(1 + i / 2, nodes[i].line);
        try testing.expectEqual(1 + i / 2, nodes[i].data.action.line);
    }
}
