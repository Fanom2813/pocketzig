// Ported from: text/template/exec_test.go
const std = @import("std");
const json = @import("../json.zig");
const Template = @import("Template.zig");
const Value = Template.Value;
const testing = std.testing;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

fn add(_: ?*anyopaque, _: Allocator, args: []const Value) anyerror!Value {
    var sum: i64 = 0;
    for (args) |arg| sum += arg.int;
    return .{ .int = sum };
}

fn dddArg(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    if (args.len == 0 or args[0] != .int) return error.WrongType;
    for (args[1..]) |arg| if (arg != .string) return error.WrongType;
    return .{ .string = try std.fmt.allocPrint(arena, "{d}\n", .{args[0].int}) };
}

fn die(_: ?*anyopaque, _: Allocator, _: []const Value) anyerror!Value {
    return error.Die;
}

fn echo(_: ?*anyopaque, _: Allocator, args: []const Value) anyerror!Value {
    return args[0];
}

fn makemap(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    var object: json.Object = .empty;
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 2) try object.put(arena, args[i].string, .{ .string = args[i + 1].string });
    return .{ .object = object };
}

fn mapOfThree(_: ?*anyopaque, arena: Allocator, _: []const Value) anyerror!Value {
    var object: json.Object = .empty;
    try object.put(arena, "three", .{ .integer = 3 });
    return .{ .object = object };
}

fn oneString(arena: Allocator, args: []const Value, count: usize, prefix: Bytes) anyerror!Value {
    if (args.len != count) return error.WrongNumberOfArguments;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prefix);
    for (args) |arg| try out.appendSlice(arena, arg.text() orelse return error.ExpectedString);
    return .{ .string = out.items };
}

fn oneArg(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    return oneString(arena, args, 1, "oneArg=");
}

fn twoArgs(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    return oneString(arena, args, 2, "twoArgs=");
}

fn stringer(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    return oneString(arena, args, 1, "");
}

fn valueString(_: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value {
    _ = try oneString(arena, args, 1, "");
    return .{ .string = "value is ignored" };
}

fn typeOf(_: ?*anyopaque, _: Allocator, args: []const Value) anyerror!Value {
    return .{ .string = args[0].typeName() };
}

fn returnInt(_: ?*anyopaque, _: Allocator, _: []const Value) anyerror!Value {
    return .{ .int = 7 };
}

fn vfunc(_: ?*anyopaque, _: Allocator, _: []const Value) anyerror!Value {
    return .{ .string = "vfunc" };
}

fn zeroArgs(_: ?*anyopaque, _: Allocator, _: []const Value) anyerror!Value {
    return .{ .string = "zeroArgs" };
}

fn setup(template: *Template) !void {
    inline for (.{ "add", "dddArg", "die", "echo", "makemap", "mapOfThree", "oneArg", "returnInt", "stringer", "twoArgs", "typeOf", "valueString", "vfunc", "zeroArgs" }) |name| {
        try template.addFunc(name, .{ .call = @field(@This(), name) });
    }
}

const Outcome = struct { output: Bytes, failed: ?Bytes };

/// Parses `input` as the template `name` and executes it with the JSON `data`.
fn run(arena: Allocator, name: Bytes, input: Bytes, data: Bytes, strict: bool) !Outcome {
    var template: Template = .init(testing.allocator, .text);
    defer template.deinit();
    try setup(&template);
    template.strict = strict;
    var diag: Template.Diagnostic = .{};
    var out: std.Io.Writer.Allocating = .init(arena);
    const root: Value = .from(try json.parse(arena, data, .{}));
    const result = blk: {
        template.parse(name, input, &diag) catch |err| break :blk err;
        template.prepare(name, &diag) catch |err| break :blk err;
        break :blk template.execute(arena, &out.writer, name, root, &diag);
    };
    result catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .output = out.written(), .failed = try arena.dupe(u8, diag.message) };
    };
    return .{ .output = out.written(), .failed = null };
}

const Case = struct { name: Bytes, input: Bytes, output: Bytes, data: Bytes, ok: bool };

const tval = "{\"True\":true,\"I\":17,\"U16\":16,\"X\":\"x\",\"S\":\"xyz\",\"FloatZero\":0.0,\"U\":{\"V\":\"v\"},\"SI\":[3,4,5],\"SIEmpty\":[],\"SB\":[true,false],\"AI\":[3,4,5],\"PAI\":[3,4,5],\"MSI\":{\"one\":1,\"two\":2,\"three\":3},\"MSIone\":{\"one\":1},\"MSIEmpty\":{},\"MXI\":{\"one\":1},\"SMSI\":[{\"one\":1,\"two\":2},{\"eleven\":11,\"twelve\":12}],\"Empty0\":null,\"Empty1\":3,\"Empty2\":\"empty2\",\"Empty3\":[7,8],\"Empty4\":{\"V\":\"UinEmpty\"},\"PI\":23,\"PS\":\"a string\",\"PSI\":[21,22,23],\"NIL\":null,\"NonEmptyInterfaceTypedNil\":null,\"NonEmptyInterfacePtS\":[\"a\",\"b\"]}";

