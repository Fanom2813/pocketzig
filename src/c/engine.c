// QuickJS-ng as it is, and what its API does not have or is slow at.
#include "quickjs.c"

// This file reads what is private to QuickJS, and that changes without notice. With another version, first compare the
// structures and functions used here with those of the new quickjs.c, run the tests, and then change the numbers.
_Static_assert(QJS_VERSION_MAJOR == 0 && QJS_VERSION_MINOR == 19 && QJS_VERSION_PATCH == 0, "check src/c/engine.c against this version of QuickJS-ng");

static bool pz_untouched(JSValueConst object, JSValueConst sample, int owners)
{
    JSObject *p = JS_VALUE_GET_OBJ(object);
    // The layout tells the prototype and the properties with their flags.
    return JS_REF_COUNT(p) == owners && p->shape == JS_VALUE_GET_OBJ(sample)->shape &&
        p->extensible && !p->first_weak_ref;
}

bool pz_is_reusable(JSValueConst event, JSValueConst event_sample, JSValueConst record, JSValueConst record_sample)
{
    if (!pz_untouched(event, event_sample, 1) || !pz_untouched(record, record_sample, 2))
        return false;
    // The only property of the event.
    JSValue held = JS_VALUE_GET_OBJ(event)->prop[0].u.value;
    return JS_VALUE_GET_TAG(held) == JS_TAG_OBJECT && JS_VALUE_GET_OBJ(held) == JS_VALUE_GET_OBJ(record);
}

bool pz_global_is(JSContext *ctx, JSAtom name, JSValueConst object)
{
    JSProperty *property;
    JSShapeProperty *found = find_own_property(&property, JS_VALUE_GET_OBJ(ctx->global_obj), name);
    return found && (found->flags & JS_PROP_TMASK) == JS_PROP_NORMAL &&
        JS_VALUE_GET_TAG(property->u.value) == JS_TAG_OBJECT &&
        JS_VALUE_GET_OBJ(property->u.value) == JS_VALUE_GET_OBJ(object);
}

// The usual strings of scripts have one byte for each character. For them the methods below take many at once, where
// QuickJS goes one by one; all else goes to QuickJS.

static JSString *pz_narrow(JSValueConst value)
{
    if (JS_VALUE_GET_TAG(value) != JS_TAG_STRING || JS_VALUE_GET_STRING(value)->is_wide_char)
        return NULL;
    return JS_VALUE_GET_STRING(value);
}

static JSValue pz_change_case(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv, int to_lower)
{
    JSString *p = pz_narrow(this_val);
    if (p && p->len > 0) {
        const uint32_t length = p->len;
        JSString *changed = js_alloc_string(ctx, length, 0);
        if (!changed)
            return JS_EXCEPTION;
        const uint8_t *restrict from = str8(p);
        uint8_t *restrict to = str8(changed);
        const uint8_t first = to_lower ? 'A' : 'a';
        uint8_t all = 0;
        for (uint32_t i = 0; i < length; i++) {
            all |= from[i];
            to[i] = from[i] ^ ((uint8_t)(from[i] - first) < 26 ? 32 : 0);
        }
        to[length] = 0;
        if (all < 128)
            return JS_MKPTR(JS_TAG_STRING, changed);
        js_free_string(ctx->rt, changed);
    }
    return js_string_toLowerCase(ctx, this_val, argc, argv, to_lower);
}

static JSValue pz_split(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv)
{
    JSString *p = pz_narrow(this_val), *separator = pz_narrow(argv[0]);
    if (!p || !separator || separator->len == 0 || !JS_IsUndefined(argv[1]))
        return js_string_split(ctx, this_val, argc, argv);
    const uint8_t *text = str8(p), *end = text + p->len, *from, *found;
    uint32_t count = 1;
    for (from = text; (found = memmem(from, end - from, str8(separator), separator->len)); from = found + separator->len)
        count++;
    JSValue parts = js_allocate_fast_array(ctx, count);
    if (JS_IsException(parts))
        return parts;
    JSValue *values = JS_VALUE_GET_OBJ(parts)->u.array.u.values;
    from = text;
    for (uint32_t i = 0; i < count; i++, from = found + separator->len) {
        found = i + 1 < count ? memmem(from, end - from, str8(separator), separator->len) : end;
        values[i] = js_sub_string(ctx, p, from - text, found - text);
        if (JS_IsException(values[i])) {
            values[i] = JS_UNDEFINED;
            JS_FreeValue(ctx, parts);
            return JS_EXCEPTION;
        }
    }
    return parts;
}

