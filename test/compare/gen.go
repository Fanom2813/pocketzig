// Prints answers of the real PocketBase Go code, one case per line: kind, argument, input, expected answer (hex, "!" is an error).
// Run it inside the PocketBase source: see test/compare/README.md.
package main

import (
	"bufio"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"fmt"
	"math"
	"math/rand"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	validation "ganigeorgiev.com/pocketbase/ozzo-validation/v4"
	"ganigeorgiev.com/pocketbase/ozzo-validation/v4/is"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/inflector"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/picker"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/security"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/types"
	"golang.org/x/crypto/bcrypt"
)

var out = bufio.NewWriter(os.Stdout)
var r = rand.New(rand.NewSource(seed()))

// seed is 7, or the number in SEED for other inputs.
func seed() int64 {
	n, err := strconv.ParseInt(os.Getenv("SEED"), 10, 64)
	if err != nil {
		return 7
	}
	return n
}

func emit(kind, arg, in, want string, failed bool) {
	w := hex.EncodeToString([]byte(want))
	if failed {
		w = "!"
	}
	fmt.Fprintf(out, "%s\t%s\t%s\t%s\n", kind, hex.EncodeToString([]byte(arg)), hex.EncodeToString([]byte(in)), w)
}

func pick(list []string) string { return list[r.Intn(len(list))] }

func join(parts []string, max int) string {
	var b strings.Builder
	for n := r.Intn(max + 1); n > 0; n-- {
		b.WriteString(pick(parts))
	}
	return b.String()
}

var pieces = []string{"a", "Zig", "0", "9", " ", "  ", "_", "-", ".", ",", "é", "ß", "İ", "日本", "😀", "\u2028", "\u00a0", "<b>", "&", "\"", "\\", "/", "\n", "\t", "\x00", "\x1f", "\x7f", "\xff", "\xc3", "\xed\xa0\x80", "HTTPServer", "camelCase", "snake_case", "'"}

func float() float64 {
	switch r.Intn(6) {
	case 0:
		return math.Float64frombits(r.Uint64())
	case 1:
		return float64(r.Int63n(1<<53)) * []float64{1, -1}[r.Intn(2)]
	case 2:
		return math.Pow(10, float64(r.Intn(50)-25)) * []float64{1, -1, 1.5}[r.Intn(3)]
	case 3:
		return float64(r.Intn(100000)) / 1000
	case 4:
		return []float64{0, math.Copysign(0, -1), 1e20, 1e21, 1e-6, 1e-7, 9.999999e-7, 123456789012345680000, 5e-324, math.MaxFloat64}[r.Intn(10)]
	}
	return r.NormFloat64()
}

func value(depth int) any {
	switch n := r.Intn(8); {
	case n == 0:
		return nil
	case n == 1:
		return r.Intn(2) == 0
	case n < 4:
		f := float()
		if math.IsNaN(f) || math.IsInf(f, 0) {
			f = 1
		}
		return f
	case n < 6 || depth == 0:
		return join(pieces, 6)
	case n == 6:
		list := []any{}
		for i := r.Intn(5); i > 0; i-- {
			list = append(list, value(depth-1))
		}
		return list
	}
	m := map[string]any{}
	for i := r.Intn(5); i > 0; i-- {
		m[join(pieces[:20], 3)] = value(depth - 1)
	}
	return m
}

