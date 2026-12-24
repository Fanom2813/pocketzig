// Random saves, updates and deletes of records and collections on copies of PocketBase's test data, with what the
// real PocketBase makes of them. save.zig replays the operations and compares.
// go run ./cmd_save <tests/data> <work dir> <seed> <worlds> <operations of a world> [<world> <times>] > answers.tsv
//
// Lines: "W <world>", then for each operation "O <operation>", "E <error or nothing>", "D <changed rows and schema>",
// "J <the saved model as the API writes it>". <work dir>/base is the data that every world starts from.
package main

import (
	"bufio"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"ganigeorgiev.com/pocketbase/pocketbase/core"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/filesystem"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/router"
	validation "ganigeorgiev.com/pocketbase/ozzo-validation/v4"
)

type M = map[string]any

var out *bufio.Writer

func toJSON(v any) string {
	b, err := json.Marshal(v, jsontext.AllowDuplicateNames(true), jsontext.AllowInvalidUTF8(true))
	if err != nil {
		panic(err)
	}
	return string(b)
}

func detJSON(v any) string {
	b, err := json.Marshal(v, json.Deterministic(true), jsontext.AllowInvalidUTF8(true))
	if err != nil {
		panic(err)
	}
	return string(b)
}

func copyData(from, to string) {
	os.RemoveAll(to)
	if err := os.MkdirAll(to, 0o755); err != nil {
		panic(err)
	}
	for _, name := range []string{"data.db", "auxiliary.db", "data.db-wal", "auxiliary.db-wal"} {
		src, err := os.Open(filepath.Join(from, name))
		if err != nil {
			continue
		}
		dst, err := os.Create(filepath.Join(to, name))
		if err != nil {
			panic(err)
		}
		if _, err := io.Copy(dst, src); err != nil {
			panic(err)
		}
		src.Close()
		dst.Close()
	}
}

func openApp(dir string) core.App {
	app := core.NewBaseApp(core.BaseAppConfig{DataDir: dir})
	if err := app.Bootstrap(); err != nil {
		panic(err)
	}
	return app
}

// ---------------------------------------------------------------------------
// The state of the database as lines.

func column(app core.App, sql string) []string {
	result := []string{}
	rows, err := app.DB().NewQuery(sql).Rows()
	if err != nil {
		// A broken view can not be read.
		return []string{"unreadable: " + sql}
	}
	defer rows.Close()
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			panic(err)
		}
		result = append(result, s)
	}
	return result
}

func state(app core.App) []string {
	lines := column(app, "SELECT 'S|'||type||'|'||name||'|'||tbl_name||'|'||sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type,name")
	for _, t := range column(app, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
		parts := []string{}
		for _, c := range column(app, "SELECT name FROM pragma_table_info('"+t+"') ORDER BY cid") {
			parts = append(parts, "quote(`"+c+"`)")
		}
		lines = append(lines, column(app, "SELECT 'R|"+t+"|'||"+strings.Join(parts, "||'|'||")+" FROM `"+t+"`")...)
	}
	return lines
}

func diff(before, after []string) []string {
	count := map[string]int{}
	for _, l := range before {
		count[l]--
	}
	for _, l := range after {
		count[l]++
	}
	result := []string{}
	for l, n := range count {
		for ; n > 0; n-- {
			result = append(result, "+"+l)
		}
		for ; n < 0; n++ {
			result = append(result, "-"+l)
		}
	}
	slices.Sort(result)
	return result
}

// ---------------------------------------------------------------------------
// Values.

type world struct {
	r     *rand.Rand
	app   core.App
	next  int
	given map[string]bool // the ids of the data that the world starts from
}

func pick[T any](w *world, list ...T) T  { return list[w.r.IntN(len(list))] }
func (w *world) chance(percent int) bool { return w.r.IntN(100) < percent }

func (w *world) newId() string {
	w.next++
	return fmt.Sprintf("r%014d", w.next)
}

func (w *world) anyValue() any {
	return pick[any](w, nil, "", "a", "  b  ", "héllo wörld", "123", "-4.5", "true", "false", "0", "1", 0.0, 1.0, -1.0,
		2.5, 1e20, true, false, []any{}, []any{"a"}, []any{"a", "a", "b"}, []any{1.0, nil}, M{}, M{"a": 1.0},
		"null", "[1,2]", `{"x":1}`, "\"q\"", "<b>&</b>", "line\nbreak", strings.Repeat("z", 40))
}

func (w *world) ids(collectionId string) []string {
	c, err := w.app.FindCachedCollectionByNameOrId(collectionId)
	if err != nil {
		return nil
	}
	// Only ids that save.zig has too: not those that Go has just made up.
	return slices.DeleteFunc(column(w.app, "SELECT [[id]] FROM {{"+c.Name+"}} ORDER BY [[id]] LIMIT 50"), func(id string) bool {
		return !w.given[id] && !strings.HasPrefix(id, "r0000")
	})
}

