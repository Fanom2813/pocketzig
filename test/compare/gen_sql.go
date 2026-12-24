// Random queries and index definitions, answered by the real dbx and dbutils. Second file of the generator, see gen.go.
package main

import (
	"encoding/json/v2"
	"fmt"
	"regexp"
	"strings"
	"time"

	"ganigeorgiev.com/pocketbase/dbx"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/dbutils"
	"ganigeorgiev.com/pocketbase/pocketbase/tools/search"
)

type node = map[string]any

var idents = []string{"id", "users", "users.id", "u.name", "main.users.id", "*", "users.*", "COUNT(*)", "[[users.id]]", "{{users}}.id", "`q`", "`a`.b", "a b", "", "name", "[[a]]"}
var aliased = []string{"users", "users u", "users as u", "users AS u", "users  As  u", "main.users u", "(SELECT 1) t", "COUNT(*) as total", "a.b c", "id", "", "u.*", "json_each([[a]]) j", "{{users}} u", "a as b as c", "`x` y"}
var strs = []string{"", "a", "50%", "a_b", "back\\slash", "it's", "日本", "{:p0}", "?"}
var orders = []string{"id", "id DESC", "users.id asc", "id  desc", "RANDOM()", "name collate nocase", "", "u.id Desc", "[[a]] DESC", "a b DESC"}

func scalar() any {
	switch r.Intn(6) {
	case 0:
		return nil
	case 1:
		return r.Intn(2) == 0
	case 2, 3:
		return r.Intn(200) - 50
	}
	return pick(strs)
}

// expression makes the same expression twice: described for Zig, and built with dbx.
func expression(depth int) (node, dbx.Expression) {
	k := r.Intn(12)
	if depth == 0 {
		k = []int{0, 0, 1, 2, 3, 4}[r.Intn(6)]
	}
	switch k {
	case 0:
		s := pick([]string{"", "a=1", "[[b]]={:b}", "x>{:p1}", "{{t}}.c IS NULL"})
		if r.Intn(2) == 0 {
			name := pick([]string{"b", "p1", "p0"})
			v := scalar()
			return node{"k": "raw", "s": s, "p": node{name: v}}, dbx.NewExp(s, dbx.Params{name: v})
		}
		return node{"k": "raw", "s": s, "p": node{}}, dbx.NewExp(s)
	case 1:
		d, h := node{}, dbx.HashExp{}
		for i := r.Intn(4); i > 0; i-- {
			name := pick(idents)
			switch {
			case depth > 0 && r.Intn(4) == 0:
				ed, e := expression(depth - 1)
				d[name], h[name] = node{"e": ed}, e
			case r.Intn(4) == 0:
				dl, l := list(0)
				d[name], h[name] = dl, l
			default:
				v := scalar()
				d[name], h[name] = v, v
			}
		}
		return node{"k": "hash", "f": d}, h
	case 2:
		c := pick(idents)
		dl, l := list(depth)
		if r.Intn(2) == 0 {
			return node{"k": "in", "c": c, "v": dl, "n": true}, dbx.NotIn(c, l...)
		}
		return node{"k": "in", "c": c, "v": dl, "n": false}, dbx.In(c, l...)
	case 3:
		c := pick(idents)
		vals := []string{}
		anys := []any{}
		for i := r.Intn(4); i > 0; i-- {
			v := pick(strs)
			vals, anys = append(vals, v), append(anys, v)
		}
		mode := r.Intn(4)
		e := []func(string, ...string) *dbx.LikeExp{dbx.Like, dbx.NotLike, dbx.OrLike, dbx.OrNotLike}[mode](c, vals...)
		left, right, escape := true, true, r.Intn(4) == 0
		if r.Intn(2) == 0 {
			left, right = r.Intn(2) == 0, r.Intn(2) == 0
			e.Match(left, right)
		}
		if escape {
			e.Escape("a", "!a", "_", "#")
		}
		return node{"k": "like", "c": c, "v": anys, "m": mode, "l": left, "r": right, "x": escape}, e
	case 4:
		c, a, b := pick(idents), scalar(), scalar()
		if r.Intn(2) == 0 {
			return node{"k": "between", "c": c, "a": a, "b": b, "n": true}, dbx.NotBetween(c, a, b)
		}
		return node{"k": "between", "c": c, "a": a, "b": b, "n": false}, dbx.Between(c, a, b)
	case 5, 6, 7, 8:
		ds, es := []any{}, []dbx.Expression{}
		for i := r.Intn(4); i > 0; i-- {
			if r.Intn(6) == 0 {
				ds, es = append(ds, nil), append(es, nil)
				continue
			}
			d, e := expression(depth - 1)
			ds, es = append(ds, d), append(es, e)
		}
		if k < 7 {
			return node{"k": "all", "v": ds}, dbx.And(es...)
		}
		return node{"k": "any", "v": ds}, dbx.Or(es...)
	case 9:
		d, e := expression(depth - 1)
		return node{"k": "not", "e": d}, dbx.Not(e)
	case 10:
		d, e := expression(depth - 1)
		if r.Intn(2) == 0 {
			return node{"k": "exists", "e": d, "n": true}, dbx.NotExists(e)
		}
		return node{"k": "exists", "e": d, "n": false}, dbx.Exists(e)
	}
	d, e := expression(depth - 1)
	return node{"k": "enclose", "e": d}, dbx.Enclose(e)
}

