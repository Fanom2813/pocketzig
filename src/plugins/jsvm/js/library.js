// Partial port of: plugins/jsvm/binds.go (the parts that are plain script: DynamicModel, arrayOf, unmarshal, the
// collection and field objects, $dbx, the query builder and $filepath). `n` has the parts written in Zig.
(function (n) {
    "use strict"
    const hidden = (object, values) => {
        for (const [name, value] of Object.entries(values)) Object.defineProperty(object, name, { value, writable: true, configurable: true })
        return object
    }
    const plainCopy = (value) => JSON.parse(JSON.stringify(value))

    class Context {
        #parent
        #key
        #value
        constructor(parent, key, value) {
            if (parent instanceof Context) this.#parent = parent
            this.#key = key
            this.#value = value
        }
        value(key) { return key != null && key === this.#key ? this.#value : this.#parent?.value(key) ?? null }
        deadline() { return this.#parent?.deadline() ?? [null, false] }
        err() { return this.#parent?.err() ?? null }
    }
    class TimeoutContext extends Context {
        #end
        #error
        constructor(seconds, parent) {
            super(parent)
            if (!Number.isFinite(seconds)) throw new Error("ContextWithTimeout first argument must be a valid duration number in seconds")
            const [limit, ok] = super.deadline()
            const end = new DateTime().add(Math.trunc(seconds) * 1e9)
            this.#end = ok && limit.before(end) ? limit : end
        }
        deadline() { return [this.#end, true] }
        cancel() { this.#error ??= this.err() ?? new Error("context canceled") }
        err() {
            return this.#error ?? super.err() ?? (Date.now() >= this.#end.unixMilli() ? new Error("context deadline exceeded") : null)
        }
    }

    const stringify = globalThis.toString
    function toBytes(value, limit) {
        const raw = n.read(value, limit)
        if (raw !== undefined) return Array.from(new Uint8Array(raw))
        if (Array.isArray(value)) return Array.from(Uint8Array.from(value))
        if (ArrayBuffer.isView(value)) return Array.from(new Uint8Array(value.buffer, value.byteOffset, value.byteLength))
        return Array.from(new Uint8Array(value instanceof ArrayBuffer ? value : n.encode(stringify(value))))
    }
    function readerToString(reader, limit) {
        const bytes = n.read(reader, limit)
        if (bytes !== undefined) return stringify(bytes)
        if (typeof reader !== "string") throw new TypeError("expected reader")
        return stringify(new Uint8Array(n.encode(reader)).subarray(0, Math.max(0, limit || 16 << 20)))
    }
    Object.assign(globalThis, {
        Context, TimeoutContext, toBytes, readerToString,
        SubscriptionMessage: class SubscriptionMessage {
            constructor(data) { this.name = data?.name ?? ""; this.data = toBytes(data?.data) }
        },
        MailerMessage: class MailerMessage {
            constructor(data) {
                Object.assign(this, { from: {}, to: [], bcc: [], cc: [], subject: "", html: "", text: "",
                    headers: {}, attachments: {}, inlineAttachments: {} }, data)
            }
            toJSON() {
                const address = a => ({ Name: a.name ?? "", Address: a.address ?? "" })
                return { ...this, from: address(this.from), to: this.to.map(address), bcc: this.bcc.map(address), cc: this.cc.map(address) }
            }
        },
        Command: class Command { constructor(data) { Object.assign(this, data) } },
    })

    class AppleClientSecretCreateForm {
        #app
        clientId = ""
        teamId = ""
        keyId = ""
        privateKey = ""
        duration = 0
        constructor(app) { this.#app = app }
        validate() {
            if (!this.clientId) throw new Error("clientId: cannot be blank.")
            for (const field of ["teamId", "keyId"]) {
                if (this[field].length !== 10) throw new Error(field + ": the length must be exactly 10.")
            }
            if (!/-----BEGIN PRIVATE KEY-----[\s\S]+-----END PRIVATE KEY-----/.test(this.privateKey)) throw new Error("privateKey: must be in a valid format.")
            if (!(this.duration >= 1 && this.duration <= 15777000)) throw new Error("duration: must be between 1 and 15777000.")
        }
        submit() {
            this.validate()
            return n.appleSecret(this.#app, this.clientId, this.teamId, this.keyId, this.privateKey, this.duration)
        }
    }
    class TestS3FilesystemForm {
        #app
        filesystem = ""
        constructor(app) { this.#app = app }
        validate() {
            if (!this.filesystem) throw new Error("filesystem: cannot be blank.")
            if (!["storage", "backups"].includes(this.filesystem)) throw new Error("filesystem: must be a valid value.")
        }
        submit() { this.validate(); n.testStorage(this.#app, this.filesystem === "backups") }
    }
    class TestEmailSendForm {
        #app
        collection = ""
        email = ""
        template = ""
        constructor(app) { this.#app = app }
        #run(submit) {
            if (!["verification", "password-reset", "email-change", "otp", "login-alert"].includes(this.template)) throw new Error("template: must be a valid value.")
            n.testMail(this.#app, this.collection, this.email, this.template, submit)
        }
        validate() { this.#run(false) }
        submit() { this.#run(true) }
    }
    class RecordUpsertForm {
        #app
        #record
        #access = 0
        #password = ""
        #confirm = ""
        #old = ""
        constructor(app, record) { this.#app = app; this.#record = record }
        setApp(app) { this.#app = app }
        setRecord(record) { this.#record = record }
        resetAccess() { this.#access = 0 }
        grantManagerAccess() { this.#access = 1 }
        grantSuperuserAccess() { this.#access = 2 }
        hasManageAccess() { return this.#access !== 0 }
        load(data) {
            const r = this.#record, auth = r.collection().isAuth()
            for (const [key, value] of Object.entries(data)) {
                if (key === "expand") continue
                if (auth) {
                    if (key === "password") this.#password = String(value ?? "")
                    if (key === "passwordConfirm") { this.#confirm = String(value ?? ""); continue }
                    if (key === "oldPassword") { this.#old = String(value ?? ""); continue }
                }
                const field = r.setIfFieldExists(key, value)
                if (this.#access !== 2 && field?.hidden && !(auth && field.name === "password"))
                    r.setRaw(field.name, r.original().getRaw(field.name))
            }
        }
        drySubmit(callback) { n.drySubmit(this.#app, this.#record, callback) }
        submit() {
            const r = this.#record
            if (r.collection().isAuth()) {
                const original = r.original(), fresh = r.isNew(), manage = this.hasManageAccess()
                if (!manage && !fresh && r.email() !== original.email()) throw new Error("email: Values don't match.")
                if (!manage && r.verified() !== original.verified()) throw new Error("verified: Values don't match.")
                const plain = r.getString("password")
                if (!plain || plain === this.#password) {
                    if (!this.#password && (fresh || this.#confirm || this.#old)) throw new Error("password: cannot be blank.")
                    if (!this.#confirm && (fresh || this.#password || this.#old)) throw new Error("passwordConfirm: cannot be blank.")
                    if (this.#confirm !== this.#password) throw new Error("passwordConfirm: Values don't match.")
                    if (!fresh && !manage && this.#password && (!this.#old || !original.validatePassword(this.#old))) throw new Error("oldPassword: Missing or invalid old password.")
                }
            }
            this.#app.save(r)
        }
    }
    Object.assign(globalThis, { AppleClientSecretCreateForm, TestS3FilesystemForm, TestEmailSendForm, RecordUpsertForm })

    // Fields.

    const fieldTypes = {
        number: "NumberField", bool: "BoolField", text: "TextField", url: "URLField", email: "EmailField",
        editor: "EditorField", password: "PasswordField", date: "DateField", autodate: "AutodateField",
        json: "JSONField", relation: "RelationField", select: "SelectField", file: "FileField", geoPoint: "GeoPointField",
    }
    const fieldClasses = {}
    class Field {
        constructor(data) {
            if (new.target !== Field) return
            const type = data && data.type
            if (!fieldClasses[type]) throw new Error("unknown or missing field type: " + type)
            return new fieldClasses[type](data)
        }
        type() { return this.__type }
        getId() { return this.id }
        setId(id) { this.id = id }
        getName() { return this.name }
        setName(name) { this.name = name }
        getSystem() { return this.system }
        setSystem(system) { this.system = system }
        getHidden() { return this.hidden }
        setHidden(value) { this.hidden = value }
        toJSON() { return { ...this, type: this.__type } }
    }
    const loadField = (field, type, data) => {
        const { type: _, ...rest } = JSON.parse(n.field(type, data))
        hidden(field, { __type: type })
        return Object.assign(field, rest)
    }
    for (const [type, name] of Object.entries(fieldTypes)) {
        fieldClasses[type] = { [name]: class extends Field { constructor(data) { super(); loadField(this, type, data ?? {}) } } }[name]
        globalThis[name] = fieldClasses[type]
    }
    const asField = (value) => value instanceof Field ? value : new Field(value)

    class FieldsList extends Array {
        static get [Symbol.species]() { return Array }
        constructor(fields) {
            super()
            for (const field of fields ?? []) this.add(field)
        }
        getById(id) { return this.find((f) => f.id === id) ?? null }
        getByName(name) { return this.find((f) => f.name === name) ?? null }
        fieldNames() { return this.map((f) => f.name) }
        asMap() { return Object.fromEntries(this.map((f) => [f.name, f])) }
        removeById(id) { const i = this.findIndex((f) => f.id === id); if (i >= 0) this.splice(i, 1) }
        removeByName(name) { const i = this.findIndex((f) => f.name === name); if (i >= 0) this.splice(i, 1) }
        add(...fields) { for (const field of fields) this.__insert(null, asField(field)) }
        addAt(position, ...fields) {
            const total = this.length
            fields.forEach((field, i) => this.__insert(position < 0 ? null : Math.min(position, total) + i, asField(field)))
        }
        addMarshaledJSON(raw) { this.add(...[].concat(JSON.parse(String(raw) || "[]"))) }
        addMarshaledJSONAt(position, raw) { this.addAt(position, ...[].concat(JSON.parse(String(raw) || "[]"))) }
        clone() { return new FieldsList(plainCopy(this)) }
        // Replaces the field with the same id, or without an id the one with the same name; else appends.
        __insert(position, field) {
            let at = Math.min(position ?? this.length, this.length)
            const byName = !field.id
            if (byName) {
                const base = field.__type + n.crc32(field.name)
                let id = base
                for (let i = 2; i < 1000 && this.getById(id); i++) id = base + i
                field.id = id
            }
            for (let i = 0; i < this.length; i++) {
                const old = this[i]
                if (byName) {
                    if (!field.name || old.name !== field.name) continue
                    field.id = old.id
                } else if (old.id !== field.id) continue
                if (position === null) { this[i] = field; return }
                this.splice(i, 1)
                at = Math.min(at, this.length)
                break
            }
            this.splice(at, 0, field)
        }
    }

    // Collections: the JSON of the API, read from the app's collection when first needed.

    const shortKeys = ["id", "name", "type", "system"]
    const keys = ["fields", "indexes", "listRule", "viewRule", "createRule", "updateRule", "deleteRule", "created", "updated",
        "authRule", "manageRule", "authAlert", "oauth2", "passwordAuth", "mfa", "otp", "authToken", "passwordResetToken",
        "emailChangeToken", "verificationToken", "fileToken", "verificationTemplate", "resetPasswordTemplate",
        "confirmEmailChangeTemplate", "viewQuery"]
    const own = (object, name, value) => Object.defineProperty(object, name, { value, writable: true, enumerable: true, configurable: true })
    const fill = (collection, data) => {
        for (const [name, value] of Object.entries(data)) own(collection, name, name === "fields" ? new FieldsList(value) : value)
        return collection
    }
    const load = (collection) => {
        if (!collection.__loaded) {
            collection.__loaded = true
            fill(collection, JSON.parse(n.collectionJson(collection.__ref)))
        }
        return collection
    }
    const emptyCollection = () => hidden(Object.create(Collection.prototype), { __ref: null, __saved: "", __loaded: false })
    // What the input names stays as given: the answer of the API leaves secrets out.
    const merge = (target, source) => {
        for (const [name, value] of Object.entries(source)) {
            if (value !== null && typeof value === "object" && !Array.isArray(value) && target[name] !== null && typeof target[name] === "object") merge(target[name], value)
            else if (!(name in target)) target[name] = value
        }
        return target
    }
    class Collection {
        constructor(data) {
            const input = data ? plainCopy(data) : {}
            const made = merge(JSON.parse(n.newCollection(input)), input)
            const collection = fill(emptyCollection(), made)
            collection.__loaded = true
            return collection
        }
        addIndex(name, unique, columns, where) { this.indexes = n.collectionIndex(this.name, this.indexes, "add", name, unique, columns, where) }
        removeIndex(name) { this.indexes = n.collectionIndex(this.name, this.indexes, "remove", name) }
        getIndex(name) { return n.collectionIndex(this.name, this.indexes, "get", name) }
        integrityChecks(enable) { hidden(this, { __integrityChecks: !!enable }) }
        tableName() { return "_collections" }
        baseFilesPath() { return this.id }
        string() { return n.collectionBytes(this, true) }
        marshalJSON() { return n.collectionBytes(this, false) }
        unmarshalJSON(bytes) { fill(this, JSON.parse(n.collectionRead(this, bytes))) }
        isBase() { return this.type === "base" }
        isAuth() { return this.type === "auth" }
        isView() { return this.type === "view" }
        toJSON() { return { ...load(this) } }
    }
    for (const name of shortKeys.concat(keys)) {
        Object.defineProperty(Collection.prototype, name, {
            configurable: true,
            get() {
                if (!this.__loaded && shortKeys.includes(name)) return n.collectionKey(this.__ref, name)
                load(this)
                return Object.hasOwn(this, name) ? this[name] : undefined
            },
            set(value) {
                load(this)
                own(this, name, value)
            },
        })
    }
    hidden(globalThis, {
        __pbField: (text) => new Field(JSON.parse(text)),
        __pbCollection: (ref, saved) => hidden(emptyCollection(), { __ref: ref, __saved: saved }),
        // After a save, the object shows what was written.
        __pbSaved: (collection, ref, saved) => {
            for (const name of Object.keys(collection)) delete collection[name]
            hidden(collection, { __ref: ref, __saved: saved, __loaded: false })
        },
    })

    // DynamicModel.

    const nullable = (kind) => () => ({ __null: kind })
    const nulls = {
        nullString: "string", nullFloat: "float", nullInt: "int", nullBool: "bool", nullArray: "array", nullObject: "object",
    }
    const jsonMap = { get(key) { return this[key] ?? null }, set(key, value) { this[key] = value } }
    const newMap = (values) => Object.assign(Object.create(hidden({}, jsonMap)), values)
    const convert = (kind, nullAllowed, value, name) => {
        if (value === null) {
            if (nullAllowed) return null
            if (kind === "array") return []
            if (kind === "object") return newMap({})
            throw new Error("sql: Scan error on column " + name + ": converting NULL to " + kind + " is unsupported")
        }
        switch (kind) {
            case "string": return typeof value === "string" ? value : String(value)
            case "bool": return value === true || value === 1 || value === "1" || value === "true"
            case "int":
            case "float": {
                const number = Number(value)
                if (value === "" || Number.isNaN(number) || kind === "int" && !Number.isInteger(number)) throw new Error("sql: Scan error on column " + name + ": invalid " + kind)
                return number
            }
            case "array": return typeof value === "string" ? JSON.parse(value || "[]") : value
            default: return newMap(typeof value === "string" ? JSON.parse(value || "{}") : value)
        }
    }
    const kindOf = (value) => {
        if (value !== null && typeof value === "object" && value.__null) return [value.__null, true]
        if (Array.isArray(value)) return ["array", false]
        switch (typeof value) {
            case "string": return ["string", false]
            case "boolean": return ["bool", false]
            case "number": return [Number.isInteger(value) && !Object.is(value, -0) ? "int" : "float", false]
            default: return ["object", false]
        }
    }
    class DynamicModel {
        constructor(shape) {
            if (!shape || !Object.keys(shape).length) throw new Error("[DynamicModel] missing shape data")
            const kinds = {}
            for (const key of Object.keys(shape).sort()) {
                const [kind, nullAllowed] = kinds[key] = kindOf(shape[key])
                this[key] = nullAllowed ? null
                    : kind === "array" ? plainCopy(shape[key])
                    : kind === "object" ? newMap(plainCopy(shape[key] ?? {}))
                    : kind === "int" || kind === "float" ? shape[key] + 0
                    : shape[key]
            }
            hidden(this, { __shape: shape, __kinds: kinds })
        }
    }
    const assign = (model, values) => {
        if (model instanceof DynamicModel) {
            for (const [name, value] of Object.entries(values)) {
                if (model.__kinds[name]) model[name] = convert(...model.__kinds[name], value, name)
            }
        } else if (typeof model.load === "function") model.load(values)
        else Object.assign(model, values)
        return model
    }
    const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
    const overlay = (target, source) => {
        for (const [name, value] of Object.entries(source)) {
            if (isObject(value) && isObject(target[name])) overlay(target[name], value)
            else target[name] = value
        }
    }
    const arrayOf = (model) => hidden([], { __model: model })
    const unmarshal = (data, target) => {
        if (target instanceof Collection) {
            load(target)
            for (const [name, value] of Object.entries(plainCopy(data))) {
                // Go unmarshals into the struct: what an object of options does not name stays.
                if (isObject(value) && isObject(target[name])) overlay(target[name], value)
                else own(target, name, name === "fields" ? new FieldsList(value) : value)
            }
        } else assign(target, plainCopy(data))
    }

    // $dbx.

    class Expression {
        constructor(kind, values) { Object.assign(this, { kind }, values) }
        build(db, params) {
            const [sql, made] = n.build(this)
            if (params) Object.assign(params, made)
            return sql
        }
    }
    class LikeExpression extends Expression {
        match(left, right) { this.left = left; this.right = right; return this }
        escape(...pairs) { this.pairs = pairs; return this }
    }
    const like = (negate, either) => (column, ...values) =>
        new LikeExpression("like", { column, values, operator: negate ? "NOT LIKE" : "LIKE", either, left: true, right: true })
    const oneOf = (negate) => (column, ...values) => new Expression("in", { column, values, negate })
    const exists = (negate) => (expression) => new Expression("exists", { expression, negate })
    const between = (negate) => (column, from, to) => new Expression("between", { column, from, to, negate })
    const joined = (kind) => (...list) => new Expression(kind, { list })
    const $dbx = {
        exp: (sql, params) => new Expression("raw", { sql, params: params ?? {} }),
        hashExp: (data) => new Expression("hash", { data }),
        not: (expression) => new Expression("not", { expression }),
        and: joined("and"),
        or: joined("or"),
        in: oneOf(false),
        notIn: oneOf(true),
        like: like(false, false),
        orLike: like(false, true),
        notLike: like(true, false),
        orNotLike: like(true, true),
        exists: exists(false),
        notExists: exists(true),
        between: between(false),
        notBetween: between(true),
    }

    // The query builder.

    class Query {
        constructor(app, spec) { hidden(this, { __app: app, __spec: spec }) }
        bind(params) { Object.assign(this.__spec.params, params); return this }
        execute() {
            const [rowsAffected, lastInsertId] = n.query(this.__app, this.__spec, "execute")
            return { rowsAffected: () => rowsAffected, lastInsertId: () => lastInsertId }
        }
        __rows(mode) { return n.query(this.__app, this.__spec, mode) }
        one(model) {
            if (this.__spec.records) return n.query(this.__app, this.__spec, "record", model)
            const [columns, rows] = this.__rows("one")
            return assign(model, Object.fromEntries(columns.map((name, i) => [name, rows[0][i]])))
        }
        all(out) {
            if (this.__spec.records) {
                out.length = 0
                out.push(...n.query(this.__app, this.__spec, "records"))
                return out
            }
            const [columns, rows] = this.__rows("all")
            out.length = 0
            for (const row of rows) {
                const model = out.__model instanceof DynamicModel ? new DynamicModel(out.__model.__shape) : {}
                out.push(assign(model, Object.fromEntries(columns.map((name, i) => [name, row[i]]))))
            }
            return out
        }
        column(out) {
            const [, rows] = this.__rows("all")
            out.length = 0
            out.push(...rows.map((row) => row[0]))
            return out
        }
        row(...values) {
            const [, rows] = this.__rows("one")
            values.forEach((value, i) => { if (value && typeof value === "object") value.value = rows[0][i] })
            return rows[0]
        }
        build() { return this }
        sql() { return n.sql(this.__spec) }
    }
    const names = (list) => list.map(String)
    class SelectQuery extends Query {
        get __select() { return this.__spec.select }
        select(...columns) { this.__select.columns = names(columns); return this }
        andSelect(...columns) { this.__select.columns.push(...names(columns)); return this }
        distinct(value) { this.__select.distinct = value; return this }
        from(...tables) { this.__select.from = names(tables); return this }
        where(expression) { this.__select.where = expression ?? null; return this }
        andWhere(expression) { return this.__combine("where", "and", expression) }
        orWhere(expression) { return this.__combine("where", "or", expression) }
        having(expression) { this.__select.having = expression ?? null; return this }
        andHaving(expression) { return this.__combine("having", "and", expression) }
        orHaving(expression) { return this.__combine("having", "or", expression) }
        __combine(part, kind, expression) {
            this.__select[part] = new Expression(kind, { list: [this.__select[part], expression] })
            return this
        }
        join(type, table, on) { this.__select.joins.push({ type, table, on: on ?? null }); return this }
        innerJoin(table, on) { return this.join("INNER JOIN", table, on) }
        leftJoin(table, on) { return this.join("LEFT JOIN", table, on) }
        rightJoin(table, on) { return this.join("RIGHT JOIN", table, on) }
        orderBy(...columns) { this.__select.orderBy = names(columns); return this }
        andOrderBy(...columns) { this.__select.orderBy.push(...names(columns)); return this }
        groupBy(...columns) { this.__select.groupBy = names(columns); return this }
        andGroupBy(...columns) { this.__select.groupBy.push(...names(columns)); return this }
        limit(limit) { this.__select.limit = limit; return this }
        offset(offset) { this.__select.offset = offset; return this }
        bind(params) { Object.assign(this.__spec.params, params); return this }
        andBind(params) { return this.bind(params) }
    }
    const newSelect = () => ({ columns: [], distinct: false, from: [], joins: [], where: null, having: null, groupBy: [], orderBy: [], limit: -1, offset: 0 })
    const database = (app) => ({
        newQuery: (sql) => new Query(app, { sql, params: {} }),
        select: (...columns) => new SelectQuery(app, { select: newSelect(), params: {} }).select(...columns),
    })
    hidden(globalThis, {
        __pbDb: database,
        __pbRecordQuery: (app, collection) =>
            new SelectQuery(app, { select: { ...newSelect(), from: [collection.name], columns: [collection.name + ".*"] }, records: collection.id, params: {} }),
    })

    // $filepath, as Go's path/filepath on Unix.

    const clean = (path) => {
        const rooted = path.startsWith("/")
        const out = []
        for (const part of path.split("/")) {
            if (part === "" || part === ".") continue
            if (part !== "..") out.push(part)
            else if (out.length && out[out.length - 1] !== "..") out.pop()
            else if (!rooted) out.push("..")
        }
        return (rooted ? "/" : "") + out.join("/") || "."
    }
    const split = (path) => {
        const i = path.lastIndexOf("/") + 1
        return [path.slice(0, i), path.slice(i)]
    }
    const base = (path) => {
        if (path === "") return "."
        const trimmed = path.replace(/\/+$/, "")
        return trimmed === "" ? "/" : split(trimmed)[1]
    }
    const badPattern = () => new Error("syntax error in pattern")
    const patternOf = (pattern) => {
        const quote = (c) => c.replace(/[\\^$.*+?()[\]{}|\/-]/, "\\$&")
        let out = ""
        let i = 0
        const literal = () => {
            if (pattern[i] === "\\") i++
            if (i >= pattern.length) throw badPattern()
            return quote(pattern[i++])
        }
        while (i < pattern.length) {
            const c = pattern[i]
            if (c === "*") { out += "[^/]*"; i++ }
            else if (c === "?") { out += "[^/]"; i++ }
            else if (c === "[") {
                i++
                let set = ""
                const negate = pattern[i] === "^"
                if (negate) i++
                for (let count = 0; ; count++) {
                    if (pattern[i] === "]" && count > 0) { i++; break }
                    if (i >= pattern.length || pattern[i] === "-" || pattern[i] === "]") throw badPattern()
                    set += literal()
                    if (pattern[i] === "-") {
                        i++
                        if (pattern[i] === "-" || pattern[i] === "]") throw badPattern()
                        set += "-" + literal()
                    }
                }
                out += (negate ? "[^" : "[") + set + "]"
            } else out += literal()
        }
        try { return new RegExp("^" + out + "$") } catch (_) { throw badPattern() }
    }
    const match = (pattern, name) => patternOf(pattern).test(name)
    const meta = /[*?[\\]/
    const glob = (pattern) => {
        patternOf(pattern)
        if (!meta.test(pattern)) return n.exists(pattern) ? [pattern] : []
        const [dir, file] = split(pattern)
        const parent = dir === "" ? "." : dir === "/" ? "/" : dir.slice(0, -1)
        const parents = meta.test(parent) ? glob(parent) : [parent]
        const out = []
        for (const at of parents) {
            let entries
            try { entries = n.readDir(at) } catch (_) { continue }
            for (const [name] of entries) if (match(file, name)) out.push(dir === "" ? name : clean(at + "/" + name))
        }
        return out
    }
    const fileInfo = ([name, size, mode, modified, isDir]) => ({
        name: () => name, size: () => size, mode: () => mode, isDir: () => isDir,
        modTime: () => new DateTime(modified),
    })
    const skip = (name) => Object.assign(new Error(name), { skip: name })
    const walkFrom = (path, entry, visit, read) => {
        try {
            visit(path, entry, null)
        } catch (error) {
            if (error === $filepath.skipDir && entry.isDir()) return
            throw error
        }
        if (!entry.isDir()) return
        let entries
        try { entries = n.readDir(path) } catch (error) { visit(path, entry, error); return }
        for (const [name, isDir] of entries) {
            const child = clean(path + "/" + name)
            try {
                walkFrom(child, read(child, name, isDir), visit, read)
            } catch (error) {
                if (error !== $filepath.skipDir) throw error
                break
            }
        }
    }
    const walkWith = (read) => (root, visit) => {
        try {
            const info = fileInfo(n.stat(root))
            walkFrom(root, read(root, info.name(), info.isDir()), visit, read)
        } catch (error) {
            if (error !== $filepath.skipDir && error !== $filepath.skipAll) throw error
        }
    }
    const $filepath = {
        base,
        clean,
        dir: (path) => clean(split(path)[0]),
        ext: (path) => {
            const name = split(path)[1]
            const i = name.lastIndexOf(".")
            return i < 0 ? "" : name.slice(i)
        },
        fromSlash: (path) => path,
        toSlash: (path) => path,
        glob,
        isAbs: (path) => path.startsWith("/"),
        join: (...parts) => {
            const some = parts.filter((p) => p !== "")
            return some.length ? clean(some.join("/")) : ""
        },
        match,
        rel: (from, to) => {
            const a = clean(from)
            const b = clean(to)
            const failed = () => new Error("Rel: can't make " + to + " relative to " + from)
            if (a === b) return "."
            if (a.startsWith("/") !== b.startsWith("/")) throw failed()
            const parts = (p) => p === "." ? [] : p.split("/").filter((s) => s !== "")
            const x = parts(a)
            const y = parts(b)
            let i = 0
            while (i < x.length && i < y.length && x[i] === y[i]) i++
            if (x.slice(i).includes("..")) throw failed()
            return x.slice(i).map(() => "..").concat(y.slice(i)).join("/") || "."
        },
        split,
        splitList: (path) => path === "" ? [] : path.split(":"),
        walk: walkWith((path) => fileInfo(n.stat(path))),
        walkDir: walkWith((path, name, isDir) => ({ name: () => name, isDir: () => isDir, info: () => fileInfo(n.stat(path)) })),
    }
    hidden($filepath, { skipDir: skip("skip this directory"), skipAll: skip("skip everything and stop the walk") })

    // Bytes come from Zig as buffers.

    const bytes = (buffer) => new Uint8Array(buffer)
    const $os = {
        args: n.args(),
        exit: n.exit,
        getenv: n.getenv,
        stat: (path) => fileInfo(n.stat(path)),
        readFile: (path) => bytes(n.readFile(path)),
        writeFile: (path, data, perm) => n.writeFile(path, typeof data === "string" ? data : Array.from(data), perm ?? 0),
        readDir: (path) => n.readDir(path).map(([name, isDir]) => ({ name: () => name, isDir: () => isDir, info: () => fileInfo(n.stat(path + "/" + name)) })),
        tempDir: n.tempDir,
        truncate: n.truncate,
        getwd: n.getwd,
        mkdir: n.mkdir,
        mkdirAll: n.mkdirAll,
        rename: n.rename,
        remove: n.remove,
        removeAll: n.removeAll,
    }
    $os.cmd = $os.exec = (name, ...args) => {
        const run = () => {
            const [code, out, err] = n.run([name, ...args.map(String)])
            const result = { out: bytes(out), err: bytes(err) }
            if (code !== 0) throw Object.assign(new Error("exit status " + code), result)
            return result
        }
        return {
            run: () => { run() },
            output: () => run().out,
            combinedOutput: () => {
                const { out, err } = run()
                const all = new Uint8Array(out.length + err.length)
                all.set(out)
                all.set(err, out.length)
                return all
            },
            string: () => [name, ...args].join(" "),
        }
    }
    $os.openRoot = path => n.openRoot(path)
    $os.openInRoot = (dir, path) => {
        const root = n.openRoot(dir)
        try { return root.open(path) } finally { root.close() }
    }
    $os.dirFS = dir => {
        dir = String(dir)
        return { __dir: dir, open: path => n.dirFile(dir, path) }
    }

    // Node's Buffer, made when a script first names it.
    const makeBuffer = () => {
        const encodingOf = (name) => {
            const kind = String(name ?? "utf8").toLowerCase()
            if (kind === "utf-8") return "utf8"
            if (kind === "utf8" || kind === "hex" || kind === "base64" || kind === "base64url") return kind
            throw new TypeError("Unknown encoding: " + name)
        }
        class Buffer extends Uint8Array {
            static from(value, offsetOrEncoding, length) {
                if (typeof value === "string") return new Buffer(n.decodeText(value, encodingOf(offsetOrEncoding)))
                if (value instanceof ArrayBuffer) return new Buffer(value, offsetOrEncoding ?? 0, length)
                if (value?.type === "Buffer" && Array.isArray(value.data)) value = value.data
                return super.from(value)
            }
            static alloc(size, fill, encoding) {
                const out = new Buffer(size)
                if (fill !== undefined) out.fill(fill, 0, out.length, encoding)
                return out
            }
            static concat(list, length) {
                const out = new Buffer(length ?? list.reduce((sum, part) => sum + part.length, 0))
                let at = 0
                for (const part of list) {
                    if (at >= out.length) break
                    out.set(part.subarray(0, out.length - at), at)
                    at += part.length
                }
                return out
            }
            static byteLength(value, encoding) {
                return typeof value === "string" ? n.decodeText(value, encodingOf(encoding)).byteLength : value.byteLength
            }
            static isBuffer(value) { return value instanceof Buffer }
            equals(other) {
                if (!(other instanceof Uint8Array)) throw new TypeError("The argument must be a Buffer or Uint8Array")
                return this.length === other.length && this.every((byte, i) => byte === other[i])
            }
            fill(value, start = 0, end = this.length, encoding) {
                if (typeof value !== "string" && !(value instanceof Uint8Array)) return super.fill(value, start, end)
                const source = typeof value === "string" ? Buffer.from(value, encoding) : value
                if (source.length === 0) return super.fill(0, start, end)
                for (let i = start; i < Math.min(end, this.length); i++) this[i] = source[(i - start) % source.length]
                return this
            }
            // As Node, a part of the same memory.
            slice(start, end) { return this.subarray(start, end) }
            toString(encoding, start = 0, end = this.length) {
                return n.encodeText(this.subarray(start, end), encodingOf(encoding))
            }
            toJSON() { return { type: "Buffer", data: Array.from(this) } }
        }
        return Buffer
    }
    const keepBuffer = (value) => Object.defineProperty(globalThis, "Buffer", { value, writable: true, configurable: true })
    Object.defineProperty(globalThis, "Buffer", {
        configurable: true,
        get() { const made = makeBuffer(); keepBuffer(made); return made },
        set: keepBuffer,
    })

    Object.assign(globalThis, {
        $dbx, $filepath, $os, DynamicModel, arrayOf, unmarshal, Field, FieldsList, Collection,
        Timezone: class Timezone {
            constructor(name) { hidden(this, { __name: n.zone(name ?? "") }) }
            string() { return this.__name }
            toString() { return this.__name }
        },
    })
    for (const [name, kind] of Object.entries(nulls)) globalThis[name] = nullable(kind)
})