// JSON of plain data. QuickJS makes a string for each name and index, and goes character by character. Nothing here runs
// a script or changes a value, so whatever is not plain data (or not valid) starts again in QuickJS: PZ_ASIDE.

enum { PZ_ASIDE = 1, PZ_DEPTH = 200, PZ_SLOTS = 64 };

// The first character from `p` that JSON text can not hold as it is.
static const uint8_t *pz_plain(const uint8_t *p, const uint8_t *end)
{
    while (end - p >= 32) {
        uint8_t odd = 0;
        for (int i = 0; i < 32; i++)
            odd |= (p[i] == '"') | (p[i] == '\\') | (p[i] < 32);
        if (odd)
            break;
        p += 32;
    }
    while (p < end && *p != '"' && *p != '\\' && *p >= 32)
        p++;
    return p;
}

static int pz_room(StringBuffer *b, uint32_t length)
{
    if (length > (uint32_t)(JS_STRING_LEN_MAX - b->len))
        return PZ_ASIDE;
    if ((uint32_t)(b->size - b->len) >= length)
        return 0;
    return string_buffer_realloc(b, b->len + length, 0);
}

static int pz_write_bytes(StringBuffer *b, const void *bytes, uint32_t length)
{
    int rc = pz_room(b, length);
    if (rc)
        return rc;
    memcpy(str8(b->str) + b->len, bytes, length);
    b->len += length;
    return 0;
}

static int pz_write_text(StringBuffer *b, JSString *text)
{
    static const char hex[] = "0123456789abcdef";
    if (text->is_wide_char)
        return PZ_ASIDE;
    const uint8_t *p = str8(text), *end = p + text->len;
    int rc = pz_write_bytes(b, "\"", 1);
    while (!rc) {
        const uint8_t *odd = pz_plain(p, end);
        rc = pz_write_bytes(b, p, odd - p);
        if (rc || odd == end)
            break;
        const uint8_t c = *odd;
        char escape[6] = { '\\', c, '0', '0', hex[c >> 4], hex[c & 15] };
        int length = 2;
        switch (c) {
        case '"': case '\\': break;
        case '\t': escape[1] = 't'; break;
        case '\r': escape[1] = 'r'; break;
        case '\n': escape[1] = 'n'; break;
        case '\b': escape[1] = 'b'; break;
        case '\f': escape[1] = 'f'; break;
        default: escape[1] = 'u'; length = 6;
        }
        rc = pz_write_bytes(b, escape, length);
        p = odd + 1;
    }
    return rc ? rc : pz_write_bytes(b, "\"", 1);
}

static int pz_write_value(JSContext *ctx, StringBuffer *b, JSValueConst value, int depth);

static int pz_write_object(JSContext *ctx, StringBuffer *b, JSObject *p, int depth)
{
    JSShape *shape = p->shape;
    if (shape->proto && shape->proto != JS_VALUE_GET_OBJ(ctx->class_proto[JS_CLASS_OBJECT]))
        return PZ_ASIDE;
    int rc = pz_write_bytes(b, "{", 1);
    bool more = false;
    for (int i = 0; !rc && i < shape->prop_count; i++) {
        const JSShapeProperty *property = &get_shape_prop(shape)[i];
        if (property->atom == JS_ATOM_NULL)
            continue;
        // Numbers come first, in their order.
        if (property->atom == JS_ATOM_toJSON || __JS_AtomIsTaggedInt(property->atom))
            return PZ_ASIDE;
        JSString *name = ctx->rt->atom_array[property->atom];
        if (name->atom_type != JS_ATOM_TYPE_STRING || !(property->flags & JS_PROP_ENUMERABLE))
            continue;
        if (name->is_wide_char || (name->len > 0 && is_digit(str8(name)[0])) || (property->flags & JS_PROP_TMASK) != JS_PROP_NORMAL)
            return PZ_ASIDE;
        JSValueConst value = p->prop[i].u.value;
        if (JS_IsUndefined(value))
            continue;
        if (more)
            rc = pz_write_bytes(b, ",", 1);
        more = true;
        if (!rc)
            rc = pz_write_text(b, name);
        if (!rc)
            rc = pz_write_bytes(b, ":", 1);
        if (!rc)
            rc = pz_write_value(ctx, b, value, depth + 1);
    }
    return rc ? rc : pz_write_bytes(b, "}", 1);
}