func (w *world) relationValue(f *core.RelationField) any {
	ids := w.ids(f.CollectionId)
	one := func() string {
		if len(ids) == 0 || w.chance(12) {
			return pick(w, "missing00000000", "x", "")
		}
		return ids[w.r.IntN(len(ids))]
	}
	if !f.IsMultiple() && w.chance(80) {
		return one()
	}
	list := []any{}
	for range w.r.IntN(4) {
		list = append(list, one())
	}
	if w.chance(15) && len(list) > 0 {
		list = append(list, list[0])
	}
	return list
}

func (w *world) fileValue() any {
	if w.chance(60) {
		return M{"$file": pick(w, "a.txt", "My File.PNG", "x.tar.gz", "no_ext", "ü n.jpg"), "c": pick(w, "hello", "\x89PNG\r\n\x1a\n0000", "<html></html>", strings.Repeat("0123456789", 30))}
	}
	return pick[any](w, "", nil, "unknown.txt", []any{}, []any{"nope.png"}, 5.0)
}

func (w *world) value(field core.Field) any {
	if w.chance(12) {
		if field.Type() == "password" {
			return pick[any](w, "", nil, "a", "  ", 123.0, strings.Repeat("p", 80))
		}
		return w.anyValue()
	}
	switch f := field.(type) {
	case *core.TextField:
		if f.PrimaryKey {
			return pick[any](w, w.newId(), w.newId(), "short", "UPPERCASE000001", "has space 00001", "")
		}
		return pick(w, "abc", "dup", "dup2", "Dup", "test@example.com", "x", strings.Repeat("m", 12), "  trim  ", "ABC-1", "0001", "new_value")
	case *core.EditorField:
		return pick(w, "<p>a</p>", "plain", "<a href=\"/x\">l</a>", "", strings.Repeat("e", 100))
	case *core.NumberField:
		return pick[any](w, 0.0, 1.0, 5.0, -3.0, 10.0, 11.0, 2.5, 100.0, 9007199254740993.0, 1e300, "7", "1.5")
	case *core.BoolField:
		return pick[any](w, true, false, true, "true", 1.0, 0.0)
	case *core.EmailField:
		return pick(w, "a@example.com", "b@test.com", "test@example.com", "user@sub.domain.org", "bad", "a@b", "UP@EXAMPLE.COM", "")
	case *core.URLField:
		return pick(w, "https://example.com", "http://test.com/a?b=1#c", "ftp://x.y", "example.com", "bad url", "http://localhost:8090", "")
	case *core.DateField, *core.AutodateField:
		return pick[any](w, "2020-01-02 03:04:05.678Z", "2030-12-31", "2030-12-31T10:00:00+02:00", "bad", "", 1700000000.0, "1999-01-01 00:00:00.000Z", "2020-06-15 12:00:00Z")
	case *core.SelectField:
		list := []any{}
		values := append(append([]string{}, f.Values...), "zzz")
		for range w.r.IntN(4) {
			v := values[w.r.IntN(len(values))]
			if v == "zzz" && !w.chance(20) {
				v = values[0]
			}
			list = append(list, v)
		}
		if !f.IsMultiple() && len(list) > 0 && w.chance(80) {
			return list[0]
		}
		return list
	case *core.FileField:
		if f.IsMultiple() && w.chance(50) {
			return []any{w.fileValue(), w.fileValue()}
		}
		return w.fileValue()
	case *core.RelationField:
		return w.relationValue(f)
	case *core.JSONField:
		return pick[any](w, nil, "", "a", "123", "true", "[1]", `{"a":1}`, 1.5, []any{1.0, "a"}, M{"b": M{"c": nil}}, "{bad", strings.Repeat("j", 60), "null", "NaN", " 5 ")
	case *core.PasswordField:
		return pick[any](w, "1234567890", "password123", "1234567890", "short", "")
	case *core.GeoPointField:
		return pick[any](w, M{"lon": 1.5, "lat": 2.0}, M{"lon": 200.0, "lat": 0.0}, M{"lon": 0.0, "lat": -91.0}, M{}, `{"lon":10,"lat":20}`, "", nil, M{"lon": "3", "lat": "4"}, M{"lat": 5.0}, "bad", []any{1.0, 2.0})
	}
	return w.anyValue()
}

// ---------------------------------------------------------------------------
// Record operations.