func main() {
	defer out.Flush()
	if len(os.Args) > 1 && os.Args[1] == "sql" {
		queries()
		return
	}
	allow := []json.Options{json.Deterministic(true), jsontext.AllowInvalidUTF8(true), jsontext.AllowDuplicateNames(true)}
	encode := func(kind, in string) {
		var v any
		if err := json.Unmarshal([]byte(in), &v, allow[1], allow[2]); err != nil {
			emit(kind, "", in, "", true)
			return
		}
		b, err := json.Marshal(v, allow...)
		emit(kind, "", in, string(b), err != nil)
	}
	for i := 0; i < 3000; i++ {
		b, _ := json.Marshal(value(3), allow...)
		encode("json", string(b))
		// damaged JSON: accepted or refused like Go
		if s := string(b); len(s) > 1 {
			at := r.Intn(len(s))
			encode("json", s[:at]+pick([]string{"", ",", "]", "}", "\"", "1", "-", ".", "e", " ", "\\u00", "\\ud800", "\\ud83d\\ude00", "nul", "/"})+s[at+r.Intn(2):])
		}
	}
	for _, s := range []string{"", " ", "01", "-", "-0", "1.", ".5", "1e5", "1E+2", "1e999", "[1,]", "{\"a\":1,}", "{\"a\":1,\"a\":2}", "\"\\u0000\"", "\"\t\"", "nulll", "NaN", "[[[]]]", "\ufeff1"} {
		encode("json", s)
	}

	layouts := []string{"2006-01-02 15:04:05.000Z", time.RFC3339, time.RFC3339Nano, time.RFC1123, time.RFC1123Z, time.RFC822, time.RFC822Z, time.RFC850, time.ANSIC, time.UnixDate, time.RubyDate, "2006-01-02", "2006-01-02T15:04:05", "2006-01-02 15:04:05", "2006-01-02 15:04", "2006-01-02 15:04:05 -0700", "2006-01-02 15:04:05.999999999 -0700 MST", "02 Jan 2006", time.Kitchen, time.Stamp, "2006-01-02 15:04:05Z07:00", "2006-01-02 15:04:05.000000Z", "01/02/2006"}
	for i := 0; i < 3000; i++ {
		t := time.Unix(r.Int63n(8e9)-3e9, r.Int63n(1e9)).In([]*time.Location{time.UTC, time.FixedZone("", 7200), time.FixedZone("", -12600)}[r.Intn(3)])
		s := t.Format(pick(layouts))
		if r.Intn(4) == 0 {
			at := r.Intn(len(s))
			s = s[:at] + pick([]string{"", "0", "9", " ", "-", "T", "Z", ":", "."}) + s[at+1:]
		}
		d, _ := types.ParseDateTime(s)
		emit("date", "", s, d.String(), false)
	}

	tags := []string{"<p>", "</p>", "<br>", "<br/>", "<b>", "</b>", "<i class=\"x>y\">", "</i>", "<div>", "</div>", "<ul>", "<li>", "</li>", "</ul>", "<h1>", "</h1>", "<img src=a>", "<script>var a = '<p>';</script>", "<style>p{}</style>", "<!-- c -->", "&amp;", "&lt;", "&nbsp;", "&#39;", "&#x1F600;", "&copy", "&bogus;", "&", "<", "Hello", " world ", "  ", "\n", "日本", "test", "<table><tr><td>", "</td></tr></table>", "<textarea>", "</textarea>", "<a href='x'>", "</a>", "<span>", "</span>", "<title>", "</title>", "<strong>", "</strong>"}
	for i := 0; i < 3000; i++ {
		in := join(tags, 14)
		max := fmt.Sprint(1 + r.Intn(40))
		arg := max + pick([]string{"", ",true", ",false"})
		got, err := picker.Pick(map[string]any{"a": in}, "a:excerpt("+arg+")")
		text := ""
		if err == nil {
			text = got.(map[string]any)["a"].(string)
		}
		emit("excerpt", arg, in, text, err != nil)
	}

	words := []string{"users", "news", "categories", "boxes", "children", "people", "statuses", "analyses", "wolves", "movies", "octopi", "data", "indices", "shoes", "buses", "Users", "glasses", "quizzes", "matrices", "heroes", "ss", "s", "", "oxen", "mice", "series", "days", "knives"}
	for i := 0; i < 1500; i++ {
		in := join(pieces, 7)
		emit("columnify", "", in, inflector.Columnify(in), false)
		emit("sentenize", "", in, inflector.Sentenize(in), false)
		emit("snakecase", "", in, inflector.Snakecase(in), false)
		emit("camelize", "", in, inflector.Camelize(in), false)
		emit("ucfirst", "", in, inflector.UcFirst(in), false)
		w := join(pieces[:2], 1) + pick(words)
		emit("singularize", "", w, inflector.Singularize(w), false)
	}

	for i := 0; i < 40; i++ {
		p := join(pieces[:24], 30)
		if len(p) > 72 {
			p = p[:72]
		}
		h, err := bcrypt.GenerateFromPassword([]byte(p), 4+i%3)
		if err == nil {
			emit("bcrypt", string(h), p, "yes", false)
			emit("bcrypt", string(h), p+"x", map[bool]string{true: "yes", false: "no"}[bcrypt.CompareHashAndPassword(h, []byte(p+"x")) == nil], false)
		}
	}
	key := "abcdefghijklmnopqrstuvwxyz012345"
	for i := 0; i < 100; i++ {
		msg := join(pieces, 9)
		enc, _ := security.Encrypt([]byte(msg), key)
		emit("decrypt", key, enc, msg, false)
		token, _ := security.NewJWT(map[string]any{"id": join(pieces[:20], 3), "n": r.Intn(1e6), "b": true}, key, time.Hour*24*3650)
		claims, err := security.ParseJWT(token, key)
		b, _ := json.Marshal(map[string]any(claims), allow...)
		emit("jwt", key, token, string(b), err != nil)
		emit("jwt", key+"x", token, "", true)
	}
	patterns()
	rules()
}