static int pz_write_array(JSContext *ctx, StringBuffer *b, JSObject *p, int depth)
{
    JSValue length = p->prop[0].u.value;
    if (!p->fast_array || p->shape->prop_count != 1 || p->shape->proto != JS_VALUE_GET_OBJ(ctx->class_proto[JS_CLASS_ARRAY]) ||
        JS_VALUE_GET_TAG(length) != JS_TAG_INT || (uint32_t)JS_VALUE_GET_INT(length) != p->u.array.count)
        return PZ_ASIDE;
    int rc = pz_write_bytes(b, "[", 1);
    for (uint32_t i = 0; !rc && i < p->u.array.count; i++) {
        if (i > 0)
            rc = pz_write_bytes(b, ",", 1);
        JSValueConst value = p->u.array.u.values[i];
        if (!rc)
            rc = pz_write_value(ctx, b, JS_IsUndefined(value) ? JS_NULL : value, depth + 1);
    }
    return rc ? rc : pz_write_bytes(b, "]", 1);
}

static int pz_write_value(JSContext *ctx, StringBuffer *b, JSValueConst value, int depth)
{
    char digits[128];
    switch (JS_VALUE_GET_NORM_TAG(value)) {
    case JS_TAG_NULL:
        return pz_write_bytes(b, "null", 4);
    case JS_TAG_BOOL:
        return JS_VALUE_GET_BOOL(value) ? pz_write_bytes(b, "true", 4) : pz_write_bytes(b, "false", 5);
    case JS_TAG_INT:
        return pz_write_bytes(b, digits, i64toa(digits, JS_VALUE_GET_INT(value)));
    case JS_TAG_FLOAT64: {
        const double number = JS_VALUE_GET_FLOAT64(value);
        JSDTOATempMem memory;
        // QuickJS and an answer of PocketBase write these differently.
        if (!isfinite(number) || (number == 0 && signbit(number)))
            return PZ_ASIDE;
        if (fabs(number) < 9007199254740992.0 && number == (double)(int64_t)number)
            return pz_write_bytes(b, digits, i64toa(digits, (int64_t)number));
        if (js_dtoa_max_len(number, 10, 0, JS_DTOA_FORMAT_FREE) >= (int)sizeof(digits))
            return PZ_ASIDE;
        return pz_write_bytes(b, digits, js_dtoa(digits, number, 10, 0, JS_DTOA_FORMAT_FREE, &memory));
    }
    case JS_TAG_STRING:
        return pz_write_text(b, JS_VALUE_GET_STRING(value));
    case JS_TAG_STRING_ROPE: {
        JSValue flat = JS_ToString(ctx, value);
        if (JS_IsException(flat))
            return -1;
        int rc = pz_write_text(b, JS_VALUE_GET_STRING(flat));
        JS_FreeValue(ctx, flat);
        return rc;
    }
    case JS_TAG_OBJECT: {
        // Data that holds itself gets here too.
        if (depth > PZ_DEPTH || js_check_stack_overflow(ctx->rt, 1024))
            return PZ_ASIDE;
        JSObject *p = JS_VALUE_GET_OBJ(value);
        if (p->class_id == JS_CLASS_OBJECT)
            return pz_write_object(ctx, b, p, depth);
        if (p->class_id == JS_CLASS_ARRAY)
            return pz_write_array(ctx, b, p, depth);
        return PZ_ASIDE;
    }
    default:
        return PZ_ASIDE;
    }
}