func (w *world) recordData(c *core.Collection, create bool) []any {
	data := []any{}
	for _, f := range c.Fields {
		name := f.GetName()
		isId := name == "id"
		percent := 30
		if create {
			percent = 65
			if c.IsAuth() && (name == "password" || name == "email") {
				percent = 95
			}
		}
		if isId {
			if create {
				switch {
				case w.chance(82):
					data = append(data, []any{"id", w.newId()})
				case w.chance(40):
					if ids := w.ids(c.Id); len(ids) > 0 {
						data = append(data, []any{"id", pick(w, ids...)})
					}
				case w.chance(50):
					data = append(data, []any{"id", w.value(f)})
				}
			} else if w.chance(3) {
				data = append(data, []any{"id", w.newId()})
			}
			continue
		}
		if name == "tokenKey" && !w.chance(5) {
			continue
		}
		if !w.chance(percent) {
			continue
		}
		key := name
		if w.chance(35) {
			switch f.Type() {
			case "select", "relation", "file":
				key = pick(w, "+"+name, name+"+", name+"-")
			case "number":
				key = pick(w, name+"+", name+"-")
			case "text":
				if w.chance(20) {
					key = name + ":autogenerate"
				}
			}
		}
		v := w.value(f)
		if key == name+":autogenerate" {
			v = pick[any](w, "", "pre_", "x")
		}
		if key == name+"-" && f.Type() == "file" && w.chance(70) {
			v = "300_WlbFWSGmW9.png"
		}
		data = append(data, []any{key, v})
	}
	if w.chance(5) {
		data = append(data, []any{"unknownField", "x"})
	}
	return data
}

func goValue(v any) any {
	switch x := v.(type) {
	case M:
		if name, ok := x["$file"].(string); ok {
			f, err := filesystem.NewFileFromBytes([]byte(x["c"].(string)), name)
			if err != nil {
				panic(err)
			}
			return f
		}
	case []any:
		hasFile := false
		items := make([]any, len(x))
		for i, item := range x {
			items[i] = goValue(item)
			_, isFile := items[i].(*filesystem.File)
			hasFile = hasFile || isFile
		}
		if hasFile {
			return items
		}
	}
	return v
}

func (w *world) collectionNames(filter func(*core.Collection) bool) []string {
	all, err := w.app.FindAllCollections()
	if err != nil {
		panic(err)
	}
	result := []string{}
	for _, c := range all {
		if filter(c) {
			result = append(result, c.Name)
		}
	}
	slices.Sort(result)
	return result
}

func (w *world) recordCollection() string {
	names := w.collectionNames(func(c *core.Collection) bool { return !c.IsView() })
	for range 3 {
		n := pick(w, "kit", "kit", "kit", "kit", "tgt", "users", "demo1", "demo3", "demo4", "demo4", "demo5", "clients", "_superusers", "demo2")
		if slices.Contains(names, n) {
			return n
		}
	}
	return pick(w, names...)
}

func (w *world) recordOp() M {
	name := w.recordCollection()
	if w.chance(2) {
		name = "view1"
	}
	c, err := w.app.FindCachedCollectionByNameOrId(name)
	if err != nil {
		return nil
	}
	ids := w.ids(c.Id)
	roll := w.r.IntN(100)
	switch {
	case roll < 50 || len(ids) == 0:
		return M{"op": "create", "c": name, "data": w.recordData(c, true)}
	case roll < 78:
		return M{"op": "update", "c": name, "id": pick(w, ids...), "data": w.recordData(c, false)}
	default:
		return M{"op": "delete", "c": name, "id": pick(w, ids...)}
	}
}

// ---------------------------------------------------------------------------
// Collection operations.

var fieldTypes = []string{"text", "editor", "number", "bool", "email", "url", "date", "autodate", "select", "file", "relation", "json", "password", "geoPoint"}