func patterns() {
	atoms := []string{"a", "b", "ab", "é", "日", ".", "\\d", "\\w", "\\s", "\\W", "\\D", "[a-c]", "[^a]", "[[:alpha:]]", "[\\d_-]", "\\pL", "\\p{Greek}", "\\PL", "\\b", "\\B", "^", "$", "\\A", "\\z", "(", "(", ")", ")", "(?:", "(?i)", "(?s)", "(?m)", "(?P<n>", "(?<m>", "|", "|", "*", "+", "?", "*?", "+?", "??", "{2}", "{1,3}", "{0,}", "{2,1}", "{1001}", "\\.", "\\x41", "\\x{1F600}", "\\Qa.b\\E", "\\", "[", "]", "[z-a]", "\\8", "(?=a)", "**", "\\C", "-", "K", "s", "ſ", "\\pN", "\\x{110000}", "\xff"}
	texts := []string{"a", "b", "ab", "aab", "c", "é", "日本", "α", "K", "ſ", "k", "S", "1", "42", "_", " ", "\n", ".", "a.b", "-", "A", "😀", "\xff", "\xe6\x97"}
	for n := 0; n < 12000; {
		p := join(atoms, 7)
		re, err := regexp.Compile(p)
		if err != nil {
			if n%3 == 0 {
				emit("regex_error", p, "", err.Error(), false)
				n++
			} else {
				n++
			}
			continue
		}
		for i := 0; i < 2; i++ {
			t := join(texts, 9)
			emit("regex", p, t, fmt.Sprint(re.FindAllStringSubmatchIndex(t, -1)), false)
			emit("regex_replace", p, t, re.ReplaceAllString(t, "<$0|${1}|$n>"), false)
			n++
		}
	}
}

func rules() {
	check := func(kind string, rule validation.Rule, in string) {
		if in != "" {
			emit(kind, "", in, map[bool]string{true: "yes", false: "no"}[rule.Validate(in) == nil], false)
		}
	}
	mails := []string{"a", "test", "first.last", "@", "@", "example", ".com", ".", "..", "-", "+tag", "_", "\"a b\"", " ", "é", "日本", ".co.uk", "[1.2.3.4]", "x-y", "1", "!#$%", ",", "(c)", "\\", ".c", "EXAMPLE.COM"}
	urls := []string{"http://", "https://", "ftp://", "//", "/", "example.com", "localhost", "127.0.0.1", "[::1]", ":80", ":99999", ":", "?a=b", "#x", "/path/a b", "%20", "%zz", "user:pw@", "@", "é.com", "a_b.com", "-a.com", ".", "..", "mailto:", "javascript:", "www.", "x", "10.0.0.256", "/日本", "&", "\\", " "}
	names := []string{"example", "com", ".", ".", "-", "a", "1", "_", "é", "xn--", "..", " ", ":80", "localhost", "127.0.0.1", "::1", "[::1]", "co", "A", "0", "/"}
	colors := []string{"#", "0", "f", "F", "g", "abc", "123", " "}
	jsons := []string{"{", "}", "[", "]", "\"a\"", ":", ",", "1", "null", " ", "tru", "true", "\xff"}
	for i := 0; i < 3000; i++ {
		check("email", is.EmailFormat, join(mails, 6))
		check("url", is.URL, join(urls, 6))
		check("domain", is.Domain, join(names, 6))
		check("host", is.Host, join(names, 6))
		check("color", is.HexColor, join(colors, 5))
		check("is_json", is.JSON, join(jsons, 6))
	}
}
