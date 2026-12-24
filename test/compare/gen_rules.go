// Seeded rules, filters, sorts and expands over PocketBase's test data with two more collections, with the answers of
// the real PocketBase. The data directory is changed: PocketZig reads it afterwards.
// go run ./cmd_rules <copy of tests/data> <seed> <number of list cases> > rules.jsonl
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"

	"ganigeorgiev.com/pocketbase/dbx"

	"ganigeorgiev.com/pocketbase/pocketbase/core"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/search"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/types"
)

var rnd *rand.Rand
var app core.App
var collections []*core.Collection
var pool = map[string][]any{} // "collection.field" -> stored values

func pick[T any](list []T) T  { return list[rnd.IntN(len(list))] }
func chance(percent int) bool { return rnd.IntN(100) < percent }
func must(err error) {
	if err != nil {
		panic(err)
	}
}

func byName(name string) *core.Collection {
	for _, c := range collections {
		if c.Name == name || c.Id == name {
			return c
		}
	}
	return nil
}

// --- data ---------------------------------------------------------------------------------------------------------

var words = []string{"", "test", "Test", "TEST", "abc", "a_b", "100%", "lorem ipsum", "test1", "test2", "é É", "Zürich", "a'b", `a"b`, `back\slash`, " padded ", "0", "1", "true", "null", "[1]"}
var dates = []string{"", "2022-10-01 12:00:00.000Z", "2023-01-04 20:11:20.732Z", "2024-02-29 23:59:59.999Z", "2000-01-01 00:00:00.000Z", "2031-07-15 06:30:00.000Z"}
var userIds = []string{"4q1xlclmfloku33", "oap640cot4yru2s", "bgs820n361vj1qd"}

func subset(list []string, max int) []string {
	result := []string{}
	for _, v := range list {
		if len(result) < max && chance(30) {
			result = append(result, v)
		}
	}
	rnd.Shuffle(len(result), func(i, j int) { result[i], result[j] = result[j], result[i] })
	return result
}

