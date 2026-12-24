# Comparison with the real PocketBase

`gen.go` runs PocketBase's own Go code on thousands of inputs and prints the answers. `compare.zig` gives the same inputs to PocketZig.
Put `gen.go` into `cmd_compare/` of the PocketBase source, `go run ./cmd_compare > answers.tsv`, then `zig build compare -- answers.tsv`.

## A fresh database
`gen_fresh.go` (as `cmd_fresh` in a copy of PocketBase) and `zig build compare-fresh -- <directory>` each fill an empty directory; `python3 -I fresh.py <go> <zig>` compares tables, indexes and rows.

## Saves and deletes
`gen_save.go` (as `cmd_save` in a copy of PocketBase) makes random worlds from a seed: each starts from a copy of the test data
and does creates, updates and deletes of records and collections, truncates and imports. It writes the error, the changed rows
and schema, and the saved model of each operation. `zig build compare-save -- <answers> <work dir>` replays them.

    go run ./cmd_save <tests/data> <work dir> <seed> <worlds> <operations of a world> [<world> <times>] > answers.tsv

`<work dir>/base` is written by the generator and read by the replay, so both take the same directory. 160 worlds of 24
operations take about a minute. `zig build compare-save -- answers.tsv <work dir> <world>` shows one world in full, and the two
last arguments of the generator write that world several times, for a difference that comes and goes.

Compared as equal, because they are random or are so in PocketBase too: ids, secrets, password hashes and times of today;
a row that differs only in those (the clock of the test machine stands still for up to half a second, so two saves can give
the same `updated`); and the order of the names in "failed to delete due to existing relation references", which Go takes
from a map. Messages of errors that are no validation errors are counted apart. A collection that the API can not read gives
"unmarshal: ..." in Go, which a client is not told.