func (w *world) fieldDef(kind, name string, odd bool) M {
	f := M{"name": name, "type": kind}
	if w.chance(15) {
		f["required"] = true
	}
	if w.chance(8) {
		f["presentable"] = true
	}
	if w.chance(8) {
		f["hidden"] = true
	}
	switch kind {
	case "text":
		if w.chance(20) {
			f["min"] = pick(w, 1, 3)
		}
		if w.chance(20) {
			f["max"] = pick(w, 5, 20)
		}
		if w.chance(15) {
			f["pattern"] = pick(w, `^[a-z]+$`, `^\w+$`, `\d+`)
		}
		if w.chance(8) {
			f["autogeneratePattern"] = pick(w, "[a-z0-9]{8}", "pre_[0-9]{5}")
			// Whether a random value fits another pattern is chance.
			delete(f, "pattern")
		}
	case "editor":
		if w.chance(20) {
			f["maxSize"] = pick(w, 10, 1000)
		}
		if w.chance(20) {
			f["convertURLs"] = true
		}
	case "number":
		if w.chance(20) {
			f["min"] = pick(w, 0.0, 1.5, -2.0)
		}
		if w.chance(20) {
			f["max"] = pick(w, 5.0, 100.0)
		}
		if w.chance(20) {
			f["onlyInt"] = true
		}
	case "email", "url":
		if w.chance(20) {
			f[pick(w, "onlyDomains", "exceptDomains")] = []any{"example.com"}
		}
	case "date":
		if w.chance(20) {
			f["min"] = pick(w, "2000-01-01 00:00:00.000Z", "2025-01-01 00:00:00.000Z")
		}
		if w.chance(20) {
			f["max"] = "2029-01-01 00:00:00.000Z"
		}
	case "autodate":
		f["onCreate"] = w.chance(70)
		f["onUpdate"] = w.chance(50)
		delete(f, "required")
	case "select":
		f["values"] = []any{"a", "b", "c", "d"}
		f["maxSelect"] = pick(w, 0, 1, 1, 3, 4)
	case "file":
		f["maxSelect"] = pick(w, 0, 1, 1, 3)
		if w.chance(20) {
			f["maxSize"] = pick(w, 10, 1000)
		}
		if w.chance(20) {
			f["mimeTypes"] = []any{"text/plain; charset=utf-8", "image/png"}
		}
		if w.chance(15) {
			f["thumbs"] = []any{"100x100"}
		}
		if w.chance(10) {
			f["protected"] = true
		}
	case "relation":
		target, err := w.app.FindCachedCollectionByNameOrId(pick(w, "tgt", "tgt", "demo2", "users"))
		if err == nil {
			f["collectionId"] = target.Id
		}
		f["maxSelect"] = pick(w, 0, 1, 1, 3)
		if w.chance(30) {
			f["cascadeDelete"] = true
		}
		if w.chance(15) {
			f["minSelect"] = pick(w, 1, 2)
		}
	case "json":
		if w.chance(20) {
			f["maxSize"] = pick(w, 10, 1000)
		}
	case "password":
		f["cost"] = pick(w, 4, 4, 5)
		if w.chance(20) {
			f["min"] = 3
		}
		if w.chance(20) {
			f["max"] = 20
		}
		if w.chance(10) {
			f["pattern"] = `^\w+$`
		}
	}
	if odd {
		key, v := pick(w, "name", "id", "maxSelect", "min", "max", "values", "collectionId", "pattern", "maxSize", "cost", "onlyDomains", "exceptDomains", "minSelect", "mimeTypes", "thumbs", "help", "onCreate", "system", "autogeneratePattern", "primaryKey", "type"), any(nil)
		switch key {
		case "name":
			v = pick(w, "", "id", "_via_x", "a-b", "null", "true", "expand", "collectionId", "_rowid_", "oldPassword", strings.Repeat("n", 101), "Name", "title", "passwordConfirm", "created")
		case "id":
			v = pick(w, "", "dupid", "a b", strings.Repeat("i", 101), "id")
		case "maxSelect", "min", "max", "minSelect", "maxSize", "cost":
			v = pick[any](w, -1, 0, 1, 3, 100, 2147483647, 9007199254740992.0, 1.5)
		case "values":
			v = pick[any](w, []any{}, []any{"a", "a"}, []any{""}, nil)
		case "collectionId":
			v = pick(w, "", "missing", "view1", "v9gwnfh02gjq1q0")
		case "pattern", "autogeneratePattern":
			v = pick(w, "(", "[a-z", `^[a-z]{3}$`, `\d{2}`)
		case "onlyDomains", "exceptDomains":
			v = pick[any](w, []any{"bad domain"}, []any{"a.com"}, []any{""})
		case "mimeTypes", "thumbs":
			v = pick[any](w, []any{"bad"}, []any{"0x0"}, []any{"10x10t"}, []any{""})
		case "help":
			v = pick(w, "", "h", strings.Repeat("h", 301))
		case "onCreate", "system", "primaryKey":
			v = w.chance(50)
		case "type":
			v = pick(w, "text", "number", "nope", "")
		}
		f[key] = v
	}
	return f
}

var fieldNames = []string{"f_text", "f_editor", "f_number", "f_bool", "f_email", "f_url", "f_date", "f_autodate", "f_select", "f_file", "f_relation", "f_json", "f_password", "f_geoPoint"}

func (w *world) rule(c []any) any {
	names := []string{"id", "title", "missing"}
	for _, f := range c {
		if m, ok := f.(M); ok {
			if n, ok := m["name"].(string); ok && n != "" {
				names = append(names, n)
			}
		}
	}
	n := pick(w, names...)
	return pick[any](w, nil, nil, "", "id != ''", "@request.auth.id != ''", n+" = 'a'", n+" != ''", n+" > 1", n+":length > 1", n+":lower = 'a'", n+":each ~ 'a'", "@request.body."+n+" != ''",
		"@request.body."+n+":isset = false", "@collection.tgt.id ?= id", "@request.method = 'GET' && "+n+" ?= @request.query.q", "bad =", "nope.id = 1", n+".id = ''", "1=1", "   ", "@now > created", "created > '2020-01-01'", "geoDistance(1, 2, "+n+".lon, "+n+".lat) < 5", "strftime('%Y', "+n+") = '2020'")
}

