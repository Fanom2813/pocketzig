#include "sqlite3.h"
#include "quickjs.h"
#include "yyjson.h"
#include "mimalloc.h"
#include "wuffs-v0.4.c" // without WUFFS_IMPLEMENTATION this is a header
#define STBI_WRITE_NO_STDIO
#include "stb_image_write.h"
// src/c/engine.c: whether nobody but the caller has `event` and its property `record`, which the caller has too, and
// both are as they were made: no other or changed properties and no weak references.
bool pz_is_reusable(JSValueConst event, JSValueConst event_sample, JSValueConst record, JSValueConst record_sample);
// Whether the global variable `name` is `object`.
bool pz_global_is(JSContext *ctx, JSAtom name, JSValueConst object);
// src/c/cpu.c: puts whole blocks of 64 bytes into the state of SHA-256. False, with nothing done, when the processor has
// no instructions for it.
bool pz_sha256(uint32_t *state, const uint8_t *data, size_t blocks);
// Puts faster toLowerCase, toUpperCase and split in the place of those of QuickJS. False with an exception.
bool pz_add_methods(JSContext *ctx);
// The JSON of plain data, without running a script. Undefined when `value` is or holds anything else.
JSValue pz_json_text(JSContext *ctx, JSValueConst value);
size_t pz_strcspn(const char *text, const char *stop);
