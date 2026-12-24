// Ported from: tools/inflector/inflector.go, singularize.go
const text = @import("text.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const ascii = std.ascii;
const Regexp = @import("regexp/Regexp.zig");
fn eq(left: Bytes, right: Bytes) bool {
    return std.mem.eql(u8, left, right);
}
pub fn sanitize(allocator: Allocator, source: Bytes, pattern: Bytes) ![]u8 {
    var re = try Regexp.compile(allocator, pattern);
    defer re.deinit();
    return re.replaceAll(allocator, source, "");
}
test "Sanitize" {
    const allocator = std.testing.allocator;
    for ([_]Bytes{ "", " ", " ", "", "abcABC" }, [_]Bytes{ "", "", " ", "[A-Z]", "[A-Z]" }, [_]Bytes{ "", " ", "", "", "abc" }) |s, p, want| {
        const result = try sanitize(allocator, s, p);
        defer allocator.free(result);
        try std.testing.expectEqualStrings(want, result);
    }
    try std.testing.expectError(error.MissingBracket, sanitize(allocator, "abcABC", "[A-Z"));
}

// Caller owns each result.
pub fn ucFirst(allocator: Allocator, input: Bytes) ![]u8 {
    return capitalize(allocator, input, false);
}
pub fn sentenize(allocator: Allocator, input: Bytes) ![]u8 {
    return capitalize(allocator, text.trim(input), true);
}
fn capitalize(allocator: Allocator, input: Bytes, sentence: bool) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var rest = input;
    while (rest.len != 0) {
        const rune = text.decode(rest);
        try text.append(allocator, &result, if (result.items.len == 0) text.upper(rune.c) else rune.c);
        rest = rest[rune.size..];
    }
    if (sentence and input.len > 0 and std.mem.findScalar(u8, ".?!", input[input.len - 1]) == null)
        try result.append(allocator, '.');
    return result.toOwnedSlice(allocator);
}
pub fn columnify(allocator: Allocator, source: Bytes) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (source) |b| {
        if (ascii.isAlphanumeric(b) or std.mem.findScalar(u8, ".*-_@#", b) != null) try out.append(allocator, b);
    }
    return out.toOwnedSlice(allocator);
}
pub fn snakecase(allocator: Allocator, source: Bytes) ![]u8 {
    return words(allocator, source, false);
}
pub fn camelize(allocator: Allocator, source: Bytes) ![]u8 {
    return words(allocator, source, true);
}
fn words(allocator: Allocator, source: Bytes, camel: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var boundary = true;
    if (camel) {
        var rest = source;
        while (rest.len != 0) {
            const rune = text.decode(rest);
            rest = rest[rune.size..];
            if (!text.alphanumeric(rune.c)) {
                boundary = true;
                continue;
            }
            try text.append(allocator, &out, if (boundary) text.upper(rune.c) else rune.c);
            boundary = false;
        }
        return out.toOwnedSlice(allocator);
    }
    var upper = false;
    for (source) |b| {
        if (!ascii.isAlphanumeric(b)) {
            boundary = true;
            continue;
        }
        if (out.items.len > 0 and (boundary or (!upper and ascii.isUpper(b)))) try out.append(allocator, '_');
        try out.append(allocator, ascii.toLower(b));
        boundary = false;
        upper = ascii.isUpper(b);
    }
    return out.toOwnedSlice(allocator);
}