func list(depth int) ([]any, []any) {
	ds, vs := []any{}, []any{}
	for i := r.Intn(4); i > 0; i-- {
		if depth > 0 && r.Intn(5) == 0 {
			d, e := expression(depth - 1)
			ds, vs = append(ds, node{"e": d}), append(vs, e)
			continue
		}
		v := scalar()
		ds, vs = append(ds, v), append(vs, v)
	}
	return ds, vs
}

func some(from []string, max int) []string {
	l := []string{}
	for i := r.Intn(max + 1); i > 0; i-- {
		l = append(l, pick(from))
	}
	return l
}

func queries() {
	db := dbx.NewFromDB(nil, "sqlite")
	emitQuery := func(kind string, d node, q *dbx.Query) {
		in, _ := json.Marshal(d, json.Deterministic(true))
		params, _ := json.Marshal(map[string]any(q.Params()), json.Deterministic(true))
		emit(kind, "", string(in), q.SQL()+"\n"+string(params), false)
	}
	for i := 0; i < 8000; i++ {
		cols, from, group, order := some(aliased, 3), some(aliased, 2), some(idents, 2), some(orders, 3)
		limit, offset := int64(r.Intn(5)-1), int64(r.Intn(4)-1)
		d := node{"columns": cols, "from": from, "group": group, "order": order, "limit": limit, "offset": offset, "distinct": false, "option": "", "pre": "", "post": ""}
		q := db.Select(cols...).From(from...).GroupBy(group...).OrderBy(order...).Limit(limit).Offset(offset)
		if r.Intn(4) == 0 {
			d["distinct"], d["option"] = true, "ALL"
			q.Distinct(true).SelectOption("ALL")
		}
		if r.Intn(6) == 0 {
			d["pre"], d["post"] = "WITH x", "FOR y"
			q.PreFragment("WITH x").PostFragment("FOR y")
		}
		joins, unions, wheres := []any{}, []any{}, []any{}
		for n := r.Intn(3); n > 0; n-- {
			t := pick(aliased)
			if r.Intn(4) == 0 {
				joins = append(joins, node{"t": t})
				q.LeftJoin(t, nil)
				continue
			}
			ed, e := expression(1)
			joins = append(joins, node{"t": t, "on": ed})
			q.LeftJoin(t, e)
		}
		for n := r.Intn(4); n > 0; n-- {
			ed, e := expression(3)
			or := r.Intn(2) == 0
			wheres = append(wheres, node{"or": or, "e": ed})
			if or {
				q.OrWhere(e)
			} else {
				q.AndWhere(e)
			}
		}
		if r.Intn(4) == 0 {
			ed, e := expression(2)
			d["having"] = ed
			q.Having(e)
		}
		for n := r.Intn(6) - 3; n > 0; n-- {
			all := r.Intn(2) == 0
			unions = append(unions, node{"all": all, "sql": "SELECT {:u}", "p": node{"u": n}})
			u := db.NewQuery("SELECT {:u}").Bind(dbx.Params{"u": n})
			if all {
				q.UnionAll(u)
			} else {
				q.Union(u)
			}
		}
		d["joins"], d["unions"], d["wheres"] = joins, unions, wheres
		emitQuery("select", d, q.Build())
	}
	filters(db)
	names := []string{"id", "name", "b", "A", "`q`", "a.b"}
	for i := 0; i < 2000; i++ {
		fields, cols := node{}, dbx.Params{}
		for n := r.Intn(4); n > 0; n-- {
			name := pick(names)
			if r.Intn(5) == 0 {
				ed, e := expression(1)
				fields[name], cols[name] = node{"e": ed}, e
				continue
			}
			v := scalar()
			fields[name], cols[name] = v, v
		}
		t := pick([]string{"users", "main.users", "{{users}}", "a b"})
		ed, e := expression(2)
		emitQuery("insert", node{"t": t, "f": fields}, db.Insert(t, cols))
		emitQuery("update", node{"t": t, "f": fields, "e": ed}, db.Update(t, cols, e))
		emitQuery("delete", node{"t": t, "e": ed}, db.Delete(t, e))
	}
	parts := []string{"CREATE ", "create ", "UNIQUE ", "INDEX ", "index\n", "IF NOT EXISTS ", "idx", "`idx`", "\"i x\"", "[idx]", "'idx'", "main.", "`main`.", " ON ", " on\n", "users", "`users`", "[users]", " (", "(", ")", "a", "`a`", "\"b c\"", ", ", ",", " COLLATE NOCASE", " collate `x`", " ASC", " desc", "lower(a, b)", "json_extract(`a`, '$.x')", " WHERE ", " where a = 'b)'", "\n", " ", "é", ";"}
	shape := func() string {
		if r.Intn(3) == 0 {
			return join(parts, 14)
		}
		s := pick([]string{"CREATE ", "create  "}) + pick([]string{"", "UNIQUE ", "unique\n"}) + "INDEX " + pick([]string{"", "IF NOT EXISTS "}) + pick([]string{"", "main.", "`main`."}) + pick(parts[6:11]) + pick([]string{" ON ", " on\n"}) + pick(parts[15:18]) + pick([]string{" (", "("})
		for n := 1 + r.Intn(3); n > 0; n-- {
			s += pick([]string{"a", "`a`", "\"b c\"", "[a]", "lower(a, b)", "json_extract(`a`, '$.x')", " a "}) + pick([]string{"", " COLLATE NOCASE", " collate `x`"}) + pick([]string{"", " ASC", " desc"}) + pick([]string{", ", ",\n"})
		}
		return s[:len(s)-2] + ")" + pick([]string{"", " WHERE a = 'b)'", " where `a` != ''", ";", " WHERE "})
	}
	for i := 0; i < 4000; i++ {
		s := shape()
		p := dbutils.ParseIndex(s)
		text := fmt.Sprintf("%q %q %q %q %t %t", p.SchemaName, p.IndexName, p.TableName, p.Where, p.Unique, p.Optional)
		for _, c := range p.Columns {
			text += fmt.Sprintf(" [%q %q %q]", c.Name, c.Collate, c.Sort)
		}
		emit("index", "", s, text+"\n"+p.Build(), false)
		emit("unique", "a", s, fmt.Sprint(dbutils.HasSingleColumnUniqueIndex("a", []string{s})), false)
	}
	for i := 0; i < 500; i++ {
		c := pick(append(idents, "users.data", "a.b.c"))
		p := pick([]string{"", "a", "a.b", "[0]", "[0].a", "a[1]", ".x", "日", "a'b", " "})
		emit("json_each", "", c, dbutils.JSONEach(c), false)
		emit("json_array_length", "", c, dbutils.JSONArrayLength(c), false)
		emit("json_extract", p, c, dbutils.JSONExtract(c, p), false)
		a := pick(aliased)
		emit("alias", "", a, dbutils.AliasOrIdentifier(a), false)
	}
}

