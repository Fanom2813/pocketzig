// Creates the databases of an empty data directory with the real PocketBase: go run ./cmd_fresh <directory>
package main

import (
	"os"

	"ganigeorgiev.com/pocketbase/pocketbase/core"
	_ "ganigeorgiev.com/pocketbase/pocketbase/migrations"
)

func main() {
	app := core.NewBaseApp(core.BaseAppConfig{DataDir: os.Args[1]})
	if err := app.Bootstrap(); err != nil {
		panic(err)
	}
	if err := app.RunAllMigrations(); err != nil {
		panic(err)
	}
	if err := app.ResetBootstrapState(); err != nil {
		panic(err)
	}
}
