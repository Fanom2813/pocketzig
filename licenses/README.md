# Licences of others

PocketZig itself is a port of [PocketBase](https://ganigeorgiev.com/pocketbase/pocketbase) (MIT, see [LICENSE.md](../LICENSE.md)).

These files are the licences of the projects whose code parts of `src` were ported from. The first line of each source file names its origin.

| File | Used for |
|---|---|
| `go.txt` | parts of Go's standard library: regular expressions, templates, URLs, routing patterns, number formats, images |
| `dbx.txt`, `fexpr.txt` | query builder, filter language |
| `ozzo-validation.txt`, `govalidator.txt`, `cast.txt` | validation and conversion of values |
| `imaging.txt`, `mimetype.txt` | thumbnails, file types |
| `mailyak.txt` | mails |
| `goja_nodejs.txt` | `require` and `console` in scripts |
| `quickjs-ng.txt` | `src/c/engine.c` is compiled together with it |

The libraries in `build.zig.zon` are downloaded by the build and keep their own licences. They are listed in [docs/LIBRARIES.md](../docs/LIBRARIES.md).