// fields resolves plain fields like PocketBase does, and some names with everything a record field can ask for.
type fields struct{ *search.SimpleFieldResolver }

func (f fields) Resolve(name string) (*search.ResolverResult, error) {
	many := func(value string) *search.MultiMatchSubquery {
		return &search.MultiMatchSubquery{
			TargetTableAlias: "posts", FromTableName: "posts", FromTableAlias: "__mm_posts", ValueIdentifier: value,
			Joins: []*search.Join{
				{TableName: "users", TableAlias: "__mm_u", On: dbx.NewExp("[[__mm_u.id]] = {:mm}", dbx.Params{"mm": 5})},
				{TableName: "json_each([[x]])", TableAlias: "je"},
			},
			Params: dbx.Params{"outer": "o"},
		}
	}
	switch name {
	case "many":
		return &search.ResolverResult{Identifier: "[[u.name]]", MultiMatchSubQuery: many("__mm_u.name")}, nil
	case "many2":
		return &search.ResolverResult{Identifier: "[[u.tags]]", NullFallback: search.NullFallbackDisabled, MultiMatchSubQuery: many("je.value")}, nil
	case "broken":
		return &search.ResolverResult{Identifier: "[[u.x]]", MultiMatchSubQuery: &search.MultiMatchSubquery{}}, nil
	case "enforced":
		return &search.ResolverResult{Identifier: "[[e]]", NullFallback: search.NullFallbackEnforced}, nil
	case "empty":
		return &search.ResolverResult{Identifier: "{:fixed}", Params: dbx.Params{"fixed": ""}}, nil
	case "guarded":
		return &search.ResolverResult{Identifier: "[[g]]", AfterBuild: func(e dbx.Expression) dbx.Expression {
			return dbx.Enclose(dbx.And(e, dbx.NewExp("[[visible]] = TRUE")))
		}}, nil
	}
	return f.SimpleFieldResolver.Resolve(name)
}