func setup() {
	demo1, err := app.FindCollectionByNameOrId("demo1")
	must(err)
	users, err := app.FindCollectionByNameOrId("users")
	must(err)

	all := core.NewBaseCollection("zz_all", "zzall0000000001")
	all.Fields.Add(
		&core.TextField{Name: "text"}, &core.NumberField{Name: "number"}, &core.BoolField{Name: "bool"},
		&core.EmailField{Name: "email"}, &core.URLField{Name: "url"}, &core.DateField{Name: "date"}, &core.EditorField{Name: "editor"},
		&core.SelectField{Name: "one", Values: []string{"a", "b", "c"}, MaxSelect: 1},
		&core.SelectField{Name: "many", Values: []string{"a", "b", "c"}, MaxSelect: 3},
		&core.JSONField{Name: "json"}, &core.GeoPointField{Name: "point"}, &core.TextField{Name: "secret", Hidden: true},
		&core.RelationField{Name: "owner", CollectionId: users.Id, MaxSelect: 1},
		&core.RelationField{Name: "demos", CollectionId: demo1.Id, MaxSelect: 5},
		&core.AutodateField{Name: "created", OnCreate: true},
	)
	all.ListRule = types.Pointer("@request.auth.id != '' || number >= 0")
	all.ViewRule = types.Pointer("")
	must(app.Save(all))
	all.Fields.Add(&core.RelationField{Name: "self", CollectionId: all.Id, MaxSelect: 1}, &core.RelationField{Name: "selves", CollectionId: all.Id, MaxSelect: 4})
	must(app.Save(all))

	ref := core.NewBaseCollection("zz_ref", "zzref0000000001")
	ref.Fields.Add(
		&core.TextField{Name: "label"}, &core.NumberField{Name: "rank"},
		&core.RelationField{Name: "parent", CollectionId: all.Id, MaxSelect: 1},
		&core.RelationField{Name: "parents", CollectionId: all.Id, MaxSelect: 4},
		&core.RelationField{Name: "only", CollectionId: all.Id, MaxSelect: 1},
		&core.RelationField{Name: "private", CollectionId: all.Id, MaxSelect: 1, Hidden: true},
	)
	ref.AddIndex("idx_zz_only", true, "only", "only != ''")
	ref.ListRule = types.Pointer("label != 'hidden'")
	ref.ViewRule = types.Pointer("@request.auth.id != '' || rank > 2")
	must(app.Save(ref))

	ids := []string{}
	for i := 0; i < 14; i++ {
		ids = append(ids, fmt.Sprintf("zza%012d", i))
	}
	demos := []string{"84nmscqy84lsi1t", "al1h9ijdeojtsjy", "imy661ixudk5izi"}
	jsons := []string{`null`, `{}`, `[]`, `1`, `"test"`, `true`, `[1,2,3]`, `{"a":1}`, `{"a":{"b":"test"}}`, `{"a":[{"b":2}]}`, `["a","b"]`, `""`, `0`, `{"a":null,"c.d":3}`, `1.5`}
	records := []*core.Record{}
	for i, id := range ids {
		r := core.NewRecord(all)
		r.Id = id
		if i > 0 {
			r.Set("text", pick(words))
			r.Set("number", pick([]float64{0, 1, -1, 2, 1.5, 100, 123456, -3.25}))
			r.Set("bool", chance(50))
			r.Set("email", pick([]string{"", "test@example.com", "a@b.co", "Test2@Example.com"}))
			r.Set("url", pick([]string{"", "https://example.com", "http://a.b/c?d=1"}))
			r.Set("date", pick(dates))
			r.Set("editor", pick([]string{"", "<p>test</p>", "abc"}))
			r.Set("one", pick([]string{"", "a", "b", "c"}))
			r.Set("many", subset([]string{"a", "b", "c"}, 3))
			r.Set("json", types.JSONRaw(pick(jsons)))
			r.Set("point", types.GeoPoint{Lon: pick([]float64{0, 23.33, -74.006, 179}), Lat: pick([]float64{0, 42.65, 40.71, -80})})
			r.Set("secret", pick(words))
			r.Set("owner", pick(append([]string{""}, userIds...)))
			r.Set("demos", subset(demos, 5))
		}
		r.SetRaw("created", must2(types.ParseDateTime(fmt.Sprintf("2022-0%d-1%d 0%d:00:00.000Z", 1+i%9, i%10, i%10))))
		must(app.SaveNoValidate(r))
		records = append(records, r)
	}
	for i, r := range records {
		if i > 0 {
			r.Set("self", pick(append([]string{""}, ids...)))
			r.Set("selves", subset(ids, 4))
			must(app.SaveNoValidate(r))
		}
	}
	for i := 0; i < 24; i++ {
		r := core.NewRecord(ref)
		r.Id = fmt.Sprintf("zzr%012d", i)
		r.Set("label", pick([]string{"", "x", "y", "hidden", "test", "X"}))
		r.Set("rank", rnd.IntN(7)-1)
		r.Set("parent", pick(append([]string{""}, ids...)))
		r.Set("parents", subset(ids, 4))
		if i < len(ids) && chance(60) {
			r.Set("only", ids[i])
		}
		r.Set("private", pick(ids))
		must(app.SaveNoValidate(r))
	}

	for name, rule := range map[string]string{
		"demo1":   "@request.auth.id != '' || bool = true",
		"clients": "@request.auth.id != '' && verified != true",
		"nologin": "@request.auth.collectionName = 'users' || email ~ 'test'",
	} {
		c, err := app.FindCollectionByNameOrId(name)
		must(err)
		c.ListRule = types.Pointer(rule)
		c.ViewRule = types.Pointer(rule)
		must(app.SaveNoValidate(c))
	}
}

func must2[T any](v T, err error) T {
	must(err)
	return v
}

// --- generator ----------------------------------------------------------------------------------------------------

type backRef struct {
	c *core.Collection
	f *core.RelationField
}

func backRefs(c *core.Collection) []backRef {
	result := []backRef{}
	for _, other := range collections {
		if other.IsView() {
			continue
		}
		for _, f := range other.Fields {
			if rel, ok := f.(*core.RelationField); ok && rel.CollectionId == c.Id {
				result = append(result, backRef{other, rel})
			}
		}
	}
	return result
}

