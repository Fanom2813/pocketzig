// QuickJS-ng as it is, and what its API does not have or is slow at.
#include "quickjs.c"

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

bool pz_add_string_methods(JSContext *ctx)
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
    return !JS_IsException(method) && JS_DefinePropertyValueStr(ctx, prototype, "split", method, flags) >= 0;
}