func (w *world) index(collection string, fields []any) string {
	names := []string{"id"}
	for _, f := range fields {
		if m, ok := f.(M); ok {
			if n, ok := m["name"].(string); ok && n != "" {
				names = append(names, n)
			}
		}
	}
	n, m := pick(w, names...), pick(w, names...)
	u := pick(w, "", "UNIQUE ", "UNIQUE ")
	idx := pick(w, "idx_"+n+"_"+collection, "idx_"+n+"_"+collection, "idx_dup", "IDX_DUP", "idx_tgt_title")
	return pick(w,
		"CREATE "+u+"INDEX "+idx+" ON "+collection+" ("+n+")",
		"CREATE "+u+"INDEX `"+idx+"` ON `"+collection+"` (`"+n+"`, `"+m+"` DESC)",
		"CREATE "+u+"INDEX "+idx+" ON other_table ("+n+" COLLATE NOCASE) WHERE "+n+" != ''",
		"create "+strings.ToLower(u)+"index if not exists "+idx+" on "+collection+"("+n+")",
		"CREATE INDEX "+idx+" ON "+collection+" (missing_column)",
		"CREATE INDEX ON "+collection+" ("+n+")",
		"bad index",
		"CREATE "+u+"INDEX "+idx+" ON "+collection+" (lower("+n+"))",
	)
}

func (w *world) collectionName() string {
	return pick(w, "new1", "new2", "new3", "New1", "tgt", "kit", "users", "_via_", "bad name", "", "demo1", "_collections", "_logs", "sqlite_master", "view1", "wsmn24bux7wo113", "_pb_users_auth_")
}

func (w *world) authOptions(c M) {
	key := pick(w, "authRule", "manageRule", "mfa", "otp", "passwordAuth", "oauth2", "authToken", "passwordResetToken", "fileToken", "verificationToken", "emailChangeToken", "authAlert", "verificationTemplate", "otpTemplate")
	var v any
	switch key {
	case "authRule", "manageRule":
		v = pick[any](w, nil, "", "verified = true", "bad =", "id != ''", "email != '' && missing = 1")
	case "mfa":
		v = M{"enabled": w.chance(70), "duration": pick(w, 0, 5, 1800, 100000), "rule": pick(w, "", "bad =", "verified = true")}
	case "otp":
		v = M{"enabled": w.chance(70), "duration": pick(w, 0, 5, 180, 100000), "length": pick(w, 0, 3, 8)}
	case "passwordAuth":
		v = M{"enabled": w.chance(70), "identityFields": pick[any](w, []any{}, []any{"email"}, []any{"username"}, []any{"email", "email"}, []any{"missing"}, []any{"name"}, nil)}
	case "oauth2":
		v = M{"enabled": w.chance(70), "providers": pick[any](w, []any{}, []any{M{"name": "google", "clientId": "a", "clientSecret": "b"}},
			[]any{M{"name": "nope", "clientId": "a", "clientSecret": "b"}}, []any{M{"name": "google"}}, []any{M{"name": "google", "clientId": "a", "clientSecret": "b"}, M{"name": "google", "clientId": "a", "clientSecret": "b"}},
			[]any{M{"name": "oidc", "clientId": "a", "clientSecret": "b", "authURL": "bad", "tokenURL": "https://x.com", "userInfoURL": "https://x.com"}}),
			"mappedFields": M{"name": pick(w, "", "name", "missing", "id"), "avatarURL": pick(w, "", "avatar", "email"), "username": pick(w, "", "username", "password")}}
	case "authAlert":
		v = M{"enabled": w.chance(50), "emailTemplate": M{"subject": pick(w, "", "s"), "body": pick(w, "", "b")}}
	case "verificationTemplate":
		v = M{"subject": pick(w, "", "s"), "body": pick(w, "", "b {APP_URL}")}
	case "otpTemplate":
		v = M{"subject": pick(w, "", "s"), "body": pick(w, "", "b")}
	default:
		v = M{"duration": pick(w, 0, 5, 1800, 100000000), "secret": pick(w, "", "short", strings.Repeat("s", 40))}
	}
	c[key] = v
}