func isMultiple(f core.Field) bool {
	if m, ok := f.(core.MultiValuer); ok {
		return m.IsMultiple()
	}
	return false
}

// A path from c, and the "collection.field" that it ends at.
func path(c *core.Collection, depth int) (string, string) {
	if depth < 3 && chance(18) {
		refs := backRefs(c)
		if len(refs) > 0 {
			b := pick(refs)
			rest, key := path(b.c, depth+1)
			name := b.c.Name + "_via_" + b.f.Name
			if chance(3) {
				name = b.c.Name + "_via_missing"
			}
			return name + "." + rest, key
		}
	}
	f := pick([]core.Field(c.Fields))
	key := c.Name + "." + f.GetName()
	name := f.GetName()
	switch field := f.(type) {
	case *core.RelationField:
		if depth < 3 && chance(55) {
			if target := byName(field.CollectionId); target != nil {
				rest, k := path(target, depth+1)
				return name + "." + rest, k
			}
		}
	case *core.JSONField:
		if chance(55) {
			name += "." + pick([]string{"a", "a.b", "0", "1", "a.0.b", "b", "c"})
		}
	case *core.GeoPointField:
		if chance(70) {
			name += "." + pick([]string{"lon", "lat", "x"})
		}
	}
	if chance(2) {
		name = pick([]string{"missing", name + ".missing", "collectionId", "collectionName", "expand"})
	}
	if isMultiple(f) && chance(45) {
		name += pick([]string{":each", ":length", ":each", ":length", ":lower"})
	} else if chance(7) {
		name += pick([]string{":lower", ":lower", ":lower", ":each", ":length", ":isset", ":changed", ":bad"})
	}
	return name, key
}