JSValue pz_json_text(JSContext *ctx, JSValueConst value)
{
    JSObject *object = JS_VALUE_GET_OBJ(ctx->class_proto[JS_CLASS_OBJECT]), *array = JS_VALUE_GET_OBJ(ctx->class_proto[JS_CLASS_ARRAY]);
    if (!JS_IsObject(value) || array->shape->proto != object || find_own_property1(object, JS_ATOM_toJSON) || find_own_property1(array, JS_ATOM_toJSON))
        return JS_UNDEFINED;
    StringBuffer b;
    if (string_buffer_init(ctx, &b, 256))
        return JS_EXCEPTION;
    int rc = pz_write_value(ctx, &b, value, 0);
    if (rc == 0)
        return string_buffer_end(&b);
    string_buffer_free(&b);
    return rc < 0 ? JS_EXCEPTION : JS_UNDEFINED;
}

static JSValue pz_json_stringify(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv)
{
    if ((JS_IsUndefined(argv[1]) || JS_IsNull(argv[1])) && (JS_IsUndefined(argv[2]) || JS_IsNull(argv[2]))) {
        JSValue text = pz_json_text(ctx, argv[0]);
        if (!JS_IsUndefined(text))
            return text;
    }
    return js_json_stringify(ctx, this_val, argc, argv);
}

typedef struct {
    JSContext *ctx;
    const uint8_t *p, *end;
    // The values of the lists and objects that are not finished.
    JSValue *values;
    uint32_t count, room;
    // The layout of the last object at each place (by the way to it, some share one). The next has mostly the same names.
    JSShape *shapes[PZ_SLOTS];
} PzReader;

static int pz_read_value(PzReader *r, uint32_t slot, int depth, JSValue *out);

static void pz_drop(PzReader *r, uint32_t to)
{
    while (r->count > to)
        JS_FreeValue(r->ctx, r->values[--r->count]);
}

// Takes the value, also when it fails.
static int pz_keep(PzReader *r, JSValue value)
{
    if (r->count == r->room) {
        const uint32_t room = r->room ? r->room * 2 : 64;
        JSValue *values = js_realloc(r->ctx, r->values, room * sizeof(JSValue));
        if (!values) {
            JS_FreeValue(r->ctx, value);
            return -1;
        }
        r->values = values;
        r->room = room;
    }
    r->values[r->count++] = value;
    return 0;
}

// The next character that is not white space, or 0 at the end.
static inline uint8_t pz_next(PzReader *r)
{
    while (r->p < r->end && (*r->p == ' ' || *r->p == '\n' || *r->p == '\t' || *r->p == '\r'))
        r->p++;
    return r->p < r->end ? *r->p : 0;
}

// From behind the first quote to behind the last.
static int pz_read_text(PzReader *r, JSValue *out)
{
    const uint8_t *odd = pz_plain(r->p, r->end);
    if (odd == r->end)
        return PZ_ASIDE;
    if (*odd == '"') {
        *out = js_new_string8_len(r->ctx, (const char *)r->p, odd - r->p);
        r->p = odd + 1;
        return JS_IsException(*out) ? -1 : 0;
    }
    StringBuffer b;
    if (string_buffer_init(r->ctx, &b, odd - r->p + 32))
        return -1;
    for (;; odd = pz_plain(r->p, r->end)) {
        // An error stays in the buffer until its end.
        string_buffer_write8(&b, r->p, odd - r->p);
        if (odd < r->end && *odd == '"')
            break;
        if (r->end - odd < 2 || *odd != '\\')
            goto aside;
        uint32_t c = odd[1];
        r->p = odd + 2;
        switch (c) {
        case '"': case '\\': case '/': break;
        case 'b': c = '\b'; break;
        case 'f': c = '\f'; break;
        case 'n': c = '\n'; break;
        case 'r': c = '\r'; break;
        case 't': c = '\t'; break;
        case 'u':
            if (r->end - r->p < 4)
                goto aside;
            c = 0;
            for (int i = 0; i < 4; i++) {
                const int digit = from_hex(*r->p++);
                if (digit < 0)
                    goto aside;
                c = c << 4 | digit;
            }
            break;
        default:
            goto aside;
        }
        string_buffer_putc16(&b, c);
    }
    r->p = odd + 1;
    *out = string_buffer_end(&b);
    return JS_IsException(*out) ? -1 : 0;
aside:
    if (b.error_status)
        return -1;
    string_buffer_free(&b);
    return PZ_ASIDE;
}