func (w *world) newCollection(name string) M {
	kind := pick(w, "base", "base", "base", "auth", "")
	if w.chance(3) {
		kind = pick(w, "nope", "Base")
	}
	fields := []any{}
	for i := range w.r.IntN(4) {
		t := pick(w, fieldTypes...)
		fields = append(fields, w.fieldDef(t, "c"+strconv.Itoa(i)+"_"+t, w.chance(12)))
	}
	c := M{"name": name, "type": kind, "fields": fields}
	if w.chance(8) {
		c["id"] = pick(w, "myid123", "a b", "wsmn24bux7wo113", strings.Repeat("c", 101))
	}
	if w.chance(8) {
		c["system"] = true
	}
	for _, r := range []string{"listRule", "viewRule", "createRule", "updateRule", "deleteRule"} {
		if w.chance(25) {
			c[r] = w.rule(fields)
		}
	}
	if w.chance(35) {
		indexes := []any{}
		for range 1 + w.r.IntN(2) {
			indexes = append(indexes, w.index(name, fields))
		}
		c["indexes"] = indexes
	}
	if kind == "auth" && w.chance(60) {
		w.authOptions(c)
	}
	return c
}

func (w *world) viewQuery() string {
	return pick(w,
		"select id, f_text from kit",
		"select id from kit",
		"select * from kit",
		"select k.id, t.title, k.f_number as n, count(t.id) as total from kit k left join tgt t on t.id = k.f_relation group by k.id",
		"select id, title as name, cast(title as int) as num, (title || 'x') as combined from tgt",
		"select (ROW_NUMBER() OVER()) as id, title from tgt",
		"select id as id, max(title) from tgt",
		"select title from tgt",
		"select id, missing from tgt",
		"select id from tgt; delete from tgt",
		"select id from",
		"delete from tgt",
		"select id, id from tgt",
		"with a as (select id, title from tgt) select * from a",
		"select id, title from tgt union select id, title from demo2",
		"select id, email, verified from users",
		"select 1 as id",
		"select '' as id, title from tgt",
		"select id, rel_one, rel_many, json, point, file_one, datetime from demo1",
		"select tgt.id, demo2.title as t2 from tgt, demo2",
	)
}

func asMap(c *core.Collection) M {
	m := M{}
	if err := json.Unmarshal([]byte(toJSON(c)), &m); err != nil {
		panic(err)
	}
	return m
}

func (w *world) mutate(c M) {
	fields, _ := c["fields"].([]any)
	name, _ := c["name"].(string)
	for range 1 + w.r.IntN(2) {
		switch w.r.IntN(14) {
		case 0:
			t := pick(w, fieldTypes...)
			def := w.fieldDef(t, pick(w, "add_"+t, "f_text", "added", "title"), w.chance(15))
			fields = append(fields, def)
		case 1:
			if len(fields) > 0 {
				i := w.r.IntN(len(fields))
				fields = slices.Delete(fields, i, i+1)
			}
		case 2:
			if len(fields) > 0 {
				f := fields[w.r.IntN(len(fields))].(M)
				f["name"] = pick(w, "renamed", "renamed2", "f_text", "f_number", "title", "id", fmt.Sprint(f["name"], "2"), strings.ToUpper(fmt.Sprint(f["name"])))
			}
		case 3: // retype
			if len(fields) > 0 {
				f := fields[w.r.IntN(len(fields))].(M)
				f["type"] = pick(w, fieldTypes...)
				if w.chance(50) {
					delete(f, "id")
				}
			}
		case 4: // single <-> multiple
			for _, raw := range fields {
				f := raw.(M)
				if t := f["type"]; (t == "select" || t == "file" || t == "relation") && w.chance(60) {
					if n, _ := f["maxSelect"].(float64); n > 1 {
						f["maxSelect"] = pick(w, 0, 1)
					} else {
						f["maxSelect"] = 3
					}
				}
			}
		case 5: // options
			if len(fields) > 0 {
				i := w.r.IntN(len(fields))
				old := fields[i].(M)
				t, _ := old["type"].(string)
				n, _ := old["name"].(string)
				def := w.fieldDef(t, n, w.chance(40))
				for k, v := range def {
					if k != "collectionId" || w.chance(20) {
						old[k] = v
					}
				}
			}
		case 6:
			c["name"] = w.collectionName()
		case 7:
			indexes, _ := c["indexes"].([]any)
			switch w.r.IntN(3) {
			case 0:
				indexes = append(indexes, w.index(name, fields))
			case 1:
				if len(indexes) > 0 {
					i := w.r.IntN(len(indexes))
					indexes = slices.Delete(indexes, i, i+1)
				}
			default:
				indexes = []any{w.index(name, fields)}
			}
			c["indexes"] = indexes
		case 8, 9:
			c[pick(w, "listRule", "viewRule", "createRule", "updateRule", "deleteRule")] = w.rule(fields)
		case 10:
			if c["type"] == "auth" {
				w.authOptions(c)
			} else {
				c[pick(w, "system", "type", "id")] = pick[any](w, true, "auth", "base", "view", "other", "")
			}
		case 11: // a swap of two names
			if len(fields) > 2 {
				a, b := fields[w.r.IntN(len(fields))].(M), fields[w.r.IntN(len(fields))].(M)
				a["name"], b["name"] = b["name"], a["name"]
			}
		case 12:
			slices.Reverse(fields)
		default:
			if c["type"] == "view" {
				c["viewQuery"] = w.viewQuery()
			} else if c["type"] == "auth" {
				w.authOptions(c)
			} else {
				fields = append(fields, w.fieldDef(pick(w, fieldTypes...), "extra", false))
			}
		}
	}
	c["fields"] = fields
}