func quote(s string) string {
	q := "'"
	if chance(30) {
		q = `"`
	}
	return q + strings.ReplaceAll(s, q, `\`+q) + q
}

func literal(key string) string {
	values := pool[key]
	if len(values) > 0 && chance(65) {
		switch v := pick(values).(type) {
		case string:
			if chance(12) && len(v) > 2 {
				v = v[:len(v)/2]
			}
			if chance(5) {
				v = "%" + v
			}
			return quote(v)
		case bool:
			return strconv.FormatBool(v)
		case float64:
			return strconv.FormatFloat(v, 'f', -1, 64)
		}
	}
	switch rnd.IntN(9) {
	case 0:
		return pick([]string{"true", "false"})
	case 1:
		return "null"
	case 2:
		return "''"
	case 3:
		return pick([]string{"0", "1", "-1", "2", "1.5", "100", "-3.25", "123456", "1e3"})
	case 4:
		return quote(pick(dates))
	case 5:
		return quote(pick(userIds))
	case 6:
		return quote(pick([]string{"a", "b", "c", "optionA", "optionB", "optionC", `["a"]`, `["a","b"]`, "[]", "{}"}))
	default:
		return quote(pick(words))
	}
}

var macros = []string{"@now", "@yesterday", "@tomorrow", "@second", "@minute", "@hour", "@day", "@month", "@weekday", "@year", "@todayStart", "@todayEnd", "@monthStart", "@monthEnd", "@yearStart", "@yearEnd", "@missing"}

type gen struct {
	c     *core.Collection
	auth  *core.Record
	alias []string // collections of @collection in this filter
}

func (g *gen) requestOperand() (string, string) {
	switch rnd.IntN(10) {
	case 0, 1, 2:
		c := byName("users")
		if g.auth != nil && chance(85) {
			c = g.auth.Collection()
		}
		p, key := path(c, 1)
		return "@request.auth." + p, key
	case 3, 4, 5, 6, 7:
		f := pick([]core.Field(g.c.Fields))
		p := "@request.body." + f.GetName()
		if rel, ok := f.(*core.RelationField); ok && chance(30) {
			if target := byName(rel.CollectionId); target != nil {
				rest, key := path(target, 2)
				return p + "." + rest, key
			}
		}
		if _, ok := f.(*core.JSONField); ok && chance(50) {
			p += pick([]string{".a", ".a.b", ".0"})
		}
		if chance(50) {
			p += pick([]string{":isset", ":changed", ":length", ":each", ":lower", ":changed", ":isset"})
		}
		return p, g.c.Name + "." + f.GetName()
	case 8:
		return pick([]string{"@request.query.a", "@request.query.q", "@request.headers.x_token", "@request.query.a:isset", "@request.headers.x_token:lower", "@request.query.missing", "@request.headers.x_token:isset"}), ""
	default:
		return pick([]string{"@request.method", "@request.context", "@request.auth.id", "@request.auth.collectionName", "@request.auth", "@request.body", "@request.auth.verified:isset"}), ""
	}
}

func (g *gen) collectionOperand() (string, string) {
	var name string
	if len(g.alias) > 0 && chance(65) {
		name = pick(g.alias)
	} else {
		name = pick(collections).Name
		if chance(35) {
			name += ":" + pick([]string{"x", "y", name})
		}
		g.alias = append(g.alias, name)
	}
	c := byName(strings.Split(name, ":")[0])
	p, key := path(c, 2)
	return "@collection." + name + "." + p, key
}

func (g *gen) function() (string, string) {
	num := func() string {
		if chance(45) {
			p, _ := path(g.c, 2)
			return p
		}
		return pick([]string{"0", "23.3", "-74", "42.6", "point.lon", "point.lat", "@request.body.number", "'1'", "null"})
	}
	if chance(50) {
		args := []string{num(), num(), num(), num()}
		if chance(4) {
			args = args[:3]
		}
		return "geoDistance(" + strings.Join(args, ",") + ")", ""
	}
	p, _ := path(g.c, 2)
	if chance(40) {
		p = pick([]string{"created", "date", "datetime", "@now", "'2024-03-10 11:22:33.456Z'", "@request.body.date"})
	}
	format := pick([]string{"'%Y'", "'%Y-%m-%d'", "'%H:%M'", "'%j'", "'%s'", "'%w'", "'%f'", "'%J'", "'%Z'"})
	modifier := ""
	if chance(20) {
		modifier = "," + pick([]string{"'+1 day'", "'start of month'", "'unixepoch'", "'bad'", "text"})
	}
	return "strftime(" + format + "," + p + modifier + ")", ""
}

func (g *gen) operand() (string, string) {
	n := rnd.IntN(100)
	switch {
	case n < 58:
		return path(g.c, 0)
	case n < 80:
		return g.requestOperand()
	case n < 90:
		return g.collectionOperand()
	case n < 93:
		return pick(macros[:16+boolInt(chance(10))]), ""
	case n < 95:
		return g.function()
	default:
		return literal(""), ""
	}
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func (g *gen) comparison() string {
	left, key := g.operand()
	op := pick([]string{"=", "=", "=", "!=", "!=", ">", ">=", "<", "<=", "~", "~", "!~", "?=", "?=", "?!=", "?>", "?>=", "?<", "?<=", "?~", "?!~"})
	var right string
	switch n := rnd.IntN(100); {
	case n < 68:
		right = literal(key)
	case n < 74:
		right = pick(macros[:16])
	default:
		right, _ = g.operand()
	}
	if chance(8) {
		left, right = right, left
	}
	return left + " " + op + " " + right
}

func (g *gen) filter(depth int) string {
	result := g.comparison()
	for chance(28) && len(result) < 600 {
		next := g.comparison()
		if depth < 2 && chance(25) {
			next = "(" + g.filter(depth+1) + ")"
		}
		result += pick([]string{" && ", " || "}) + next
	}
	if chance(1) {
		result += pick([]string{" &&", " )", " = 1", " ?? 2", " && @request.auth.tokenKey != ''", " // c"})
	}
	return result
}

func (g *gen) sort() string {
	parts := []string{}
	for i := 0; i < 1+rnd.IntN(2); i++ {
		p, _ := path(g.c, 1)
		if chance(8) {
			p = pick([]string{"@rowid", "@request.auth.id", "@request.method", "@collection.demo2.title", "@collection.users.name", "id", "created", "'a'", "@now"})
		}
		parts = append(parts, pick([]string{"", "-", "+", "-"})+p)
	}
	return strings.Join(append(parts, "id"), ",")
}

func value(f core.Field) any {
	name := ""
	if f != nil {
		name = f.GetName()
	}
	values := []any{}
	for _, c := range collections {
		values = append(values, pool[c.Name+"."+name]...)
	}
	if len(values) > 0 && chance(65) {
		v := pick(values)
		if f != nil && isMultiple(f) && chance(70) {
			return []any{v, pick(values)}[:rnd.IntN(3)]
		}
		return v
	}
	return pick([]any{"", "test", "A", nil, true, false, 0, 1, 2.5, []any{}, []any{"a"}, []any{"a", "b"}, map[string]any{"a": 1}, map[string]any{"a": map[string]any{"b": "test"}}, pick(userIds), "optionA"})
}

type Case struct {
	K       string            `json:"k"`
	C       string            `json:"c"`
	Auth    string            `json:"auth"`
	Method  string            `json:"method"`
	Context string            `json:"context"`
	Query   map[string]string `json:"query"`
	Headers map[string]string `json:"headers"`
	Body    string            `json:"body"`
	Filter  string            `json:"filter"`
	Sort    string            `json:"sort"`
	Url     string            `json:"url"`
	Ids     []string          `json:"ids"`
	Expand  []string          `json:"expand"`
	Now     string            `json:"now"`
	Want    string            `json:"want"`
}

func (g *gen) request(k *Case, auths []*core.Record) *core.RequestInfo {
	if chance(70) {
		g.auth = pick(auths)
		if g.auth != nil {
			k.Auth = g.auth.Collection().Name + "/" + g.auth.Id
		}
	}
	k.C = g.c.Name
	k.Method = pick([]string{"GET", "GET", "POST", "PATCH", "DELETE"})
	k.Context = pick([]string{"default", "default", "expand", "realtime", "oauth2"})
	k.Query = map[string]string{}
	if chance(50) {
		k.Query["a"] = pick([]string{"", "1", "test", "true", "A"})
		k.Query["q"] = pick(words)
	}
	k.Headers = map[string]string{}
	if chance(40) {
		k.Headers["x_token"] = pick(words)
	}
	body := map[string]any{}
	if chance(75) {
		for _, f := range g.c.Fields {
			if chance(30) {
				name := f.GetName()
				if chance(8) {
					name = pick([]string{name + "+", "+" + name, name + "-", name + ":autogenerate"})
				}
				body[name] = value(f)
			}
		}
	}
	k.Body = string(must2(json.Marshal(body)))
	info := &core.RequestInfo{Method: k.Method, Context: k.Context, Query: k.Query, Headers: k.Headers, Auth: g.auth, Body: map[string]any{}}
	must(json.Unmarshal([]byte(k.Body), &info.Body))
	return info
}

// --- answers ------------------------------------------------------------------------------------------------------

func list(k *Case, c *core.Collection, info *core.RequestInfo) (result string) {
	defer func() {
		if r := recover(); r != nil {
			result = fmt.Sprint("panic ", r)
		}
	}()
	super := info.HasSuperuserAuth()
	if c.ListRule == nil && !super {
		return "forbidden"
	}
	q := app.RecordQuery(c)
	resolver := core.NewRecordFieldResolver(app, c, info, true)
	if !super && c.ListRule != nil && *c.ListRule != "" {
		expr, err := search.FilterData(*c.ListRule).BuildExpr(resolver)
		if err != nil {
			return "rule err " + err.Error()
		}
		q.AndWhere(expr)
	}
	resolver.SetAllowHiddenFields(super)
	provider := search.NewProvider(resolver).Query(q)
	if !c.IsView() {
		provider.CountCol("_rowid_")
	}
	records := []*core.Record{}
	found, err := provider.ParseAndExec(k.Url, &records)
	if err != nil {
		return "err " + err.Error()
	}
	ids := []string{}
	for _, r := range records {
		ids = append(ids, r.Id)
	}
	return fmt.Sprintf("ok %d %s", found.TotalItems, strings.Join(ids, ","))
}

func view(k *Case, c *core.Collection, info *core.RequestInfo) (result string) {
	defer func() {
		if r := recover(); r != nil {
			result = fmt.Sprint("panic ", r)
		}
	}()
	out := []string{}
	for _, id := range k.Ids {
		record, err := app.FindRecordById(c, id)
		must(err)
		ok, err := app.CanAccessRecord(record, info, &k.Filter)
		if err != nil {
			return "err " + err.Error()
		}
		out = append(out, strconv.FormatBool(ok))
	}
	return strings.Join(out, ",")
}

// As apis/record_helpers.go, without the enrich hooks.
func expandFetch(info *core.RequestInfo) core.ExpandFetchFunc {
	clone := *info
	clone.Context = core.RequestInfoContextExpand
	return func(relField *core.RelationField, relIds []string) ([]*core.Record, error) {
		relCollection, err := app.FindCachedCollectionByNameOrId(relField.CollectionId)
		if err != nil {
			return nil, err
		}
		return app.FindRecordsByIds(relCollection, relIds, func(q *dbx.SelectQuery) error {
			if clone.HasSuperuserAuth() {
				return nil
			}
			if relField.Hidden {
				return fmt.Errorf("only superusers can expand hidden field %q", relField.Name)
			}
			if relCollection.ViewRule == nil {
				return fmt.Errorf("only superusers can view collection %q records", relCollection.Name)
			}
			if *relCollection.ViewRule != "" {
				resolver := core.NewRecordFieldResolver(app, relCollection, &clone, true)
				expr, err := search.FilterData(*relCollection.ViewRule).BuildExpr(resolver)
				if err != nil {
					return err
				}
				q.AndWhere(expr)
				return resolver.UpdateQuery(q)
			}
			return nil
		})
	}
}

func tree(r *core.Record, depth int) string {
	expand := r.Expand()
	keys := []string{}
	for k := range expand {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	out := r.Id
	if len(keys) == 0 || depth > 8 {
		return out
	}
	parts := []string{}
	for _, k := range keys {
		switch v := expand[k].(type) {
		case *core.Record:
			parts = append(parts, k+":"+tree(v, depth+1))
		case []*core.Record:
			list := []string{}
			for _, item := range v {
				list = append(list, tree(item, depth+1))
			}
			parts = append(parts, k+":["+strings.Join(list, " ")+"]")
		}
	}
	return out + "{" + strings.Join(parts, ";") + "}"
}

func expand(k *Case, c *core.Collection, info *core.RequestInfo) (result string) {
	defer func() {
		if r := recover(); r != nil {
			result = fmt.Sprint("panic ", r)
		}
	}()
	records, err := app.FindRecordsByIds(c, k.Ids)
	must(err)
	slices.SortFunc(records, func(a, b *core.Record) int { return strings.Compare(a.Id, b.Id) })
	failed := app.ExpandRecords(records, k.Expand, expandFetch(info))
	out := []string{}
	for _, r := range records {
		out = append(out, tree(r, 0))
	}
	errs := []string{}
	for path, err := range failed {
		errs = append(errs, path+": "+err.Error())
	}
	slices.Sort(errs)
	return strings.Join(out, " ") + " | " + strings.Join(errs, "; ")
}

func expandPath(c *core.Collection) string {
	parts := []string{}
	for depth := 0; depth < 1+rnd.IntN(5) && c != nil; depth++ {
		rels := []backRef{}
		for _, f := range c.Fields {
			if rel, ok := f.(*core.RelationField); ok {
				rels = append(rels, backRef{nil, rel})
			}
		}
		backs := backRefs(c)
		if len(backs) > 0 && (len(rels) == 0 || chance(40)) {
			b := pick(backs)
			if chance(8) {
				parts = append(parts, b.c.Name+"("+b.f.Name+")")
			} else {
				parts = append(parts, b.c.Name+"_via_"+b.f.Name)
			}
			c = b.c
		} else if len(rels) > 0 {
			rel := pick(rels).f
			parts = append(parts, rel.Name)
			c = byName(rel.CollectionId)
		} else {
			break
		}
	}
	if chance(4) {
		parts = append(parts, pick([]string{"missing", "id", "title", "a_via_b", "demo1_via_text"}))
	}
	return strings.Join(parts, ".")
}

func main() {
	seed := must2(strconv.ParseUint(os.Args[2], 10, 64))
	total := must2(strconv.Atoi(os.Args[3]))
	rnd = rand.New(rand.NewPCG(seed, 1))
	app = core.NewBaseApp(core.BaseAppConfig{DataDir: os.Args[1]})
	must(app.Bootstrap())
	setup()

	all := must2(app.FindAllCollections())
	ids := map[string][]string{}
	for _, c := range all {
		if c.Name == "_collections" {
			continue
		}
		collections = append(collections, c)
	}
	slices.SortFunc(collections, func(a, b *core.Collection) int { return strings.Compare(a.Name, b.Name) })
	for _, c := range collections {
		records := []*core.Record{}
		must(app.RecordQuery(c).OrderBy("id").All(&records))
		for _, r := range records {
			ids[c.Name] = append(ids[c.Name], r.Id)
			for _, f := range c.Fields {
				switch v := r.GetRaw(f.GetName()).(type) {
				case string, bool, float64:
					pool[c.Name+"."+f.GetName()] = append(pool[c.Name+"."+f.GetName()], v)
				case []string:
					for _, s := range v {
						pool[c.Name+"."+f.GetName()] = append(pool[c.Name+"."+f.GetName()], s)
					}
				case types.DateTime:
					pool[c.Name+"."+f.GetName()] = append(pool[c.Name+"."+f.GetName()], v.String())
				}
			}
		}
	}

	auths := []*core.Record{nil}
	for _, name := range []string{"users", "users", "users", "clients", "nologin", "_superusers", "_superusers", "_superusers"} {
		records := []*core.Record{}
		must(app.RecordQuery(byName(name)).OrderBy("id").All(&records))
		auths = append(auths, records[rnd.IntN(len(records))])
	}

	// The collections of the cases: the ones with much to ask about more often.
	targets := []string{"zz_all", "zz_all", "zz_all", "zz_all", "zz_ref", "zz_ref", "demo1", "demo1", "demo4", "demo4", "demo3", "demo5", "users", "clients", "nologin", "view1", "view2", "demo2", "_externalAuths"}

	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	put := func(k *Case) {
		k.Now = types.NowDateTime().String()
		must(json.NewEncoder(out).Encode(k))
	}
	for i := 0; i < total; i++ {
		g := &gen{c: byName(pick(targets))}
		k := &Case{K: "list"}
		info := g.request(k, auths)
		if chance(92) {
			k.Filter = g.filter(0)
		}
		k.Sort = "id"
		if chance(30) {
			k.Sort = g.sort()
		}
		k.Url = url.Values{"filter": {k.Filter}, "sort": {k.Sort}, "perPage": {"200"}}.Encode()
		k.Want = list(k, g.c, info)
		put(k)
	}
	for i := 0; i < total/4; i++ {
		g := &gen{c: byName(pick(targets))}
		if len(ids[g.c.Name]) == 0 {
			continue
		}
		k := &Case{K: "view"}
		info := g.request(k, auths)
		// CanAccessRecord reads the clock itself, so only macros that stay the same for a year. Longer names come first.
		k.Filter = strings.NewReplacer("@todayStart", "@yearStart", "@todayEnd", "@yearEnd", "@monthStart", "@yearStart", "@monthEnd", "@yearEnd",
			"@now", "@yearEnd", "@yesterday", "@yearStart", "@tomorrow", "@yearEnd", "@second", "@year", "@minute", "@year", "@hour", "@year",
			"@day", "@year", "@weekday", "@year", "@month", "@year").Replace(g.filter(0))
		for j := 0; j < 3; j++ {
			k.Ids = append(k.Ids, pick(ids[g.c.Name]))
		}
		k.Want = view(k, g.c, info)
		put(k)
	}
	for i := 0; i < total/6; i++ {
		g := &gen{c: byName(pick(targets))}
		if len(ids[g.c.Name]) == 0 || g.c.IsView() {
			continue
		}
		k := &Case{K: "expand"}
		info := g.request(k, auths)
		for j := 0; j < 4; j++ {
			id := pick(ids[g.c.Name])
			if !slices.Contains(k.Ids, id) {
				k.Ids = append(k.Ids, id)
			}
		}
		for j := 0; j < 1+rnd.IntN(3); j++ {
			k.Expand = append(k.Expand, expandPath(g.c))
		}
		k.Want = expand(k, g.c, info)
		put(k)
	}
}