static int pz_read_number(PzReader *r, JSValue *out)
{
    static const double powers[] = { 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18 };
    const uint8_t *start = r->p, *p = start, *end = r->end;
    const bool negative = *p == '-';
    p += negative;
    const uint8_t *digits = p;
    uint64_t number = 0; // wraps when there are too many digits, and is not used then
    while (p < end && is_digit(*p))
        number = number * 10 + (*p++ - '0');
    if (p == digits || (*digits == '0' && p - digits > 1))
        return PZ_ASIDE;
    int count = p - digits, decimals = 0;
    if (p < end && *p == '.') {
        const uint8_t *point = p++;
        while (p < end && is_digit(*p))
            number = number * 10 + (*p++ - '0');
        decimals = p - point - 1;
        if (decimals == 0)
            return PZ_ASIDE;
        count += decimals;
    }
    bool exact = count <= 18 && number <= 9007199254740992;
    if (p < end && (*p == 'e' || *p == 'E')) {
        exact = false;
        p++;
        if (p < end && (*p == '+' || *p == '-'))
            p++;
        if (p == end || !is_digit(*p))
            return PZ_ASIDE;
        while (p < end && is_digit(*p))
            p++;
    }
    r->p = p;
    if (exact && decimals == 0 && number <= INT32_MAX && (number > 0 || !negative)) {
        *out = js_int32(negative ? -(int32_t)number : (int32_t)number);
    } else if (exact) {
        // Both are exact, so the division rounds as reading the text would.
        const double value = (double)number / powers[decimals];
        *out = js_float64(negative ? -value : value);
    } else {
        char text[64]; // ends with 0, which the string may not
        if (p - start >= (ptrdiff_t)sizeof(text))
            return PZ_ASIDE;
        memcpy(text, start, p - start);
        text[p - start] = 0;
        *out = js_float64(strtod(text, NULL));
    }
    return 0;
}

// An object of the first `count` names of `shape` and the values from `base` on.
static JSValue pz_start_object(PzReader *r, JSShape *shape, uint32_t base, uint32_t count)
{
    JSValue object = JS_NewObject(r->ctx);
    for (uint32_t i = 0; i < count && !JS_IsException(object); i++) {
        JSValue value = r->values[base + i];
        r->values[base + i] = JS_UNDEFINED;
        if (JS_DefinePropertyValue(r->ctx, object, get_shape_prop(shape)[i].atom, value, JS_PROP_C_W_E) < 0) {
            JS_FreeValue(r->ctx, object);
            object = JS_EXCEPTION;
        }
    }
    pz_drop(r, base);
    return object;
}

static void pz_remember(PzReader *r, uint32_t slot, JSValueConst object)
{
    JSShape *shape = JS_VALUE_GET_OBJ(object)->shape;
    if (r->shapes[slot] == shape)
        return;
    for (int i = 0; i < shape->prop_count; i++) {
        const JSAtom atom = get_shape_prop(shape)[i].atom;
        if (__JS_AtomIsTaggedInt(atom))
            return;
        JSString *name = r->ctx->rt->atom_array[atom];
        // The names are compared with the text as it is.
        if (name->is_wide_char || pz_plain(str8(name), str8(name) + name->len) != str8(name) + name->len)
            return;
    }
    if (r->shapes[slot])
        js_free_shape(r->ctx->rt, r->shapes[slot]);
    r->shapes[slot] = js_dup_shape(shape);
}