func (w *world) editable() string {
	names := w.collectionNames(func(c *core.Collection) bool { return true })
	for range 4 {
		n := pick(w, "kit", "kit", "tgt", "new1", "new2", "new3", "renamed", "users", "demo1", "demo4", "view1", "clients", "_superusers", "demo2", "view_new")
		if slices.Contains(names, n) {
			return n
		}
	}
	return pick(w, names...)
}

func (w *world) collectionOp() M {
	roll := w.r.IntN(100)
	switch {
	case roll < 22:
		if w.chance(30) {
			c := M{"name": pick(w, "view_new", "view_new2", w.collectionName()), "type": "view", "viewQuery": w.viewQuery()}
			if w.chance(20) {
				c["listRule"] = w.rule(nil)
			}
			if w.chance(8) {
				c["createRule"] = ""
			}
			if w.chance(8) {
				c["indexes"] = []any{"create index a on view_new (id)"}
			}
			return M{"op": "ccreate", "json": c}
		}
		return M{"op": "ccreate", "json": w.newCollection(w.collectionName())}
	case roll < 72:
		name := w.editable()
		c, err := w.app.FindCollectionByNameOrId(name)
		if err != nil {
			return nil
		}
		m := asMap(c)
		w.mutate(m)
		return M{"op": "cupdate", "name": name, "json": m}
	case roll < 82:
		return M{"op": "cdelete", "name": w.editable()}
	case roll < 85:
		return M{"op": "truncate", "name": w.editable()}
	default:
		all, err := w.app.FindAllCollections()
		if err != nil {
			panic(err)
		}
		deleteMissing := w.chance(25)
		items := []any{}
		for _, c := range all {
			keep := deleteMissing && w.chance(93)
			change := w.chance(12)
			if !keep && !change {
				continue
			}
			m := asMap(c)
			if change {
				w.mutate(m)
				if w.chance(30) { // only a part of it
					m = M{"id": m["id"], "name": m["name"], "fields": m["fields"]}
					if w.chance(30) {
						delete(m, "id")
					}
					if w.chance(20) {
						m["fields"] = nil
					}
				}
			}
			items = append(items, m)
		}
		if w.chance(60) {
			items = append(items, w.newCollection(pick(w, "imp1", "imp2", "new1", "users")))
		}
		return M{"op": "import", "items": items, "deleteMissing": deleteMissing}
	}
}

// ---------------------------------------------------------------------------

func errorText(err error) string {
	if err == nil {
		return ""
	}
	var v validation.Errors
	if errors.As(err, &v) {
		return detJSON(M{"v": router.NewBadRequestError("", err).Data})
	}
	return detJSON(M{"m": err.Error()})
}

func recordJSON(r *core.Record) string {
	r.IgnoreEmailVisibility(true)
	for _, f := range r.Collection().Fields {
		r.Unhide(f.GetName())
	}
	return toJSON(r)
}