// Ordered suffix rules preserve the original spelling of the captured stem.
const Rule = struct { Bytes, usize, Bytes };
const rules = [_]Rule{
    .{ "nese rese lese mese deer fish sheep measles ois pox media ss", 0, "" },
    .{ "statuses", 7, "tatus" },
    .{ "feet", 3, "oot" },
    .{ "teeth", 4, "ooth" },
    .{ "menus", 1, "" },
    .{ "quizzes", 3, "" },
    .{ "matrices", 4, "ix" },
    .{ "vertices indices", 4, "ex" },
    .{ "^oxen", 2, "" },
    .{ "aliases", 2, "" },
    .{ "alumni bacilli cacti foci fungi nuclei radii stimuli syllabi termini viri virii", 1, "us" },
    .{ "faxes taxes waxes", 2, "" },
    .{ "crises axes testes", 2, "is" },
    .{ "shoes", 1, "" },
    .{ "oes", 2, "" },
    .{ "ouses", 5, "ouse" },
    .{ "!a:uses", 4, "us" },
    .{ "mice lice |ice", 3, "ouse" },
    .{ "xes ches sses shes", 2, "" },
    .{ "movies", 5, "ovie" },
    .{ "series", 5, "eries" },
    .{ "!aeiouy:ies quies", 3, "y" },
    .{ "lves rves", 3, "f" },
    .{ "tives hives drives", 1, "" },
    .{ "!fo:ves", 3, "fe" },
    .{ "analyses diagnoses ^bases prognoses synopses theses", 3, "sis" },
    .{ "parentheses", 3, "psis" },
    .{ "ta ia", 1, "um" },
    .{ "people", 5, "erson" },
    .{ "men", 2, "an" },
    .{ "children", 7, "hild" },
    .{ "news", 3, "ews" },
    .{ "netherlands", 10, "etherlands" },
    .{ "eaus", 4, "eau" },
    .{ "us", 0, "" },
    .{ "s", 1, "" },
};
pub fn singularize(allocator: Allocator, source: Bytes) ![]u8 {
    for (rules) |rule| {
        if (eq(rule[0], "^oxen") and source.len >= 4 and ascii.eqlIgnoreCase(source[0..4], "oxen"))
            return std.mem.concat(allocator, u8, &.{ source[0..2], source[4..] });
        if (eq(rule[0], "faxes taxes waxes") and source.len > 5) {
            var i: usize = 0;
            while (i + 5 <= source.len) : (i += 1) {
                if (std.mem.findScalar(u8, "ftw", ascii.toLower(source[i])) != null and ascii.eqlIgnoreCase(source[i + 1 .. i + 5], "axes")) {
                    var re = try Regexp.compile(allocator, "(?i)([ftw]ax)es");
                    defer re.deinit();
                    return re.replaceAll(allocator, source, "$1");
                }
            }
        }
        var patterns = std.mem.splitScalar(u8, rule[0], ' ');
        while (patterns.next()) |pattern| {
            var suffix = pattern;
            if (pattern[0] == '^') {
                suffix = pattern[1..];
                if (source.len != suffix.len) continue;
            } else if (pattern[0] == '!') {
                const i = std.mem.findScalar(u8, pattern, ':').?; // Every "!" rule of the table has one.
                suffix = pattern[i + 1 ..];
                if (source.len <= suffix.len or std.mem.findScalar(u8, pattern[1..i], ascii.toLower(source[source.len - suffix.len - 1])) != null) continue;
            }
            if (source.len >= suffix.len and ascii.eqlIgnoreCase(source[source.len - suffix.len ..], suffix))
                return std.mem.concat(allocator, u8, &.{ source[0 .. source.len - rule[1]], rule[2] });
        }
    }
    return allocator.dupe(u8, source);
}
test "UcFirst" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try ucFirst(arena.allocator(), ""));
    try std.testing.expectEqualStrings(" ", try ucFirst(arena.allocator(), " "));
    try std.testing.expectEqualStrings("Test", try ucFirst(arena.allocator(), "Test"));
    try std.testing.expectEqualStrings("Test", try ucFirst(arena.allocator(), "test"));
    try std.testing.expectEqualStrings("Test test2", try ucFirst(arena.allocator(), "test test2"));
}
test "Columnify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try columnify(arena.allocator(), ""));
    try std.testing.expectEqualStrings("", try columnify(arena.allocator(), "   "));
    try std.testing.expectEqualStrings("123", try columnify(arena.allocator(), "123"));
    try std.testing.expectEqualStrings("Test.", try columnify(arena.allocator(), "Test."));
    try std.testing.expectEqualStrings("test", try columnify(arena.allocator(), " test "));
    try std.testing.expectEqualStrings("test1.test2", try columnify(arena.allocator(), "test1.test2"));
    try std.testing.expectEqualStrings("@testabc", try columnify(arena.allocator(), "@test!abc"));
    try std.testing.expectEqualStrings("#testabc", try columnify(arena.allocator(), "#test?abc"));
    try std.testing.expectEqualStrings("123test123#", try columnify(arena.allocator(), "123test(123)#"));
    try std.testing.expectEqualStrings("test1--test2", try columnify(arena.allocator(), "test1--test2"));
}
test "Sentenize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try sentenize(arena.allocator(), ""));
    try std.testing.expectEqualStrings("", try sentenize(arena.allocator(), "   "));
    try std.testing.expectEqualStrings(".", try sentenize(arena.allocator(), "."));
    try std.testing.expectEqualStrings("?", try sentenize(arena.allocator(), "?"));
    try std.testing.expectEqualStrings("!", try sentenize(arena.allocator(), "!"));
    try std.testing.expectEqualStrings("Test.", try sentenize(arena.allocator(), "Test"));
    try std.testing.expectEqualStrings("Test.", try sentenize(arena.allocator(), " test "));
    try std.testing.expectEqualStrings("Hello world.", try sentenize(arena.allocator(), "hello world"));
    try std.testing.expectEqualStrings("Hello world.", try sentenize(arena.allocator(), "hello world."));
    try std.testing.expectEqualStrings("Hello world!", try sentenize(arena.allocator(), "hello world!"));
    try std.testing.expectEqualStrings("Hello world?", try sentenize(arena.allocator(), "hello world?"));
}
test "Snakecase" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try snakecase(arena.allocator(), ""));
    try std.testing.expectEqualStrings("", try snakecase(arena.allocator(), "  "));
    try std.testing.expectEqualStrings("", try snakecase(arena.allocator(), "!@#$%^"));
    try std.testing.expectEqualStrings("", try snakecase(arena.allocator(), "..."));
    try std.testing.expectEqualStrings("", try snakecase(arena.allocator(), "_"));
    try std.testing.expectEqualStrings("john_doe", try snakecase(arena.allocator(), "John Doe"));
    try std.testing.expectEqualStrings("john_doe", try snakecase(arena.allocator(), "John_Doe"));
    try std.testing.expectEqualStrings("a_b_c_d_e_123", try snakecase(arena.allocator(), ".a!b@c#d$e%123. "));
    try std.testing.expectEqualStrings("hello_world", try snakecase(arena.allocator(), "HelloWorld"));
    try std.testing.expectEqualStrings("hello_world1_hello_world2", try snakecase(arena.allocator(), "HelloWorld1HelloWorld2"));
    try std.testing.expectEqualStrings("test", try snakecase(arena.allocator(), "TEST"));
    try std.testing.expectEqualStrings("test_abr", try snakecase(arena.allocator(), "testABR"));
}
test "Camelize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try camelize(arena.allocator(), ""));
    try std.testing.expectEqualStrings("", try camelize(arena.allocator(), " "));
    try std.testing.expectEqualStrings("Test", try camelize(arena.allocator(), "Test"));
    try std.testing.expectEqualStrings("Test", try camelize(arena.allocator(), "test"));
    try std.testing.expectEqualStrings("TestTest2", try camelize(arena.allocator(), "testTest2"));
    try std.testing.expectEqualStrings("TestTest2", try camelize(arena.allocator(), "TestTest2"));
    try std.testing.expectEqualStrings("TestTest2", try camelize(arena.allocator(), "test test2"));
    try std.testing.expectEqualStrings("TestTest2", try camelize(arena.allocator(), "test-test2"));
    try std.testing.expectEqualStrings("TestTest2", try camelize(arena.allocator(), "test'test2"));
    try std.testing.expectEqualStrings("Test1test2", try camelize(arena.allocator(), "test1test2"));
    try std.testing.expectEqualStrings("1testTest2", try camelize(arena.allocator(), "1test-test2"));
    try std.testing.expectEqualStrings("123", try camelize(arena.allocator(), "123"));
    try std.testing.expectEqualStrings("123a", try camelize(arena.allocator(), "123a"));
}
test "Singularize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("abcnese", try singularize(arena.allocator(), "abcnese"));
    try std.testing.expectEqualStrings("deer", try singularize(arena.allocator(), "deer"));
    try std.testing.expectEqualStrings("sheep", try singularize(arena.allocator(), "sheep"));
    try std.testing.expectEqualStrings("measles", try singularize(arena.allocator(), "measles"));
    try std.testing.expectEqualStrings("pox", try singularize(arena.allocator(), "pox"));
    try std.testing.expectEqualStrings("media", try singularize(arena.allocator(), "media"));
    try std.testing.expectEqualStrings("bliss", try singularize(arena.allocator(), "bliss"));
    try std.testing.expectEqualStrings("sea-bass", try singularize(arena.allocator(), "sea-bass"));
    try std.testing.expectEqualStrings("Status", try singularize(arena.allocator(), "Statuses"));
    try std.testing.expectEqualStrings("Foot", try singularize(arena.allocator(), "Feet"));
    try std.testing.expectEqualStrings("Tooth", try singularize(arena.allocator(), "Teeth"));
    try std.testing.expectEqualStrings("abcmenu", try singularize(arena.allocator(), "abcmenus"));
    try std.testing.expectEqualStrings("Quiz", try singularize(arena.allocator(), "Quizzes"));
    try std.testing.expectEqualStrings("Matrix", try singularize(arena.allocator(), "Matrices"));
    try std.testing.expectEqualStrings("Vertex", try singularize(arena.allocator(), "Vertices"));
    try std.testing.expectEqualStrings("Index", try singularize(arena.allocator(), "Indices"));
    try std.testing.expectEqualStrings("Alias", try singularize(arena.allocator(), "Aliases"));
    try std.testing.expectEqualStrings("Alumnus", try singularize(arena.allocator(), "Alumni"));
    try std.testing.expectEqualStrings("Bacillus", try singularize(arena.allocator(), "Bacilli"));
    try std.testing.expectEqualStrings("Cactus", try singularize(arena.allocator(), "Cacti"));
    try std.testing.expectEqualStrings("Fungus", try singularize(arena.allocator(), "Fungi"));
    try std.testing.expectEqualStrings("Nucleus", try singularize(arena.allocator(), "Nuclei"));
    try std.testing.expectEqualStrings("Radius", try singularize(arena.allocator(), "Radii"));
    try std.testing.expectEqualStrings("Stimulus", try singularize(arena.allocator(), "Stimuli"));
    try std.testing.expectEqualStrings("Syllabus", try singularize(arena.allocator(), "Syllabi"));
    try std.testing.expectEqualStrings("Terminus", try singularize(arena.allocator(), "Termini"));
    try std.testing.expectEqualStrings("Virus", try singularize(arena.allocator(), "Viri"));
    try std.testing.expectEqualStrings("Fax", try singularize(arena.allocator(), "Faxes"));
    try std.testing.expectEqualStrings("Crisis", try singularize(arena.allocator(), "Crises"));
    try std.testing.expectEqualStrings("Axis", try singularize(arena.allocator(), "Axes"));
    try std.testing.expectEqualStrings("Shoe", try singularize(arena.allocator(), "Shoes"));
    try std.testing.expectEqualStrings("abco", try singularize(arena.allocator(), "abcoes"));
    try std.testing.expectEqualStrings("House", try singularize(arena.allocator(), "Houses"));
    try std.testing.expectEqualStrings("Mouse", try singularize(arena.allocator(), "Mice"));
    try std.testing.expectEqualStrings("abcx", try singularize(arena.allocator(), "abcxes"));
    try std.testing.expectEqualStrings("Movie", try singularize(arena.allocator(), "Movies"));
    try std.testing.expectEqualStrings("Series", try singularize(arena.allocator(), "Series"));
    try std.testing.expectEqualStrings("abcquy", try singularize(arena.allocator(), "abcquies"));
    try std.testing.expectEqualStrings("Relative", try singularize(arena.allocator(), "Relatives"));
    try std.testing.expectEqualStrings("Drive", try singularize(arena.allocator(), "Drives"));
    try std.testing.expectEqualStrings("aardwolf", try singularize(arena.allocator(), "aardwolves"));
    try std.testing.expectEqualStrings("Analysis", try singularize(arena.allocator(), "Analyses"));
    try std.testing.expectEqualStrings("Diagnosis", try singularize(arena.allocator(), "Diagnoses"));
    try std.testing.expectEqualStrings("Person", try singularize(arena.allocator(), "People"));
    try std.testing.expectEqualStrings("Man", try singularize(arena.allocator(), "Men"));
    try std.testing.expectEqualStrings("Child", try singularize(arena.allocator(), "Children"));
    try std.testing.expectEqualStrings("News", try singularize(arena.allocator(), "News"));
    try std.testing.expectEqualStrings("Netherlands", try singularize(arena.allocator(), "Netherlands"));
    try std.testing.expectEqualStrings("Tableau", try singularize(arena.allocator(), "Tableaus"));
    try std.testing.expectEqualStrings("Currency", try singularize(arena.allocator(), "Currencies"));
    try std.testing.expectEqualStrings("abc", try singularize(arena.allocator(), "abcs"));
    try std.testing.expectEqualStrings("abc", try singularize(arena.allocator(), "abc"));
}

test "Unicode editor labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("École�", try ucFirst(arena.allocator(), "école\xff"));
    try std.testing.expectEqualStrings("Жизнь.", try sentenize(arena.allocator(), "\u{a0}жизнь\u{3000}"));
    try std.testing.expectEqualStrings("ÜberΔelta42", try camelize(arena.allocator(), "über😀δelta-42"));
}

test "names free all they take when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            inline for (.{ ucFirst, sentenize, columnify, snakecase, camelize, singularize }) |change| {
                gpa.free(try change(gpa, "some long Names_of 12 Faxes"));
            }
            gpa.free(try sanitize(gpa, "abc123", "[0-9]+"));
        }
    }.run, .{});
}
