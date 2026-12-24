// Every collection and record of a data directory as the real PocketBase writes them: kind, key, JSON.
// go run ./cmd_data <copy of tests/data>
package main

import (
	"bufio"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"fmt"
	"os"

	"ganigeorgiev.com/pocketbase/pocketbase/core"
)

func main() {
	app := core.NewBaseApp(core.BaseAppConfig{DataDir: os.Args[1]})
	if err := app.Bootstrap(); err != nil {
		panic(err)
	}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	put := func(kind, key string, v any) {
		b, err := json.Marshal(v, jsontext.AllowDuplicateNames(true), jsontext.AllowInvalidUTF8(true)) // like tools/router/event.go
		if err != nil {
			panic(err)
		}
		fmt.Fprintf(out, "%s\t%s\t%s\n", kind, key, b)
	}
	collections, err := app.FindAllCollections()
	if err != nil {
		panic(err)
	}
	for _, c := range collections {
		put("collection", c.Name, c)
		records := []*core.Record{}
		if err := app.RecordQuery(c).OrderBy("rowid").All(&records); err != nil {
			if err := app.RecordQuery(c).All(&records); err != nil {
				panic(err)
			}
		}
		for _, r := range records {
			put("record", c.Name+"/"+r.Id, r)
			r.IgnoreEmailVisibility(true)
			for _, f := range c.Fields {
				r.Unhide(f.GetName())
			}
			r.WithCustomData(true)
			r.Set("zCustom", []any{1, "a<b", nil, 1.5})
			r.Set("a_custom", "x")
			put("full", c.Name+"/"+r.Id, r)
		}
	}
}