// execute runs one operation as the API handlers do and gives its error and the saved model.
func execute(app core.App, raw string) (model string, err error) {
	defer func() {
		if p := recover(); p != nil {
			err = fmt.Errorf("panic: %v", p)
		}
	}()
	op := M{}
	if e := json.Unmarshal([]byte(raw), &op); e != nil {
		panic(e)
	}
	name, _ := op["c"].(string)
	switch op["op"] {
	case "create", "update":
		c, err := app.FindCachedCollectionByNameOrId(name)
		if err != nil {
			return "", err
		}
		var record *core.Record
		if op["op"] == "create" {
			record = core.NewRecord(c)
		} else if record, err = app.FindRecordById(c, op["id"].(string)); err != nil {
			return "", err
		}
		for _, pair := range op["data"].([]any) {
			p := pair.([]any)
			record.Set(p[0].(string), goValue(p[1]))
		}
		if err := app.Save(record); err != nil {
			return "", err
		}
		return recordJSON(record), nil
	case "delete":
		record, err := app.FindRecordById(name, op["id"].(string))
		if err != nil {
			return "", err
		}
		return "", app.Delete(record)
	case "ccreate", "cupdate":
		body := toJSON(op["json"])
		// The bytes that save.zig reads.
		var rawOp struct {
			Json jsontext.Value `json:"json"`
		}
		if e := json.Unmarshal([]byte(raw), &rawOp); e != nil {
			panic(e)
		}
		body = string(rawOp.Json)
		c := &core.Collection{}
		if op["op"] == "cupdate" {
			if c, err = app.FindCollectionByNameOrId(op["name"].(string)); err != nil {
				return "", err
			}
		}
		if err := json.Unmarshal([]byte(body), c); err != nil {
			return "", errors.New("unmarshal: " + err.Error())
		}
		if err := app.Save(c); err != nil {
			return "", err
		}
		saved, err := app.FindCachedCollectionByNameOrId(c.Id)
		if err != nil {
			return "", err
		}
		return toJSON(saved), nil
	case "cdelete":
		c, err := app.FindCollectionByNameOrId(op["name"].(string))
		if err != nil {
			return "", err
		}
		return "", app.Delete(c)
	case "truncate":
		c, err := app.FindCollectionByNameOrId(op["name"].(string))
		if err != nil {
			return "", err
		}
		return "", app.TruncateCollection(c)
	case "import":
		var rawOp struct {
			Items jsontext.Value `json:"items"`
		}
		if e := json.Unmarshal([]byte(raw), &rawOp); e != nil {
			panic(e)
		}
		dm, _ := op["deleteMissing"].(bool)
		return "", app.ImportCollectionsByMarshaledJSON([]byte(rawOp.Items), dm)
	}
	panic("unknown operation")
}

func (w *world) setup(step int) M {
	switch step {
	case 0:
		return M{"op": "ccreate", "json": M{"name": "tgt", "type": "base", "fields": []any{
			M{"name": "title", "type": "text"}, M{"name": "num", "type": "number"}}}}
	case 1:
		fields := []any{}
		for i, t := range fieldTypes {
			f := w.fieldDef(t, fieldNames[i], false)
			delete(f, "required")
			delete(f, "minSelect")
			if w.chance(8) && t != "autodate" {
				f["required"] = true
			}
			fields = append(fields, f)
		}
		c := M{"name": "kit", "type": pick(w, "base", "base", "auth"), "fields": fields}
		if w.chance(70) {
			c["indexes"] = []any{"CREATE UNIQUE INDEX idx_kit_u ON kit (f_text) WHERE f_text != ''"}
		}
		return M{"op": "ccreate", "json": c}
	case 2, 3, 4:
		return M{"op": "create", "c": "tgt", "data": []any{[]any{"id", w.newId()}, []any{"title", "t" + strconv.Itoa(step)}}}
	}
	return nil
}

func main() {
	source, work := os.Args[1], os.Args[2]
	seed, _ := strconv.ParseUint(os.Args[3], 10, 64)
	worlds, _ := strconv.Atoi(os.Args[4])
	steps, _ := strconv.Atoi(os.Args[5])
	out = bufio.NewWriter(os.Stdout)
	defer out.Flush()

	base := filepath.Join(work, "base")
	copyData(source, base)
	app := openApp(base) // runs the system migrations once
	if err := app.ResetBootstrapState(); err != nil {
		panic(err)
	}

	// One world, several times, to find differences that come and go.
	only, times := -1, 1
	if len(os.Args) > 7 {
		only, _ = strconv.Atoi(os.Args[6])
		times, _ = strconv.Atoi(os.Args[7])
	}
	for i := range worlds * times {
		n := i % worlds
		if only >= 0 {
			if i >= times {
				break
			}
			n = only
		}
		dir := filepath.Join(work, "go")
		copyData(base, dir)
		app := openApp(dir)
		w := &world{r: rand.New(rand.NewPCG(seed, uint64(n))), app: app, given: map[string]bool{}}
		for _, t := range column(app, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'") {
			for _, id := range column(app, "SELECT `id` FROM `"+t+"`") {
				w.given[id] = true
			}
		}
		fmt.Fprintf(out, "W\t%d\n", n)
		before := state(app)
		for step := range steps {
			op := w.setup(step)
			if op == nil {
				if w.chance(58) {
					op = w.recordOp()
				} else {
					op = w.collectionOp()
				}
			}
			if op == nil {
				continue
			}
			raw := detJSON(op)
			model, err := execute(app, raw)
			after := state(app)
			fmt.Fprintf(out, "O\t%s\nE\t%s\nD\t%s\nJ\t%s\n", raw, errorText(err), toJSON(diff(before, after)), model)
			before = after
		}
		if err := app.ResetBootstrapState(); err != nil {
			panic(err)
		}
		os.RemoveAll(dir)
	}
}