var placeholderName = regexp.MustCompile(`\{:\w+\}`)
var aliasName = regexp.MustCompile(`__(ml|mr|sm)\w+`)

// readable puts the values into the text and numbers the random aliases.
func readable(sql string, params dbx.Params) string {
	sql = placeholderName.ReplaceAllStringFunc(sql, func(m string) string {
		v, ok := params[m[2:len(m)-1]]
		if !ok {
			return m
		}
		b, _ := json.Marshal(v)
		return "<" + string(b) + ">"
	})
	seen := map[string]string{}
	return aliasName.ReplaceAllStringFunc(sql, func(m string) string {
		if seen[m] == "" {
			seen[m] = fmt.Sprintf("%s#%d", m[:4], len(seen)+1)
		}
		return seen[m]
	})
}

func filters(db *dbx.DB) {
	search.SetTimeNow(func() time.Time { return time.Date(2024, 2, 29, 13, 4, 5, 678e6, time.UTC) })
	resolver := fields{search.NewSimpleFieldResolver("a", "title", `^b\.[\w\.\-]+$`, "lat", "lon", "created")}
	names := []string{"a", "title", "b.c", "b.0.d-e", "lat", "created", "many", "many", "many2", "broken", "enforced", "empty", "guarded", "missing", "true", "FALSE", "null", "@now", "@todayStart", "@yearEnd", "@second", "@weekday", "@tomorrow", "@monthStart", "@bogus"}
	values := []string{"1", "-5", "0", "1.50", "1e3", "007", `""`, "''", `"a"`, "'it\\'s'", `"50%"`, `"a_b\\%"`, `"日本"`, `"null"`, "'x y'", `"\""`,
		"geoDistance(lon, lat, 1, 2)", "geoDistance(lon,lat,many,-2.5)", "geoDistance(1,2,3)", "strftime('%Y', created)", "strftime('%Y-%m', @now, '+1 day')", "strftime('%Y', many)", "strftime()", "nope(1)", "geoDistance(strftime('%Y',a),1,2,3)", `strftime("%d", "2024-01-01", "utc", "start of day")`}
	ops := []string{"=", "=", "!=", "~", "!~", ">", ">=", "<", "<=", "?=", "?!=", "?~", "?!~", "?>", "?>=", "?<", "?<=", "==", "?", "<>"}
	operand := func() string {
		if r.Intn(5) < 3 {
			return pick(names)
		}
		return pick(values)
	}
	var group func(depth int) string
	group = func(depth int) string {
		s := ""
		for n := 1 + r.Intn(3); n > 0; n-- {
			if s != "" {
				s += pick([]string{" && ", "||", " || ", "&&", " && // note\n"})
			}
			if depth > 0 && r.Intn(3) == 0 {
				s += "(" + group(depth-1) + ")"
			} else {
				s += operand() + pick([]string{"", " "}) + pick(ops[:17]) + pick([]string{"", " "}) + operand()
			}
		}
		return s
	}
	for i := 0; i < 12000; i++ {
		filter := group(2)
		if r.Intn(8) == 0 { // damaged
			at := r.Intn(len(filter))
			filter = filter[:at] + pick([]string{"", "(", ")", "'", "\"", "&", "|", "&&", " ", "?", "=", ",", "//", "@", "{", "é"}) + filter[at+1:]
		}
		arg := node{}
		pairs := []dbx.Params{}
		if r.Intn(6) == 0 {
			v := scalar()
			filter += " && title = {:v}"
			arg["v"] = v
			pairs = append(pairs, dbx.Params{"v": v})
		}
		limit := 200
		if r.Intn(10) == 0 {
			limit = 2
		}
		in, _ := json.Marshal(arg)
		e, err := search.FilterData(filter).BuildExprWithLimit(resolver, limit, pairs...)
		if err != nil {
			emit("filter", fmt.Sprint(limit)+string(in), filter, "error: "+err.Error(), false)
			continue
		}
		params := dbx.Params{}
		sql := e.Build(db, params)
		emit("filter", fmt.Sprint(limit)+string(in), filter, readable(sql, params), false)
	}
	for i := 0; i < 1000; i++ {
		s := join([]string{"a", "-", "+", ",", " ", "title", "b.c", "many", "empty", "@random", "@rowid", "null", "missing", "", "@now"}, 7)
		out := []string{}
		for _, f := range search.ParseSortFromString(s) {
			e, err := f.BuildExpr(resolver)
			if err != nil {
				e = "error: " + err.Error()
			}
			out = append(out, e)
		}
		emit("sort", "", s, strings.Join(out, "\n"), false)
	}
}