const exec_cases = [_]Case{
    .{ .name = "empty", .input = "", .output = "", .data = "null", .ok = true },
    .{ .name = "text", .input = "some text", .output = "some text", .data = "null", .ok = true },
    .{ .name = "nil action", .input = "{{nil}}", .output = "", .data = "null", .ok = false },
    .{ .name = "ideal int", .input = "{{typeOf 3}}", .output = "int", .data = "0", .ok = true },
    .{ .name = "ideal float", .input = "{{typeOf 1.0}}", .output = "float64", .data = "0", .ok = true },
    .{ .name = "ideal exp float", .input = "{{typeOf 1e1}}", .output = "float64", .data = "0", .ok = true },
    .{ .name = "ideal int", .input = "{{typeOf 0x7fffffffffffffff}}", .output = "int", .data = "0", .ok = true },
    .{ .name = "ideal too big", .input = "{{typeOf 0x8000000000000000}}", .output = "", .data = "0", .ok = false },
    .{ .name = "ideal nil without type", .input = "{{nil}}", .output = "", .data = "0", .ok = false },
    .{ .name = ".X", .input = "-{{.X}}-", .output = "-x-", .data = tval, .ok = true },
    .{ .name = ".U.V", .input = "-{{.U.V}}-", .output = "-v-", .data = tval, .ok = true },
    .{ .name = "map .one", .input = "{{.MSI.one}}", .output = "1", .data = tval, .ok = true },
    .{ .name = "map .two", .input = "{{.MSI.two}}", .output = "2", .data = tval, .ok = true },
    .{ .name = "map .NO", .input = "{{.MSI.NO}}", .output = "<no value>", .data = tval, .ok = true },
    .{ .name = "map .one interface", .input = "{{.MXI.one}}", .output = "1", .data = tval, .ok = true },
    .{ .name = "map .WRONG args", .input = "{{.MSI.one 1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "dot int", .input = "<{{.}}>", .output = "<13>", .data = "13", .ok = true },
    .{ .name = "dot float", .input = "<{{.}}>", .output = "<15.1>", .data = "15.1", .ok = true },
    .{ .name = "dot bool", .input = "<{{.}}>", .output = "<true>", .data = "true", .ok = true },
    .{ .name = "dot string", .input = "<{{.}}>", .output = "<hello>", .data = "\"hello\"", .ok = true },
    .{ .name = "dot slice", .input = "<{{.}}>", .output = "<[-1 -2 -3]>", .data = "[-1,-2,-3]", .ok = true },
    .{ .name = "dot map", .input = "<{{.}}>", .output = "<map[two:22]>", .data = "{\"two\":22}", .ok = true },
    .{ .name = "$ int", .input = "{{$}}", .output = "123", .data = "123", .ok = true },
    .{ .name = "$.I", .input = "{{$.I}}", .output = "17", .data = tval, .ok = true },
    .{ .name = "$.U.V", .input = "{{$.U.V}}", .output = "v", .data = tval, .ok = true },
    .{ .name = "declare in action", .input = "{{$x := $.U.V}}{{$x}}", .output = "v", .data = tval, .ok = true },
    .{ .name = "simple assignment", .input = "{{$x := 2}}{{$x = 3}}{{$x}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "nested assignment", .input = "{{$x := 2}}{{if true}}{{$x = 3}}{{end}}{{$x}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "nested assignment changes the last declaration", .input = "{{$x := 1}}{{if true}}{{$x := 2}}{{if true}}{{$x = 3}}{{end}}{{end}}{{$x}}", .output = "1", .data = tval, .ok = true },
    .{ .name = "*int", .input = "{{.PI}}", .output = "23", .data = tval, .ok = true },
    .{ .name = "*string", .input = "{{.PS}}", .output = "a string", .data = tval, .ok = true },
    .{ .name = "*[]int", .input = "{{.PSI}}", .output = "[21 22 23]", .data = tval, .ok = true },
    .{ .name = "*[]int[1]", .input = "{{index .PSI 1}}", .output = "22", .data = tval, .ok = true },
    .{ .name = "empty nil", .input = "{{.Empty0}}", .output = "<no value>", .data = tval, .ok = true },
    .{ .name = "empty with int", .input = "{{.Empty1}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "empty with string", .input = "{{.Empty2}}", .output = "empty2", .data = tval, .ok = true },
    .{ .name = "empty with slice", .input = "{{.Empty3}}", .output = "[7 8]", .data = tval, .ok = true },
    .{ .name = "empty with struct, field", .input = "{{.Empty4.V}}", .output = "UinEmpty", .data = tval, .ok = true },
    .{ .name = "field on interface", .input = "{{.foo}}", .output = "<no value>", .data = "null", .ok = true },
    .{ .name = "field on parenthesized interface", .input = "{{(.).foo}}", .output = "<no value>", .data = "null", .ok = true },
    .{ .name = "unparenthesized non-function", .input = "{{1 2}}", .output = "", .data = "null", .ok = false },
    .{ .name = "parenthesized non-function", .input = "{{(1) 2}}", .output = "", .data = "null", .ok = false },
    .{ .name = "parenthesized non-function with no args", .input = "{{(1)}}", .output = "1", .data = "null", .ok = true },
    .{ .name = "Interface Call", .input = "{{stringer .S}}", .output = "foozle", .data = "{\"S\":\"foozle\"}", .ok = true },
    .{ .name = "call nil", .input = "{{call nil}}", .output = "", .data = tval, .ok = false },
    .{ .name = "empty call", .input = "{{call}}", .output = "", .data = tval, .ok = false },
    .{ .name = "empty call after pipe invalid", .input = "{{1 | call}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".BinaryFuncTooFew", .input = "{{call .BinaryFunc `1`}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".BinaryFuncTooMany", .input = "{{call .BinaryFunc `1` `2` `3`}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".BinaryFuncBad0", .input = "{{call .BinaryFunc 1 3}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".BinaryFuncBad1", .input = "{{call .BinaryFunc `1` 3}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".VariadicFuncBad0", .input = "{{call .VariadicFunc 3}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".VariadicFuncIntBad0", .input = "{{call .VariadicFuncInt}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".VariadicFuncIntBad`", .input = "{{call .VariadicFuncInt `x`}}", .output = "", .data = tval, .ok = false },
    .{ .name = ".VariadicFuncNilBad", .input = "{{call .VariadicFunc nil}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bad nil pipeline", .input = "{{ .Empty0 | .VariadicFunc }}", .output = "", .data = tval, .ok = false },
    .{ .name = "parens in pipeline", .input = "{{printf `%d %d %d` (1) (2 | add 3) (add 4 (add 5 6))}}", .output = "1 5 15", .data = tval, .ok = true },
    .{ .name = "parens: $ in paren", .input = "{{($).X}}", .output = "x", .data = tval, .ok = true },
    .{ .name = "parens: $ in paren in pipe", .input = "{{($ | echo).X}}", .output = "x", .data = tval, .ok = true },
    .{ .name = "parens: spaces and args", .input = "{{(makemap \"up\" \"down\" \"left\" \"right\").left}}", .output = "right", .data = tval, .ok = true },
    .{ .name = "if true", .input = "{{if true}}TRUE{{end}}", .output = "TRUE", .data = tval, .ok = true },
    .{ .name = "if false", .input = "{{if false}}TRUE{{else}}FALSE{{end}}", .output = "FALSE", .data = tval, .ok = true },
    .{ .name = "if nil", .input = "{{if nil}}TRUE{{end}}", .output = "", .data = tval, .ok = false },
    .{ .name = "if on typed nil interface value", .input = "{{if .NonEmptyInterfaceTypedNil}}TRUE{{ end }}", .output = "", .data = tval, .ok = true },
    .{ .name = "if 1", .input = "{{if 1}}NON-ZERO{{else}}ZERO{{end}}", .output = "NON-ZERO", .data = tval, .ok = true },
    .{ .name = "if 0", .input = "{{if 0}}NON-ZERO{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "if 1.5", .input = "{{if 1.5}}NON-ZERO{{else}}ZERO{{end}}", .output = "NON-ZERO", .data = tval, .ok = true },
    .{ .name = "if 0.0", .input = "{{if .FloatZero}}NON-ZERO{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "if nonNilPointer", .input = "{{if .PI}}NON-ZERO{{else}}ZERO{{end}}", .output = "NON-ZERO", .data = tval, .ok = true },
    .{ .name = "if nilPointer", .input = "{{if .NIL}}NON-ZERO{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "if emptystring", .input = "{{if ``}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "if string", .input = "{{if `notempty`}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "NON-EMPTY", .data = tval, .ok = true },
    .{ .name = "if emptyslice", .input = "{{if .SIEmpty}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "if slice", .input = "{{if .SI}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "NON-EMPTY", .data = tval, .ok = true },
    .{ .name = "if emptymap", .input = "{{if .MSIEmpty}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "if map", .input = "{{if .MSI}}NON-EMPTY{{else}}EMPTY{{end}}", .output = "NON-EMPTY", .data = tval, .ok = true },
    .{ .name = "if map unset", .input = "{{if .MXI.none}}NON-ZERO{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "if map not unset", .input = "{{if not .MXI.none}}ZERO{{else}}NON-ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "if $x with $y int", .input = "{{if $x := true}}{{with $y := .I}}{{$x}},{{$y}}{{end}}{{end}}", .output = "true,17", .data = tval, .ok = true },
    .{ .name = "if $x with $x int", .input = "{{if $x := true}}{{with $x := .I}}{{$x}},{{end}}{{$x}}{{end}}", .output = "17,true", .data = tval, .ok = true },
    .{ .name = "if else if", .input = "{{if false}}FALSE{{else if true}}TRUE{{end}}", .output = "TRUE", .data = tval, .ok = true },
    .{ .name = "if else chain", .input = "{{if eq 1 3}}1{{else if eq 2 3}}2{{else if eq 3 3}}3{{end}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "print", .input = "{{print \"hello, print\"}}", .output = "hello, print", .data = tval, .ok = true },
    .{ .name = "print 123", .input = "{{print 1 2 3}}", .output = "1 2 3", .data = tval, .ok = true },
    .{ .name = "print nil", .input = "{{print nil}}", .output = "<nil>", .data = tval, .ok = true },
    .{ .name = "println", .input = "{{println 1 2 3}}", .output = "1 2 3\n", .data = tval, .ok = true },
    .{ .name = "printf int", .input = "{{printf \"%04x\" 127}}", .output = "007f", .data = tval, .ok = true },
    .{ .name = "printf float", .input = "{{printf \"%g\" 3.5}}", .output = "3.5", .data = tval, .ok = true },
    .{ .name = "printf string", .input = "{{printf \"%s\" \"hello\"}}", .output = "hello", .data = tval, .ok = true },
    .{ .name = "printf function", .input = "{{printf \"%#q\" zeroArgs}}", .output = "`zeroArgs`", .data = tval, .ok = true },
    .{ .name = "printf field", .input = "{{printf \"%s\" .U.V}}", .output = "v", .data = tval, .ok = true },
    .{ .name = "printf dot", .input = "{{with .I}}{{printf \"%d\" .}}{{end}}", .output = "17", .data = tval, .ok = true },
    .{ .name = "printf var", .input = "{{with $x := .I}}{{printf \"%d\" $x}}{{end}}", .output = "17", .data = tval, .ok = true },
    .{ .name = "html", .input = "{{html \"<script>alert(\\\"XSS\\\");</script>\"}}", .output = "&lt;script&gt;alert(&#34;XSS&#34;);&lt;/script&gt;", .data = "null", .ok = true },
    .{ .name = "html pipeline", .input = "{{printf \"<script>alert(\\\"XSS\\\");</script>\" | html}}", .output = "&lt;script&gt;alert(&#34;XSS&#34;);&lt;/script&gt;", .data = "null", .ok = true },
    .{ .name = "html", .input = "{{html .PS}}", .output = "a string", .data = tval, .ok = true },
    .{ .name = "html untyped nil", .input = "{{html .Empty0}}", .output = "&lt;no value&gt;", .data = tval, .ok = true },
    .{ .name = "js", .input = "{{js .}}", .output = "It\\'d be nice.", .data = "\"It'd be nice.\"", .ok = true },
    .{ .name = "urlquery", .input = "{{\"http://www.example.org/\"|urlquery}}", .output = "http%3A%2F%2Fwww.example.org%2F", .data = "null", .ok = true },
    .{ .name = "not", .input = "{{not true}} {{not false}}", .output = "false true", .data = "null", .ok = true },
    .{ .name = "and", .input = "{{and false 0}} {{and 1 0}} {{and 0 true}} {{and 1 1}}", .output = "false 0 0 1", .data = "null", .ok = true },
    .{ .name = "or", .input = "{{or 0 0}} {{or 1 0}} {{or 0 true}} {{or 1 1}}", .output = "0 1 true 1", .data = "null", .ok = true },
    .{ .name = "or short-circuit", .input = "{{or 0 1 (die)}}", .output = "1", .data = "null", .ok = true },
    .{ .name = "and short-circuit", .input = "{{and 1 0 (die)}}", .output = "0", .data = "null", .ok = true },
    .{ .name = "or short-circuit2", .input = "{{or 0 0 (die)}}", .output = "", .data = "null", .ok = false },
    .{ .name = "and short-circuit2", .input = "{{and 1 1 (die)}}", .output = "", .data = "null", .ok = false },
    .{ .name = "and pipe-true", .input = "{{1 | and 1}}", .output = "1", .data = "null", .ok = true },
    .{ .name = "and pipe-false", .input = "{{0 | and 1}}", .output = "0", .data = "null", .ok = true },
    .{ .name = "or pipe-true", .input = "{{1 | or 0}}", .output = "1", .data = "null", .ok = true },
    .{ .name = "or pipe-false", .input = "{{0 | or 0}}", .output = "0", .data = "null", .ok = true },
    .{ .name = "and undef", .input = "{{and 1 .Unknown}}", .output = "<no value>", .data = "null", .ok = true },
    .{ .name = "or undef", .input = "{{or 0 .Unknown}}", .output = "<no value>", .data = "null", .ok = true },
    .{ .name = "boolean if", .input = "{{if and true 1 `hi`}}TRUE{{else}}FALSE{{end}}", .output = "TRUE", .data = tval, .ok = true },
    .{ .name = "boolean if not", .input = "{{if and true 1 `hi` | not}}TRUE{{else}}FALSE{{end}}", .output = "FALSE", .data = "null", .ok = true },
    .{ .name = "boolean if pipe", .input = "{{if true | not | and 1}}TRUE{{else}}FALSE{{end}}", .output = "FALSE", .data = "null", .ok = true },
    .{ .name = "slice[0]", .input = "{{index .SI 0}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "slice[1]", .input = "{{index .SI 1}}", .output = "4", .data = tval, .ok = true },
    .{ .name = "slice[HUGE]", .input = "{{index .SI 10}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[WRONG]", .input = "{{index .SI `hello`}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[nil]", .input = "{{index .SI nil}}", .output = "", .data = tval, .ok = false },
    .{ .name = "map[one]", .input = "{{index .MSI `one`}}", .output = "1", .data = tval, .ok = true },
    .{ .name = "map[two]", .input = "{{index .MSI `two`}}", .output = "2", .data = tval, .ok = true },
    .{ .name = "map[nil]", .input = "{{index .MSI nil}}", .output = "", .data = tval, .ok = false },
    .{ .name = "double index", .input = "{{index .SMSI 1 `eleven`}}", .output = "11", .data = tval, .ok = true },
    .{ .name = "nil[1]", .input = "{{index nil 1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "index of an interface field", .input = "{{index .Empty3 0}}", .output = "7", .data = tval, .ok = true },
    .{ .name = "slice[:]", .input = "{{slice .SI}}", .output = "[3 4 5]", .data = tval, .ok = true },
    .{ .name = "slice[1:]", .input = "{{slice .SI 1}}", .output = "[4 5]", .data = tval, .ok = true },
    .{ .name = "slice[1:2]", .input = "{{slice .SI 1 2}}", .output = "[4]", .data = tval, .ok = true },
    .{ .name = "slice[-1:]", .input = "{{slice .SI -1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[1:-2]", .input = "{{slice .SI 1 -2}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[1:2:-1]", .input = "{{slice .SI 1 2 -1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[2:1]", .input = "{{slice .SI 2 1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice[2:2:1]", .input = "{{slice .SI 2 2 1}}", .output = "", .data = tval, .ok = false },
    .{ .name = "out of range", .input = "{{slice .SI 4 5}}", .output = "", .data = tval, .ok = false },
    .{ .name = "out of range", .input = "{{slice .SI 2 2 5}}", .output = "", .data = tval, .ok = false },
    .{ .name = "array[:]", .input = "{{slice .AI}}", .output = "[3 4 5]", .data = tval, .ok = true },
    .{ .name = "array[1:]", .input = "{{slice .AI 1}}", .output = "[4 5]", .data = tval, .ok = true },
    .{ .name = "array[1:2]", .input = "{{slice .AI 1 2}}", .output = "[4]", .data = tval, .ok = true },
    .{ .name = "pointer to array[:]", .input = "{{slice .PAI}}", .output = "[3 4 5]", .data = tval, .ok = true },
    .{ .name = "pointer to array[1:]", .input = "{{slice .PAI 1}}", .output = "[4 5]", .data = tval, .ok = true },
    .{ .name = "pointer to array[1:2]", .input = "{{slice .PAI 1 2}}", .output = "[4]", .data = tval, .ok = true },
    .{ .name = "string[:]", .input = "{{slice .S}}", .output = "xyz", .data = tval, .ok = true },
    .{ .name = "string[0:1]", .input = "{{slice .S 0 1}}", .output = "x", .data = tval, .ok = true },
    .{ .name = "string[1:]", .input = "{{slice .S 1}}", .output = "yz", .data = tval, .ok = true },
    .{ .name = "string[1:2]", .input = "{{slice .S 1 2}}", .output = "y", .data = tval, .ok = true },
    .{ .name = "out of range", .input = "{{slice .S 1 5}}", .output = "", .data = tval, .ok = false },
    .{ .name = "3-index slice of string", .input = "{{slice .S 1 2 2}}", .output = "", .data = tval, .ok = false },
    .{ .name = "slice of an interface field", .input = "{{slice .Empty3 0 1}}", .output = "[7]", .data = tval, .ok = true },
    .{ .name = "slice", .input = "{{len .SI}}", .output = "3", .data = tval, .ok = true },
    .{ .name = "map", .input = "{{len .MSI }}", .output = "3", .data = tval, .ok = true },
    .{ .name = "len of int", .input = "{{len 3}}", .output = "", .data = tval, .ok = false },
    .{ .name = "len of nothing", .input = "{{len .Empty0}}", .output = "", .data = tval, .ok = false },
    .{ .name = "len of an interface field", .input = "{{len .Empty3}}", .output = "2", .data = tval, .ok = true },
    .{ .name = "with true", .input = "{{with true}}{{.}}{{end}}", .output = "true", .data = tval, .ok = true },
    .{ .name = "with false", .input = "{{with false}}{{.}}{{else}}FALSE{{end}}", .output = "FALSE", .data = tval, .ok = true },
    .{ .name = "with 1", .input = "{{with 1}}{{.}}{{else}}ZERO{{end}}", .output = "1", .data = tval, .ok = true },
    .{ .name = "with 0", .input = "{{with 0}}{{.}}{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "with 1.5", .input = "{{with 1.5}}{{.}}{{else}}ZERO{{end}}", .output = "1.5", .data = tval, .ok = true },
    .{ .name = "with 0.0", .input = "{{with .FloatZero}}{{.}}{{else}}ZERO{{end}}", .output = "ZERO", .data = tval, .ok = true },
    .{ .name = "with emptystring", .input = "{{with ``}}{{.}}{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "with string", .input = "{{with `notempty`}}{{.}}{{else}}EMPTY{{end}}", .output = "notempty", .data = tval, .ok = true },
    .{ .name = "with emptyslice", .input = "{{with .SIEmpty}}{{.}}{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "with slice", .input = "{{with .SI}}{{.}}{{else}}EMPTY{{end}}", .output = "[3 4 5]", .data = tval, .ok = true },
    .{ .name = "with emptymap", .input = "{{with .MSIEmpty}}{{.}}{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "with map", .input = "{{with .MSIone}}{{.}}{{else}}EMPTY{{end}}", .output = "map[one:1]", .data = tval, .ok = true },
    .{ .name = "with empty interface, struct field", .input = "{{with .Empty4}}{{.V}}{{end}}", .output = "UinEmpty", .data = tval, .ok = true },
    .{ .name = "with $x int", .input = "{{with $x := .I}}{{$x}}{{end}}", .output = "17", .data = tval, .ok = true },
    .{ .name = "with $x struct.U.V", .input = "{{with $x := $}}{{$x.U.V}}{{end}}", .output = "v", .data = tval, .ok = true },
    .{ .name = "with variable and action", .input = "{{with $x := $}}{{$y := $.U.V}}{{$y}}{{end}}", .output = "v", .data = tval, .ok = true },
    .{ .name = "with on typed nil interface value", .input = "{{with .NonEmptyInterfaceTypedNil}}TRUE{{ end }}", .output = "", .data = tval, .ok = true },
    .{ .name = "with else with", .input = "{{with 0}}{{.}}{{else with true}}{{.}}{{end}}", .output = "true", .data = tval, .ok = true },
    .{ .name = "with else with chain", .input = "{{with 0}}{{.}}{{else with false}}{{.}}{{else with `notempty`}}{{.}}{{end}}", .output = "notempty", .data = tval, .ok = true },
    .{ .name = "range []int", .input = "{{range .SI}}-{{.}}-{{end}}", .output = "-3--4--5-", .data = tval, .ok = true },
    .{ .name = "range empty no else", .input = "{{range .SIEmpty}}-{{.}}-{{end}}", .output = "", .data = tval, .ok = true },
    .{ .name = "range []int else", .input = "{{range .SI}}-{{.}}-{{else}}EMPTY{{end}}", .output = "-3--4--5-", .data = tval, .ok = true },
    .{ .name = "range empty else", .input = "{{range .SIEmpty}}-{{.}}-{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "range []int break else", .input = "{{range .SI}}-{{.}}-{{break}}NOTREACHED{{else}}EMPTY{{end}}", .output = "-3-", .data = tval, .ok = true },
    .{ .name = "range []int continue else", .input = "{{range .SI}}-{{.}}-{{continue}}NOTREACHED{{else}}EMPTY{{end}}", .output = "-3--4--5-", .data = tval, .ok = true },
    .{ .name = "range []bool", .input = "{{range .SB}}-{{.}}-{{end}}", .output = "-true--false-", .data = tval, .ok = true },
    .{ .name = "range map", .input = "{{range .MSI}}-{{.}}-{{end}}", .output = "-1--3--2-", .data = tval, .ok = true },
    .{ .name = "range empty map no else", .input = "{{range .MSIEmpty}}-{{.}}-{{end}}", .output = "", .data = tval, .ok = true },
    .{ .name = "range map else", .input = "{{range .MSI}}-{{.}}-{{else}}EMPTY{{end}}", .output = "-1--3--2-", .data = tval, .ok = true },
    .{ .name = "range empty map else", .input = "{{range .MSIEmpty}}-{{.}}-{{else}}EMPTY{{end}}", .output = "EMPTY", .data = tval, .ok = true },
    .{ .name = "range empty interface", .input = "{{range .Empty3}}-{{.}}-{{else}}EMPTY{{end}}", .output = "-7--8-", .data = tval, .ok = true },
    .{ .name = "range empty nil", .input = "{{range .Empty0}}-{{.}}-{{end}}", .output = "", .data = tval, .ok = true },
    .{ .name = "range $x SI", .input = "{{range $x := .SI}}<{{$x}}>{{end}}", .output = "<3><4><5>", .data = tval, .ok = true },
    .{ .name = "range $x $y SI", .input = "{{range $x, $y := .SI}}<{{$x}}={{$y}}>{{end}}", .output = "<0=3><1=4><2=5>", .data = tval, .ok = true },
    .{ .name = "range $x MSIone", .input = "{{range $x := .MSIone}}<{{$x}}>{{end}}", .output = "<1>", .data = tval, .ok = true },
    .{ .name = "range $x $y MSIone", .input = "{{range $x, $y := .MSIone}}<{{$x}}={{$y}}>{{end}}", .output = "<one=1>", .data = tval, .ok = true },
    .{ .name = "range $x PSI", .input = "{{range $x := .PSI}}<{{$x}}>{{end}}", .output = "<21><22><23>", .data = tval, .ok = true },
    .{ .name = "declare in range", .input = "{{range $x := .PSI}}<{{$foo:=$x}}{{$x}}>{{end}}", .output = "<21><22><23>", .data = tval, .ok = true },
    .{ .name = "range int", .input = "{{range $v := .}}{{printf \"%T%d\" $v $v}}{{end}}", .output = "int0int1int2int3int4", .data = "5", .ok = true },
    .{ .name = "range 5", .input = "{{range $v := 5}}{{printf \"%T%d\" $v $v}}{{end}}", .output = "int0int1int2int3int4", .data = "null", .ok = true },
    .{ .name = "or as if true", .input = "{{or .SI \"slice is empty\"}}", .output = "[3 4 5]", .data = tval, .ok = true },
    .{ .name = "or as if false", .input = "{{or .SIEmpty \"slice is empty\"}}", .output = "slice is empty", .data = tval, .ok = true },
    .{ .name = "decimal", .input = "{{print 1234}}", .output = "1234", .data = tval, .ok = true },
    .{ .name = "decimal _", .input = "{{print 12_34}}", .output = "1234", .data = tval, .ok = true },
    .{ .name = "binary", .input = "{{print 0b101}}", .output = "5", .data = tval, .ok = true },
    .{ .name = "binary _", .input = "{{print 0b_1_0_1}}", .output = "5", .data = tval, .ok = true },
    .{ .name = "BINARY", .input = "{{print 0B101}}", .output = "5", .data = tval, .ok = true },
    .{ .name = "octal0", .input = "{{print 0377}}", .output = "255", .data = tval, .ok = true },
    .{ .name = "octal", .input = "{{print 0o377}}", .output = "255", .data = tval, .ok = true },
    .{ .name = "octal _", .input = "{{print 0o_3_7_7}}", .output = "255", .data = tval, .ok = true },
    .{ .name = "OCTAL", .input = "{{print 0O377}}", .output = "255", .data = tval, .ok = true },
    .{ .name = "hex", .input = "{{print 0x123}}", .output = "291", .data = tval, .ok = true },
    .{ .name = "hex _", .input = "{{print 0x1_23}}", .output = "291", .data = tval, .ok = true },
    .{ .name = "HEX", .input = "{{print 0X123ABC}}", .output = "1194684", .data = tval, .ok = true },
    .{ .name = "float", .input = "{{print 123.4}}", .output = "123.4", .data = tval, .ok = true },
    .{ .name = "float _", .input = "{{print 0_0_1_2_3.4}}", .output = "123.4", .data = tval, .ok = true },
    .{ .name = "hex float", .input = "{{print +0x1.ep+2}}", .output = "7.5", .data = tval, .ok = true },
    .{ .name = "hex float _", .input = "{{print +0x_1.e_0p+0_2}}", .output = "7.5", .data = tval, .ok = true },
    .{ .name = "HEX float", .input = "{{print +0X1.EP+2}}", .output = "7.5", .data = tval, .ok = true },
    .{ .name = "print multi", .input = "{{print 1_2_3_4 7.5_00_00_00}}", .output = "1234 7.5", .data = tval, .ok = true },
    .{ .name = "print multi2", .input = "{{print 1234 0x0_1.e_0p+02}}", .output = "1234 7.5", .data = tval, .ok = true },
    .{ .name = "bug4", .input = "{{if .Empty0}}non-nil{{else}}nil{{end}}", .output = "nil", .data = tval, .ok = true },
    .{ .name = "bug6a", .input = "{{vfunc .V0 .V1}}", .output = "vfunc", .data = tval, .ok = true },
    .{ .name = "bug6b", .input = "{{vfunc .V0 .V0}}", .output = "vfunc", .data = tval, .ok = true },
    .{ .name = "bug6c", .input = "{{vfunc .V1 .V0}}", .output = "vfunc", .data = tval, .ok = true },
    .{ .name = "bug6d", .input = "{{vfunc .V1 .V1}}", .output = "vfunc", .data = tval, .ok = true },
    .{ .name = "bug7a", .input = "{{3 2}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug7b", .input = "{{$x := 1}}{{$x 2}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug7c", .input = "{{$x := 1}}{{3 | $x}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug8a", .input = "{{3|oneArg}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug8b", .input = "{{4|dddArg 3}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug9", .input = "{{.cause}}", .output = "neglect", .data = "{\"cause\":\"neglect\"}", .ok = true },
    .{ .name = "bug10", .input = "{{mapOfThree.three}}-{{(mapOfThree).three}}", .output = "3-3", .data = "0", .ok = true },
    .{ .name = "bug11", .input = "{{valueString .PS}}", .output = "", .data = "{}", .ok = false },
    .{ .name = "bug12xe", .input = "{{printf `%T` 0xef}}", .output = "int", .data = "{}", .ok = true },
    .{ .name = "bug12xE", .input = "{{printf `%T` 0xEE}}", .output = "int", .data = "{}", .ok = true },
    .{ .name = "bug12Xe", .input = "{{printf `%T` 0Xef}}", .output = "int", .data = "{}", .ok = true },
    .{ .name = "bug12XE", .input = "{{printf `%T` 0XEE}}", .output = "int", .data = "{}", .ok = true },
    .{ .name = "bug14a", .input = "{{(nil).True}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug14b", .input = "{{$x := nil}}{{$x.anything}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug14c", .input = "{{$x := (1.0)}}{{$y := (\"hello\")}}{{$x.anything}}{{$y.true}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug15", .input = "{{valueString returnInt}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16a", .input = "{{true|printf}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16b", .input = "{{1|printf}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16c", .input = "{{1.1|printf}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16d", .input = "{{'x'|printf}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16f", .input = "{{true|twoArgs \"xxx\"}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16g", .input = "{{\"aaa\" |twoArgs \"bbb\"}}", .output = "twoArgs=bbbaaa", .data = tval, .ok = true },
    .{ .name = "bug16h", .input = "{{1|oneArg}}", .output = "", .data = tval, .ok = false },
    .{ .name = "bug16i", .input = "{{\"aaa\"|oneArg}}", .output = "oneArg=aaa", .data = tval, .ok = true },
    .{ .name = "bug16k", .input = "{{\"aaa\"|printf }}", .output = "aaa", .data = tval, .ok = true },
    .{ .name = "bug17c", .input = "{{len .NonEmptyInterfacePtS}}", .output = "2", .data = tval, .ok = true },
    .{ .name = "bug17d", .input = "{{index .NonEmptyInterfacePtS 0}}", .output = "a", .data = tval, .ok = true },
    .{ .name = "bug17e", .input = "{{range .NonEmptyInterfacePtS}}-{{.}}-{{end}}", .output = "-a--b-", .data = tval, .ok = true },
    .{ .name = "bug18a", .input = "{{eq . '.'}}", .output = "true", .data = "46", .ok = true },
    .{ .name = "bug18b", .input = "{{eq . 'e'}}", .output = "true", .data = "101", .ok = true },
    .{ .name = "bug18c", .input = "{{eq . 'P'}}", .output = "true", .data = "80", .ok = true },
    .{ .name = "issue56490", .input = "{{$i := 0}}{{$x := 0}}{{range $i = .AI}}{{end}}{{$i}}", .output = "5", .data = tval, .ok = true },
    .{ .name = "issue60801", .input = "{{$k := 0}}{{$v := 0}}{{range $k, $v = .AI}}{{$k}}={{$v}} {{end}}", .output = "0=3 1=4 2=5 ", .data = tval, .ok = true },
};

// TestExecute. Left out are the cases of Go values that JSON does not have (complex numbers, structs,
// methods, function values, channels, iterators, pointers, sized integers, capacities).
test "Execute" {
    var failures: usize = 0;
    for (exec_cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try run(arena.allocator(), case.name, case.input, case.data, false);
        if (case.ok and got.failed != null) {
            std.debug.print("{s}: unexpected error: {s}\n", .{ case.name, got.failed.? });
        } else if (!case.ok and got.failed == null) {
            std.debug.print("{s}: expected an error, got {s}\n", .{ case.name, got.output });
        } else if (case.ok and !std.mem.eql(u8, got.output, case.output)) {
            std.debug.print("{s}: expected {s} got {s}\n", .{ case.name, case.output, got.output });
        } else continue;
        failures += 1;
    }
    try testing.expectEqual(0, failures);
}

const comparisons = [_]struct { Bytes, Bytes, bool }{
    .{ "eq true true", "true", true },
    .{ "eq true false", "false", true },
    .{ "eq 1.5 1.5", "true", true },
    .{ "eq 1.5 2.5", "false", true },
    .{ "eq 1 1", "true", true },
    .{ "eq 1 2", "false", true },
    .{ "eq `xy` `xy`", "true", true },
    .{ "eq `xy` `xyz`", "false", true },
    .{ "eq .Uthree .Uthree", "true", true },
    .{ "eq .Uthree .Ufour", "false", true },
    .{ "eq 3 4 5 6 3", "true", true },
    .{ "eq 3 4 5 6 7", "false", true },
    .{ "ne true true", "false", true },
    .{ "ne true false", "true", true },
    .{ "ne 1.5 1.5", "false", true },
    .{ "ne 1.5 2.5", "true", true },
    .{ "ne 1 1", "false", true },
    .{ "ne 1 2", "true", true },
    .{ "ne `xy` `xy`", "false", true },
    .{ "ne `xy` `xyz`", "true", true },
    .{ "ne .Uthree .Uthree", "false", true },
    .{ "ne .Uthree .Ufour", "true", true },
    .{ "lt 1.5 1.5", "false", true },
    .{ "lt 1.5 2.5", "true", true },
    .{ "lt 1 1", "false", true },
    .{ "lt 1 2", "true", true },
    .{ "lt `xy` `xy`", "false", true },
    .{ "lt `xy` `xyz`", "true", true },
    .{ "lt .Uthree .Uthree", "false", true },
    .{ "lt .Uthree .Ufour", "true", true },
    .{ "le 1.5 1.5", "true", true },
    .{ "le 1.5 2.5", "true", true },
    .{ "le 2.5 1.5", "false", true },
    .{ "le 1 1", "true", true },
    .{ "le 1 2", "true", true },
    .{ "le 2 1", "false", true },
    .{ "le `xy` `xy`", "true", true },
    .{ "le `xy` `xyz`", "true", true },
    .{ "le `xyz` `xy`", "false", true },
    .{ "le .Uthree .Uthree", "true", true },
    .{ "le .Uthree .Ufour", "true", true },
    .{ "le .Ufour .Uthree", "false", true },
    .{ "gt 1.5 1.5", "false", true },
    .{ "gt 1.5 2.5", "false", true },
    .{ "gt 1 1", "false", true },
    .{ "gt 2 1", "true", true },
    .{ "gt 1 2", "false", true },
    .{ "gt `xy` `xy`", "false", true },
    .{ "gt `xy` `xyz`", "false", true },
    .{ "gt .Uthree .Uthree", "false", true },
    .{ "gt .Uthree .Ufour", "false", true },
    .{ "gt .Ufour .Uthree", "true", true },
    .{ "ge 1.5 1.5", "true", true },
    .{ "ge 1.5 2.5", "false", true },
    .{ "ge 2.5 1.5", "true", true },
    .{ "ge 1 1", "true", true },
    .{ "ge 1 2", "false", true },
    .{ "ge 2 1", "true", true },
    .{ "ge `xy` `xy`", "true", true },
    .{ "ge `xy` `xyz`", "false", true },
    .{ "ge `xyz` `xy`", "true", true },
    .{ "ge .Uthree .Uthree", "true", true },
    .{ "ge .Uthree .Ufour", "false", true },
    .{ "ge .Ufour .Uthree", "true", true },
    .{ "eq .Uthree .Three", "true", true },
    .{ "eq .Three .Uthree", "true", true },
    .{ "le .Uthree .Three", "true", true },
    .{ "le .Three .Uthree", "true", true },
    .{ "ge .Uthree .Three", "true", true },
    .{ "ge .Three .Uthree", "true", true },
    .{ "lt .Uthree .Three", "false", true },
    .{ "lt .Three .Uthree", "false", true },
    .{ "gt .Uthree .Three", "false", true },
    .{ "gt .Three .Uthree", "false", true },
    .{ "eq .Ufour .Three", "false", true },
    .{ "lt .Ufour .Three", "false", true },
    .{ "gt .Ufour .Three", "true", true },
    .{ "eq .NegOne .Uthree", "false", true },
    .{ "eq .Uthree .NegOne", "false", true },
    .{ "ne .NegOne .Uthree", "true", true },
    .{ "ne .Uthree .NegOne", "true", true },
    .{ "lt .NegOne .Uthree", "true", true },
    .{ "lt .Uthree .NegOne", "false", true },
    .{ "le .NegOne .Uthree", "true", true },
    .{ "le .Uthree .NegOne", "false", true },
    .{ "gt .NegOne .Uthree", "false", true },
    .{ "gt .Uthree .NegOne", "true", true },
    .{ "ge .NegOne .Uthree", "false", true },
    .{ "ge .Uthree .NegOne", "true", true },
    .{ "eq (index `x` 0) 'x'", "true", true },
    .{ "eq (index `x` 0) 'y'", "false", true },
    .{ "eq .Map .Map", "true", true },
    .{ "eq .Map nil", "true", true },
    .{ "eq nil .Map", "true", true },
    .{ "eq .Map .NonNilMap", "false", true },
    .{ "eq `xy` 1", "", false },
    .{ "eq 2 2.0", "", false },
    .{ "lt true true", "", false },
    .{ "eq .NonNilMap .NonNilMap", "", false },
};

// TestComparison, without complex numbers, pointers, structs, typed nil maps and interfaces.
test "Comparison" {
    const data = "{\"Uthree\":3,\"Ufour\":4,\"NegOne\":-1,\"Three\":3,\"NonNilMap\":{},\"Map\":null,\"V1\":{}}";
    var failures: usize = 0;
    for (comparisons) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const input = try std.fmt.allocPrint(a, "{{{{if {s}}}}}true{{{{else}}}}false{{{{end}}}}", .{case[0]});
        const got = try run(a, "empty", input, data, false);
        const good = if (case[2]) got.failed == null and std.mem.eql(u8, got.output, case[1]) else got.failed != null;
        if (!good) {
            std.debug.print("{s}: got {s} {s}\n", .{ case[0], got.output, got.failed orelse "" });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

fn expectOutput(input: Bytes, data: Bytes, expected: Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try run(arena.allocator(), "t", input, data, false);
    if (got.failed) |message| std.debug.print("{s}\n", .{message});
    try testing.expect(got.failed == null);
    try testing.expectEqualStrings(expected, got.output);
}

fn expectFailure(name: Bytes, input: Bytes, data: Bytes, strict: bool, part: Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try run(arena.allocator(), name, input, data, strict);
    const message = got.failed orelse return error.ExpectedFailure;
    if (std.mem.find(u8, message, part) == null) {
        std.debug.print("{s} does not contain {s}\n", .{ message, part });
        return error.WrongMessage;
    }
}

test "ExecError" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\line 1
        \\line 2
        \\line 3
        \\{{template "one" .}}
        \\{{define "one"}}{{template "two" .}}{{end}}
        \\{{define "two"}}{{template "three" .}}{{end}}
        \\{{define "three"}}{{index "hi" $}}{{end}}
    ;
    const got = try run(arena.allocator(), "top", text, "5", false);
    try testing.expectEqualStrings("template: top:7:20: executing \"three\" at <index \"hi\" $>: error calling index: index out of range: 5", got.failed.?);
}

// TestTree, with the default delimiters.
test "Tree" {
    const template =
        \\{{- define "tree" -}}
        \\[{{- .Val -}}{{- with .Left -}}{{template "tree" . -}}{{- end -}}{{- with .Right -}}{{- template "tree" . -}}{{- end -}}]
        \\{{- end -}}
        \\{{template "tree" .}}
    ;
    const data =
        \\{"Val":1,"Left":{"Val":2,"Left":{"Val":3,"Left":{"Val":4}},"Right":{"Val":5,"Left":{"Val":6}}},
        \\"Right":{"Val":7,"Left":{"Val":8,"Left":{"Val":9}},"Right":{"Val":10,"Left":{"Val":11}}}}
    ;
    try expectOutput(template, data, "[1[2[3[4]][5[6]]][7[8[9]][10[11]]]]");
}

test "FinalForPrintf" {
    try expectOutput("{{\"x\" | printf}}", "0", "x");
}

test "MissingMapKey" {
    try expectOutput("{{.x}} {{.y}}", "{\"x\":99}", "99 <no value>");
    try expectFailure("t1", "{{.x}} {{.y}}", "{\"x\":99}", true, "map has no entry for key \"y\"");
    try expectFailure("t1", "{{.x}} {{.y}}", "null", true, "nil data; no entry for key \"x\"");
}

test "UnterminatedStringError" {
    try expectFailure("X", "hello\n\n{{`unterminated\n\n\n\n}}\n some more\n\n", "null", false, "X:3: unterminated raw quoted string");
}

test "IsTrue" {
    const truths = [_]Value{ .{ .bool = true }, .{ .int = 1 }, .{ .float = 1.5 }, .{ .string = "x" }, .{ .array = &.{.null} } };
    const lies = [_]Value{ .missing, .nil, .{ .bool = false }, .{ .int = 0 }, .{ .float = 0 }, .{ .string = "" }, .{ .array = &.{} }, .{ .map = &.{} } };
    for (truths) |value| try testing.expect(value.isTrue());
    for (lies) |value| try testing.expect(!value.isTrue());
}

test "Block" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var template: Template = .init(testing.allocator, .text);
    defer template.deinit();
    var diag: Template.Diagnostic = .{};
    try template.parse("root", "a({{block \"inner\" .}}bar({{.}})baz{{end}})b", &diag);
    try template.prepare("root", &diag);
    var out: std.Io.Writer.Allocating = .init(a);
    try template.execute(a, &out.writer, "root", .{ .string = "hello" }, &diag);
    try testing.expectEqualStrings("a(bar(hello)baz)b", out.written());

    // A later definition takes the place of the block.
    var replaced: Template = .init(testing.allocator, .text);
    defer replaced.deinit();
    try replaced.parse("root", "a({{block \"inner\" .}}bar({{.}})baz{{end}})b", &diag);
    try replaced.parse("other", "{{define \"inner\"}}goodbye{{end}}", &diag);
    try replaced.prepare("root", &diag);
    out = .init(a);
    try replaced.execute(a, &out.writer, "root", .{ .string = "hello" }, &diag);
    try testing.expectEqualStrings("a(goodbye)b", out.written());
}

test "EvalFieldErrors" {
    // MissingFieldOnNil, MissingFieldOnValue
    try expectFailure("t", "{{.MissingField}}", "1", false, "can't evaluate field MissingField in type int");
    try expectFailure("t", "{{.a.MissingField}}", "{\"a\":null}", false, "nil pointer evaluating interface {}.MissingField");
}

test "MaxExecDepth" {
    try expectFailure("tmpl", "{{template \"tmpl\" .}}", "null", false, "exceeded maximum template depth");
}

// TestIssue31810, TestIssue43065, TestIssue48215
test "Issues" {
    try expectOutput("{{ (.)  }}", "\"result\"", "result");
    try expectFailure("t", "{{ (.) \"result\" }}", "1", false, "can't give argument to non-function");
}

test "JSEscaping" {
    const cases = [_]struct { Bytes, Bytes }{
        .{ "a", "a" },
        .{ "'foo", "\\'foo" },
        .{ "Go \"jump\" \\", "Go \\\"jump\\\" \\\\" },
        .{ "Yukihiro says \"\u{4eca}\u{65e5}\u{306f}\u{4e16}\u{754c}\"", "Yukihiro says \\\"\u{4eca}\u{65e5}\u{306f}\u{4e16}\u{754c}\\\"" },
        .{ "unprintable \u{fffe}", "unprintable \\uFFFE" },
        .{ "<html>", "\\u003Chtml\\u003E" },
        .{ "no = in attributes", "no \\u003D in attributes" },
        .{ "&#x27; does not become HTML entity", "\\u0026#x27; does not become HTML entity" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |case| try testing.expectEqualStrings(case[1], try @import("escapers.zig").jsEscapeText(arena.allocator(), case[0]));
}