static int pz_read_object(PzReader *r, uint32_t slot, int depth, JSValue *out)
{
    JSContext *ctx = r->ctx;
    // Held: a value may put another in its slot.
    JSShape *shape = r->shapes[slot] ? js_dup_shape(r->shapes[slot]) : NULL;
    const uint32_t base = r->count;
    JSValue object = JS_UNDEFINED; // only when the names are not those of `shape`
    uint32_t n = 0;
    int rc = PZ_ASIDE;
    uint8_t c = pz_next(r);
    if (c == '}') {
        object = JS_NewObject(ctx);
        rc = JS_IsException(object) ? -1 : 0;
        r->p++;
        goto done;
    }
    for (;;) {
        JSAtom atom = JS_ATOM_NULL;
        if (c != '"')
            goto done;
        r->p++;
        if (JS_IsUndefined(object)) {
            if (shape && n < (uint32_t)shape->prop_count) {
                JSString *name = ctx->rt->atom_array[get_shape_prop(shape)[n].atom];
                if (r->end - r->p > name->len && r->p[name->len] == '"' && !memcmp(r->p, str8(name), name->len)) {
                    atom = JS_DupAtom(ctx, get_shape_prop(shape)[n].atom);
                    r->p += name->len + 1;
                }
            }
            if (atom == JS_ATOM_NULL) {
                object = pz_start_object(r, shape, base, n);
                if (JS_IsException(object)) {
                    rc = -1;
                    goto done;
                }
            }
        }
        if (atom == JS_ATOM_NULL) {
            JSValue name;
            if ((rc = pz_read_text(r, &name)))
                goto done;
            atom = JS_ValueToAtom(ctx, name);
            JS_FreeValue(ctx, name);
            rc = -1;
            if (atom == JS_ATOM_NULL)
                goto done;
        }
        JSValue value;
        rc = PZ_ASIDE;
        if (pz_next(r) == ':') {
            r->p++;
            rc = pz_read_value(r, (slot * 31 + n + 1) % PZ_SLOTS, depth + 1, &value);
        }
        if (!rc)
            rc = JS_IsUndefined(object) ? pz_keep(r, value) : JS_DefinePropertyValue(ctx, object, atom, value, JS_PROP_C_W_E) < 0 ? -1 : 0;
        JS_FreeAtom(ctx, atom);
        if (rc)
            goto done;
        n++;
        rc = PZ_ASIDE;
        c = pz_next(r);
        if (c != ',' && c != '}')
            goto done;
        r->p++;
        if (c == '}')
            break;
        c = pz_next(r);
    }
    rc = 0;
    if (!JS_IsUndefined(object)) {
        pz_remember(r, slot, object);
    } else if (n == (uint32_t)shape->prop_count) {
        object = JS_NewObjectFromShape(ctx, js_dup_shape(shape), JS_CLASS_OBJECT, NULL);
        if (JS_IsException(object)) {
            rc = -1;
        } else {
            for (uint32_t i = 0; i < n; i++)
                JS_VALUE_GET_OBJ(object)->prop[i].u.value = r->values[base + i];
            r->count = base;
        }
    } else {
        object = pz_start_object(r, shape, base, n);
        rc = JS_IsException(object) ? -1 : 0;
    }
done:
    if (shape)
        js_free_shape(ctx->rt, shape);
    if (rc) {
        pz_drop(r, base);
        JS_FreeValue(ctx, object);
    } else {
        *out = object;
    }
    return rc;
}

static int pz_read_array(PzReader *r, uint32_t slot, int depth, JSValue *out)
{
    const uint32_t base = r->count;
    int rc = 0;
    if (pz_next(r) == ']') {
        r->p++;
    } else {
        for (;;) {
            JSValue value;
            if ((rc = pz_read_value(r, (slot * 31 + 17) % PZ_SLOTS, depth + 1, &value)) || (rc = pz_keep(r, value)))
                break;
            const uint8_t c = pz_next(r);
            rc = c == ',' || c == ']' ? 0 : PZ_ASIDE;
            if (rc)
                break;
            r->p++;
            if (c == ']')
                break;
        }
    }
    const uint32_t count = r->count - base;
    if (!rc) {
        *out = js_allocate_fast_array(r->ctx, count);
        if (JS_IsException(*out))
            rc = -1;
    }
    if (rc) {
        pz_drop(r, base);
    } else if (count > 0) {
        memcpy(JS_VALUE_GET_OBJ(*out)->u.array.u.values, r->values + base, count * sizeof(JSValue));
        r->count = base;
    }
    return rc;
}

