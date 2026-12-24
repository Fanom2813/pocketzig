# How the core is laid out in memory

Decisions of the lead for `src/core`. The behaviour is PocketBase's; the shapes are ours, because Go's maps and interfaces are what makes it slow.

- **App** is a small handle passed by value: `App{ shared: *Shared, tx: ?*Pool.Transaction, aux_tx: ?*Pool.Transaction }`. `Shared` lives as long as the
  server: both pools, the hooks, the settings, the collection cache, the logger, `gpa`, `io`. Go's clone of the app for a transaction is just another handle.
  Everything that reads or writes goes through `app`, which picks the transaction or the pool.
- **Memory**: work happens in the arena of the request (or job), passed as `arena`. Records, queries and errors live there. Only `Shared` uses `gpa`.
- **Collections** are immutable once they are published. The cache is one snapshot (all collections, by id and by lower case name) with a reference count.
  A request takes a reference once and keeps it, so a change of collections never pulls anything away. Changing a collection means: copy into the
  arena, edit, validate, save, publish a new snapshot.
- **Shape**: a published collection has its fields in an array, and a table from field name to index. The index of a field is how records find a value.
- **Field** is a tagged union with one struct per type in its own file (`src/core/field/text.zig` ...), and a common header (id, name, system, hidden,
  presentable, required where it exists). `switch` with `inline else` replaces the interface. No function pointers.
- **Record**: `{ collection, values: []Value (one for each field), original: []Value (shares memory, copied on the first change of a field), custom: map for names
  that are no fields, expand, flags }`. `get(name)` uses the shape, `at(index)` is free. Custom visibility is a bit set, with a map only for custom names.
- **Record value**: a tagged union with what fields hold after `prepareValue`: null, bool, integer, float, text, date, list of text, geo point, raw JSON text
  (parsed only when somebody asks), password. Raw JSON of a JSON field is written to the answer as it is.
- **Reading rows**: columns are matched to field indexes once for each statement, not for each row.
- **Writing JSON**: a record writes itself into an `Io.Writer`, with no map in between. The order of keys is PocketBase's (sorted).
- **Model** is `union(enum) { record: *Record, collection: *Collection, custom: Custom }`, where `Custom` has a small table of functions (settings, logs, params).
- **Hooks**: names and order are PocketBase's. With nothing bound, a hook costs one atomic read and the event is not filled in.
- **Errors**: validation errors are values from `tools/validation`; other failures are Zig errors, with the message in a diagnostic of the caller when PocketBase
  shows one.