static int pz_read_value(PzReader *r, uint32_t slot, int depth, JSValue *out)
{
    const uint8_t c = pz_next(r);
    if (c == '{' || c == '[') {
        if (depth > PZ_DEPTH || js_check_stack_overflow(r->ctx->rt, 1024))
            return PZ_ASIDE;
        r->p++;
        return c == '{' ? pz_read_object(r, slot, depth, out) : pz_read_array(r, slot, depth, out);
    }
    if (c == '"') {
        r->p++;
        return pz_read_text(r, out);
    }
    if (c == '-' || is_digit(c))
        return pz_read_number(r, out);
    if (c == 't' && r->end - r->p >= 4 && !memcmp(r->p, "true", 4)) {
        r->p += 4;
        *out = JS_TRUE;
        return 0;
    }
    if (c == 'f' && r->end - r->p >= 5 && !memcmp(r->p, "false", 5)) {
        r->p += 5;
        *out = JS_FALSE;
        return 0;
    }
    if (c == 'n' && r->end - r->p >= 4 && !memcmp(r->p, "null", 4)) {
        r->p += 4;
        *out = JS_NULL;
        return 0;
    }
    return PZ_ASIDE;
}

static JSValue pz_json_parse(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv)
{
    JSString *text = pz_narrow(argv[0]);
    if (!text || JS_IsFunction(ctx, argv[1]))
        return js_json_parse(ctx, this_val, argc, argv);
    PzReader r = { .ctx = ctx, .p = str8(text), .end = str8(text) + text->len };
    JSValue value;
    int rc = pz_read_value(&r, 0, 0, &value);
    if (!rc && (pz_next(&r) || r.p < r.end)) {
        JS_FreeValue(ctx, value);
        rc = PZ_ASIDE;
    }
    js_free(ctx, r.values);
    for (int i = 0; i < PZ_SLOTS; i++) {
        if (r.shapes[i])
            js_free_shape(ctx->rt, r.shapes[i]);
    }
    if (rc == PZ_ASIDE)
        return js_json_parse(ctx, this_val, argc, argv);
    return rc ? JS_EXCEPTION : value;
}

static bool pz_add_json(JSContext *ctx)
{
    const int flags = JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE;
    JSValue json = JS_GetPropertyStr(ctx, ctx->global_obj, "JSON");
    bool ok = JS_IsObject(json);
    if (ok) {
        JSValue parse = JS_NewCFunction(ctx, pz_json_parse, "parse", 2), stringify = JS_NewCFunction(ctx, pz_json_stringify, "stringify", 3);
        ok = JS_DefinePropertyValueStr(ctx, json, "parse", parse, flags) >= 0;
        ok = JS_DefinePropertyValueStr(ctx, json, "stringify", stringify, flags) >= 0 && ok;
    }
    JS_FreeValue(ctx, json);
    return ok;
}

bool pz_add_methods(JSContext *ctx)
{
    static const struct { const char *name; int to_lower; } cases[] = {
        { "toLowerCase", 1 }, { "toUpperCase", 0 }, { "toLocaleLowerCase", 1 }, { "toLocaleUpperCase", 0 },
    };
    const int flags = JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE;
    JSValueConst prototype = ctx->class_proto[JS_CLASS_STRING];
    for (int i = 0; i < 4; i++) {
        JSValue method = JS_NewCFunctionMagic(ctx, pz_change_case, cases[i].name, 0, JS_CFUNC_generic_magic, cases[i].to_lower);
        if (JS_IsException(method) || JS_DefinePropertyValueStr(ctx, prototype, cases[i].name, method, flags) < 0)
            return false;
    }
    JSValue method = JS_NewCFunction(ctx, pz_split, "split", 2);
    return !JS_IsException(method) && JS_DefinePropertyValueStr(ctx, prototype, "split", method, flags) >= 0 && pz_add_json(ctx);
}
