#!/usr/bin/env python3
"""Black box comparison of two servers: the official PocketBase and PocketZig.

    servers.py --go pocketbase --zig zig-out/bin/pocketzig --data .reference/pocketbase/tests/data

Both get a copy of the same data and the same requests. Status, the headers that matter and the body are compared.
Ids, tokens, times and random file names are masked. Object keys are compared in order, except where the official
server itself does not keep one. Exit 1 when something differs.
"""
import argparse, collections, ctypes, http.client, json, os, random, re, shutil, signal, socket, sqlite3, subprocess
import sys, tempfile, threading, time, urllib.parse

SUPERUSER = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY"
USER = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6IjRxMXhsY2xtZmxva3UzMyIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoiX3BiX3VzZXJzX2F1dGhfIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.ZT3F0Z3iM-xbGgSG3LEKiEzHrPHr8t8IuHLZGGNuxLo"
CLIENT = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0"
WHO = {"guest": None, "superuser": SUPERUSER, "user": USER, "client": CLIENT}

HOOKS = """
routerAdd("GET", "/api/hello/{name}", (e) => e.json(200, { "message": "Hello " + e.request.pathValue("name"), "q": e.request.url.query().get("q") }))
routerAdd("GET", "/api/private", (e) => e.string(200, "ok"), $apis.requireAuth())
routerAdd("GET", "/api/fail", (e) => { throw new BadRequestError("Nope.", { "a": new ValidationError("code_a", "Message a.") }) })
onRecordCreateRequest((e) => { if (e.record.getString("title") === "hooked") { e.record.set("title", "changed by hook") } e.next() }, "demo2")
onRecordEnrich((e) => { e.record.withCustomData(true); e.record.set("fromHook", e.record.id.length); e.next() }, "demo2")
"""

HEADERS = ("content-type", "content-disposition", "content-range", "accept-ranges", "cache-control",
           "content-security-policy", "x-content-type-options", "x-frame-options", "x-xss-protection", "location",
           "allow", "vary", "access-control-allow-origin", "access-control-allow-methods",
           "access-control-allow-headers", "access-control-max-age", "access-control-allow-credentials",
           "content-encoding", "x-accel-buffering")
PRESENCE = ("last-modified", "etag", "content-length")

DATE = re.compile(r"\b(\d{4})-(\d\d)-(\d\d)[ T]\d\d:\d\d:\d\d(\.\d+)?Z")
JWT = re.compile(r"eyJ[\w-]+\.eyJ[\w-]+\.[\w-]+")
FILENAME = re.compile(r"_[A-Za-z0-9]{10}(?=\.\w+\b|$)")
ID = re.compile(r"^[a-z0-9]{15}$")


class Server:
    def __init__(self, name, binary, port, data, root):
        self.name, self.binary, self.port = name, binary, port
        self.dir = os.path.join(root, name)
        shutil.copytree(data, os.path.join(self.dir, "data"), ignore=shutil.ignore_patterns("lost+found", "*-wal", "*-shm"))
        for sub in ("hooks", "migrations", "public"):
            os.makedirs(os.path.join(self.dir, sub))
        with open(os.path.join(self.dir, "hooks", "compare.pb.js"), "w") as f:
            f.write(HOOKS)
        self.process, self.connection = None, None

    def start(self):
        def die_with_parent():
            try:
                ctypes.CDLL(None).prctl(1, signal.SIGKILL)
            except (AttributeError, OSError):
                pass
        args = [self.binary, "serve", "--http", f"127.0.0.1:{self.port}", "--dir", f"{self.dir}/data",
                "--hooksDir", f"{self.dir}/hooks", "--migrationsDir", f"{self.dir}/migrations",
                "--publicDir", f"{self.dir}/public", "--automigrate=false", "--hooksWatch=false"]
        self.log = open(f"{self.dir}/log", "ab")
        self.process = subprocess.Popen(args, stdout=self.log, stderr=subprocess.STDOUT, cwd=self.dir,
                                        preexec_fn=die_with_parent)
        for _ in range(200):
            if self.process.poll() is not None:
                break
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                return
            except OSError:
                time.sleep(0.05)
        raise RuntimeError(f"{self.name} did not start: {self.tail()}")

    def tail(self):
        with open(f"{self.dir}/log", "rb") as f:
            return f.read()[-1500:].decode(errors="replace")

    def stop(self):
        if self.connection:
            self.connection.close()
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def request(self, method, path, headers, body):
        for attempt in (1, 2):
            if not self.connection:
                self.connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=8)
            try:
                self.connection.request(method, path, body=body, headers=headers)
                response = self.connection.getresponse()
                data = response.read()
                seen = collections.defaultdict(list)
                for key, value in response.getheaders():
                    seen[key.lower()].append(value)
                if response.will_close:
                    self.connection.close()
                    self.connection = None
                return response.status, {k: ", ".join(v) for k, v in seen.items()}, data
            except (OSError, http.client.HTTPException) as error:
                self.connection.close()
                self.connection = None
                failure = error
                if self.process.poll() is not None or isinstance(error, TimeoutError):
                    break
        if self.process.poll() is not None:
            tail = self.tail()
            self.start()
            return 0, {}, f"SERVER DIED (exit): {tail}".encode()
        return 0, {}, f"NO ANSWER: {failure!r}".encode()


class Compare:
    def __init__(self, go, zig, known):
        self.go, self.zig = go, zig
        self.known = known  # ids of the data both started with
        self.ids = {}  # zig id -> go id, of what was made since
        self.random_keys = set()  # key sets that the official server writes in no order
        self.found = collections.OrderedDict()
        self.count = 0

    # -- masking

    def text(self, value):
        value = JWT.sub("<token>", value)
        value = DATE.sub(lambda m: m.group(0) if m.group(1) < "2026" else "<now>", value)
        return FILENAME.sub("_<random>", value)

    def pair_ids(self, go, zig):
        if ID.match(go) and ID.match(zig) and go not in self.known and zig not in self.known:
            if self.ids.setdefault(zig, go) == go:
                return True
        return False

    def differ(self, path, a, b):
        """Yields (path, go, zig) for two decoded JSON values; objects are lists of pairs."""
        if isinstance(a, Object) and isinstance(b, Object):
            ak, bk = [k for k, _ in a], [k for k, _ in b]
            if ak != bk:
                if sorted(ak) != sorted(bk):
                    yield path + " keys", ak, bk
                elif frozenset(ak) not in self.random_keys:
                    yield path + " key order", ak, bk
            other = dict(b)
            for key, value in a:
                if key in other:
                    yield from self.differ(f"{path}.{key}", value, other[key])
        elif isinstance(a, list) and isinstance(b, list) and not isinstance(a, Object) and not isinstance(b, Object):
            if len(a) != len(b):
                yield path + " length", len(a), len(b)
            for i, (x, y) in enumerate(zip(a, b)):
                yield from self.differ(f"{path}[{i}]", x, y)
        elif isinstance(a, str) and isinstance(b, str):
            if a != b and not self.pair_ids(a, b) and self.text(a) != self.text(b):
                if self.text(self.replace_ids(b)) != self.text(a):
                    yield path, a, b
        elif type(a) is not type(b) or a != b:
            yield path, a, b

    def replace_ids(self, text):
        for zig, go in self.ids.items():
            if zig in text:
                text = text.replace(zig, go)
        return text

    def learn_order(self, value):
        """Keys of objects whose order is not the same in every answer of the official server."""
        if isinstance(value, Object):
            keys = [k for k, _ in value]
            seen = self.orders.setdefault(frozenset(keys), keys)
            if seen != keys:
                self.random_keys.add(frozenset(keys))
            for _, v in value:
                self.learn_order(v)
        elif isinstance(value, list):
            for v in value:
                self.learn_order(v)

    orders = {}

    # -- one request

    def note(self, group, label, what, go, zig):
        where = re.sub(r"\[\d+\]", "[]", what)
        key = (group, where, type_of(go), type_of(zig), short(go, 60) if where in ("status",) else "",
               short(zig, 60) if where in ("status",) else "")
        entry = self.found.setdefault(key, {"count": 0, "label": label, "what": what, "go": short(go), "zig": short(zig)})
        entry["count"] += 1

    def send(self, group, method, path, who=None, headers=None, body=None, content_type=None, quiet=False,
             ignore=(), repeat=True, path_zig=None, body_zig=None):
        """Sends to both, compares, and returns both decoded answers."""
        self.count += 1
        sent = dict(headers or {})
        if WHO.get(who):
            sent["Authorization"] = WHO[who]
        if content_type:
            sent["Content-Type"] = content_type
        if body is not None and not isinstance(body, (bytes, str)):
            body = json.dumps(body)
            sent.setdefault("Content-Type", "application/json")
        if body_zig is not None and not isinstance(body_zig, (bytes, str)):
            body_zig = json.dumps(body_zig)
        go = self.go.request(method, path, sent, body)
        zig = self.zig.request(method, path_zig or path, sent, body if body_zig is None else body_zig)
        a, b = decode(go), decode(zig)
        self.learn_order(a)
        label = f"{method} {path} [{who or 'guest'}]" + (f" body={short(body, 200)}" if body else "")
        if headers:
            label += f" headers={headers}"
        if quiet:
            return go, zig, a, b
        self.compare(group, label, go, zig, a, b, ignore)
        return go, zig, a, b

    def compare(self, group, label, go, zig, a, b, ignore=()):
        if go[0] != zig[0]:
            self.note(group, label, "status", f"{go[0]} {short(a, 200)}", f"{zig[0]} {short(b, 300)}")
            return
        for name in HEADERS:
            x, y = go[1].get(name), zig[1].get(name)
            if name not in ignore and x != y and (x is None or y is None or self.text(x) != self.text(self.replace_ids(y))):
                self.note(group, label, f"header {name}", x, y)
        for name in PRESENCE:
            if name not in ignore and (name in go[1]) != (name in zig[1]):
                self.note(group, label, f"header {name} presence", go[1].get(name), zig[1].get(name))
        for path, x, y in self.differ("body", a, b):
            if not any(path.startswith(i) for i in ignore):
                self.note(group, label, path, x, y)

    def report(self, limit):
        lines = []
        for (group, where, *_), e in self.found.items():
            lines.append(f"[{group}] {e['what']} (x{e['count']})\n   {e['label'][:400]}\n   go  {e['go']}\n   zig {e['zig']}")
        print("\n".join(lines[:limit]))
        print(f"{len(self.found)} kinds of difference, {self.count} requests")


class Object(list):
    """A JSON object as its pairs, to keep the order."""

    def get(self, key, default=None):
        return next((v for k, v in self if k == key), default)


def decode(answer):
    status, headers, data = answer
    kind = headers.get("content-type", "")
    if data and ("json" in kind or data[:1] in (b"{", b"[")):
        try:
            return json.loads(data, object_pairs_hook=Object)
        except ValueError:
            pass
    try:
        return data.decode()
    except UnicodeDecodeError:
        return f"<{len(data)} bytes {hash(data) & 0xffffffff:08x}>"


def type_of(v):
    return "object" if isinstance(v, Object) else type(v).__name__


def plain(v):
    if isinstance(v, Object):
        return {k: plain(x) for k, x in v}
    if isinstance(v, list):
        return [plain(x) for x in v]
    return v


def short(v, size=500):
    text = v if isinstance(v, str) else v.decode(errors="replace") if isinstance(v, bytes) else json.dumps(plain(v))
    return text if len(text) <= size else text[:size] + "..."


def q(params):
    return "?" + urllib.parse.urlencode(params) if params else ""


def multipart(parts):
    boundary = "----compare7MA4YWxkTrZu0gW"
    out = b""
    for name, filename, mime, value in parts:
        out += f"--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"".encode()
        if filename is not None:
            out += f"; filename=\"{filename}\"\r\nContent-Type: {mime}".encode()
        out += b"\r\n\r\n" + (value if isinstance(value, bytes) else value.encode()) + b"\r\n"
    return out + f"--{boundary}--\r\n".encode(), f"multipart/form-data; boundary={boundary}"


# ---------------------------------------------------------------- what is asked

COLLECTIONS = ["demo1", "demo2", "demo3", "demo4", "demo5", "users", "clients", "nologin", "view1", "view2",
               "_superusers", "_externalAuths", "_mfas", "_otps", "_authOrigins", "missing"]


class Schema:
    def __init__(self, c):
        _, _, answer, _ = c.send("schema", "GET", "/api/collections?perPage=200", "superuser", quiet=True)
        items = plain(answer).get("items", [])
        names = {item["id"]: item["name"] for item in items}
        self.fields = {}
        for item in items:
            self.fields[item["name"]] = item.get("fields", [])
            for field in self.fields[item["name"]]:
                if field["type"] == "relation":
                    field["collectionName"] = names.get(field.get("collectionId"))
        self.records = {}
        for name in self.fields:
            _, _, a, _ = c.send("schema", "GET", f"/api/collections/{name}/records?perPage=50&sort=id", "superuser", quiet=True)
            self.records[name] = plain(a).get("items", []) if isinstance(a, Object) else []


def filter_of(rng, schema, name, depth=0):
    fields = schema.fields.get(name) or [{"name": "id", "type": "text"}]
    field = rng.choice(fields)
    key, kind = field["name"], field["type"]
    records = schema.records.get(name) or [{}]
    sample = rng.choice(records).get(key)
    if kind == "relation" and depth < 2 and rng.random() < 0.6:
        key += rng.choice([".id", ".created", ".title", ".name", ":length", ":each", ""])
    elif rng.random() < 0.2:
        key += rng.choice([":lower", ":length", ":each", ":isset", ":changed", ":excerpt(3)"])
    op = rng.choice(["=", "!=", "~", "!~", ">", ">=", "<", "<=", "?=", "?!=", "?~", "?>"])
    if isinstance(sample, list):
        sample = sample[0] if sample else ""
    if isinstance(sample, dict):
        sample = "a"
    value = rng.choice([sample, "", "a", "test", 1, 0, -1.5, True, False, None, "2022-01-01 00:00:00.000Z"])
    if value is None:
        value = "null"
    elif isinstance(value, bool):
        value = "true" if value else "false"
    elif isinstance(value, str):
        value = "'" + value.replace("'", "\\'")[:40] + "'"
    special = rng.choice(["", "", "", "@request.auth.id", "@now", "@todayStart", "@yesterday", "@month", "@request.method",
                          "@request.auth.verified", "@request.headers.x_token", "@collection.demo2.id"])
    if special:
        value = special
    if rng.random() < 0.08:
        return rng.choice(["1=1", "id='", "(", "missing=1", "a b c", "@request.auth.id != ''", "created > @now",
                           "geoDistance(1,2,3,4) < 1000", "strftime('%Y', created) = '2022'", "title ~ 'a%_'",
                           "@rowid > 0", "1 = id", "'a' = 'a'", "id ?= ''"])
    return f"{key} {op} {value}"


def records_group(c, schema, rng, amount):
    for name in COLLECTIONS:
        for who in WHO:
            c.send("list", "GET", f"/api/collections/{name}/records", who)
        for record in (schema.records.get(name) or [])[:2]:
            for who in ("guest", "superuser", "user"):
                c.send("view", "GET", f"/api/collections/{name}/records/{record['id']}", who)
        c.send("view", "GET", f"/api/collections/{name}/records/missing", "superuser")
    names = [n for n in COLLECTIONS if schema.records.get(n)]
    for _ in range(amount):
        name = rng.choice(names)
        fields = [f["name"] for f in schema.fields[name]]
        relations = [f["name"] for f in schema.fields[name] if f["type"] == "relation"]
        params = {}
        if rng.random() < 0.6:
            parts = [filter_of(rng, schema, name) for _ in range(rng.choice([1, 1, 1, 2, 3]))]
            params["filter"] = f" {rng.choice(['&&', '||'])} ".join(parts)
        if rng.random() < 0.5:
            params["sort"] = ",".join(rng.choice(["", "-", "+"]) + rng.choice(fields + ["@rowid", "missing"] if rng.random() < 0.1 else fields)
                                      for _ in range(rng.choice([1, 1, 2])))
        if rng.random() < 0.3:
            params["fields"] = rng.choice(["id", "*", "id,expand.*.id", "*,id:excerpt(5,true)", "id," + rng.choice(fields),
                                           "expand", "missing", "*:excerpt(2)"])
        if relations and rng.random() < 0.4:
            path = rng.choice(relations)
            path += rng.choice(["", "", "." + path, ".rel_one_cascade", ".missing"])
            params["expand"] = path if rng.random() < 0.8 else path + ",demo4_via_rel_one_cascade,demo4_via_self_rel_one"
        if rng.random() < 0.3:
            params["perPage"] = rng.choice(["1", "2", "0", "-1", "1000", "2000", "x"])
        if rng.random() < 0.3:
            params["page"] = rng.choice(["1", "2", "99", "0", "-1", "x"])
        if rng.random() < 0.1:
            params["skipTotal"] = rng.choice(["1", "true", "0", "x"])
        c.send("query", "GET", f"/api/collections/{name}/records{q(params)}", rng.choice(["superuser", "superuser", "user", "guest", "client"]))


def protocol_group(c):
    g = "protocol"
    for path in ["/api/health", "/api/health?fields=code", "/api/missing", "/api", "/api/", "/missing", "/api/collections/demo2/records/",
                 "/api//health", "/api/./health", "/api/collections/demo2/../demo2/records", "/_", "/_/missing", "/api/files", "/"]:
        for who in (None, "superuser"):
            c.send(g, "GET", path, who)
    for method in ["HEAD", "POST", "PUT", "PATCH", "DELETE", "TRACE"]:
        c.send(g, method, "/api/health")
        c.send(g, method, "/api/collections/demo2/records/achvryl401bhse3", "superuser")
    for path in ["/api/collections/demo2/records", "/api/missing", "/api/settings"]:
        c.send(g, "HEAD", path, "superuser")
        c.send(g, "OPTIONS", path)
        c.send(g, "OPTIONS", path, headers={"Origin": "http://example.com", "Access-Control-Request-Method": "PATCH",
                                             "Access-Control-Request-Headers": "authorization,content-type"})
        c.send(g, "GET", path, headers={"Origin": "http://example.com"})
    for token in ["x", "Bearer " + SUPERUSER, "bearer " + USER, SUPERUSER[:-2], "Bearer", ""]:
        c.send(g, "GET", "/api/collections/demo1/records", headers={"Authorization": token})
    for body, kind in [("{", "application/json"), ("[]", "application/json"), ("null", "application/json"), ("", "application/json"),
                       ('{"title":"a"}', "text/plain"), ("title=abc", "application/x-www-form-urlencoded"),
                       ('{"title":"abc"}{"x":1}', "application/json"), ("<a><title>abc</title></a>", "application/xml"),
                       ('{"title":"abc"}', None), ("--x--", "multipart/form-data; boundary=x"), ("abc", "multipart/form-data")]:
        c.send(g, "POST", "/api/collections/demo2/records", "superuser", body=body, content_type=kind)
    for encoding in ["gzip", "br", "gzip, deflate"]:
        c.send(g, "GET", "/api/collections/demo1/records", "superuser", headers={"Accept-Encoding": encoding})
    for path in ["/api/hello/world?q=1", "/api/hello/a%20b", "/api/hello", "/api/private", "/api/fail"]:
        for who in (None, "user"):
            c.send("hooks", "GET", path, who)
    c.send("hooks", "POST", "/api/collections/demo2/records", "superuser", body={"title": "hooked"})


def files_group(c, schema, rng):
    g = "files"
    urls = []
    for name, records in schema.records.items():
        for field in schema.fields[name]:
            if field["type"] != "file":
                continue
            for record in records:
                value = record.get(field["name"])
                for filename in (value if isinstance(value, list) else [value]):
                    if filename:
                        urls.append((name, record["id"], filename, field.get("protected", False), field.get("thumbs") or []))
    _, _, a, b = c.send(g, "POST", "/api/files/token", "superuser")
    for who in (None, "user", "client"):
        c.send(g, "POST", "/api/files/token", who)
    tokens = [plain(x).get("token", "") if isinstance(x, Object) else "" for x in (a, b)]
    rng.shuffle(urls)
    for name, record, filename, protected, thumbs in urls[:30]:
        path = f"/api/files/{name}/{record}/{urllib.parse.quote(filename)}"
        c.send(g, "GET", path)
        c.send(g, "GET", path + "?token=" + tokens[0], path_zig=path + "?token=" + tokens[1])
        if protected:
            path_zig = path + "?token=" + tokens[1]
            path = path + "?token=" + tokens[0]
        else:
            path_zig = path
        go, _, _, _ = c.send(g, "HEAD", path, path_zig=path_zig)
        modified = go[1].get("last-modified", "Mon, 02 Jan 2006 15:04:05 GMT")
        for headers in [{"Range": "bytes=0-3"}, {"Range": "bytes=2-"}, {"Range": "bytes=-5"}, {"Range": "bytes=0-1,4-5"},
                        {"Range": "bytes=99999999-"}, {"Range": "x"}, {"If-Modified-Since": modified},
                        {"If-Unmodified-Since": "Mon, 02 Jan 2006 15:04:05 GMT"}, {"If-None-Match": "*"},
                        {"Range": "bytes=0-3", "If-Range": modified}]:
            if rng.random() < 0.35:
                # The boundary of a multipart answer is random.
                several = "," in headers.get("Range", "")
                c.send(g, "GET", path, headers=headers, path_zig=path_zig,
                       ignore=("body", "header content-type") if several else ())
        joint = "&" if "?" in path else "?"
        c.send(g, "GET", path + joint + "download=1", path_zig=path_zig + joint + "download=1")
        for size in rng.sample(["100x100", "0x50", "70x0", "70x50t", "70x50b", "70x50f", "999x999", "x"] + thumbs, 3):
            # The pixels of a thumb are compared elsewhere: only that there is one.
            c.send("thumbs", "GET", path + joint + "thumb=" + size, path_zig=path_zig + joint + "thumb=" + size,
                   ignore=("body", "header content-length"))
    for path in ["/api/files/demo1/missing/a.png", "/api/files/missing/a/b", "/api/files/demo1/al1h9ijdeojtsjy/missing.png"]:
        c.send(g, "GET", path)
        c.send(g, "HEAD", path)


def admin_group(c, schema):
    g = "admin"
    for who in ("guest", "user", "superuser"):
        for path in ["/api/settings", "/api/collections", "/api/collections?filter=type='auth'&sort=-name&fields=name,type",
                     "/api/collections/demo1", "/api/collections/users", "/api/collections/view1", "/api/collections/missing",
                     "/api/collections/meta/scaffolds", "/api/crons", "/api/backups", "/api/logs?perPage=1&fields=page",
                     "/api/logs/stats?filter=id=''", "/api/logs/missing", "/api/collections/users/records?perPage=1"]:
            c.send(g, "GET", path, who)
    bad = [("POST", "/api/collections", {}), ("POST", "/api/collections", {"name": "demo1"}),
           ("POST", "/api/collections", {"name": "new_one", "type": "base", "fields": [{"name": "a", "type": "text"}]}),
           ("POST", "/api/collections", {"name": "new_view", "type": "view", "viewQuery": "select id, title from demo2"}),
           ("POST", "/api/collections", {"name": "bad", "type": "x", "fields": [{"type": "missing"}], "listRule": "a="}),
           ("PATCH", "/api/collections/demo2", {"listRule": "title != ''"}), ("PATCH", "/api/collections/demo2", {"listRule": "nope=1"}),
           ("PATCH", "/api/settings", {"meta": {"appName": ""}}), ("PATCH", "/api/settings", {"meta": {"appName": "compared"}}),
           ("PATCH", "/api/settings", {"batch": {"enabled": True, "maxRequests": 20}}),
           ("DELETE", "/api/collections/demo1", None), ("DELETE", "/api/collections/new_view", None),
           ("DELETE", "/api/collections/new_one/truncate", None), ("DELETE", "/api/collections/new_one", None),
           ("POST", "/api/collections/import", {}), ("POST", "/api/crons/missing", None), ("POST", "/api/settings/test/s3", {}),
           ("DELETE", "/api/backups/missing.zip", None), ("POST", "/api/backups", {"name": "!!"})]
    for method, path, body in bad:
        c.send(g, method, path, "superuser", body=body)
    c.send(g, "PATCH", "/api/collections/demo2", "superuser", body={"listRule": ""})


def value_for(rng, schema, field, unique):
    kind, many = field["type"], field.get("maxSelect", 1) > 1
    good = rng.random() < 0.75
    if kind in ("text", "editor"):
        return f"text {unique}" if good else rng.choice(["", "x" * 6000, 5, None, ["a"]])
    if kind == "number":
        return rng.choice([1, 2.5, 100, "12"]) if good else rng.choice(["a", None, 1e20, -1, True])
    if kind == "bool":
        return rng.choice([True, False, "true", 0]) if good else rng.choice(["x", None, 2])
    if kind == "email":
        return f"c{unique}@example.com" if good else rng.choice(["bad", "test@example.com", ""])
    if kind == "url":
        return "https://example.com/a" if good else "bad url"
    if kind == "date":
        return rng.choice(["2023-05-06 07:08:09.123Z", "2023-05-06"]) if good else rng.choice(["x", 5, ""])
    if kind == "select":
        values = field.get("values") or ["a"]
        if not good:
            return rng.choice(["missing", ["missing"], "", values + values])
        return rng.sample(values, min(2, len(values))) if many else rng.choice(values)
    if kind == "relation":
        target = field.get("collectionName")
        ids = [r["id"] for name, rs in schema.records.items() for r in rs if target is None or name == target][:40] or ["x"]
        if not good:
            return rng.choice(["missing", ["missing"], ""])
        return rng.sample(ids, min(2, len(ids))) if many else rng.choice(ids)
    if kind == "json":
        return rng.choice([{"a": [1, "b", None]}, [1, 2], "s", 1.5, None, "{\"raw\":1}"])
    if kind == "geoPoint":
        return {"lon": 12.5, "lat": 41.9} if good else rng.choice([{"lon": 999, "lat": 0}, "x", None])
    if kind == "password":
        return "1234567890" if good else "1"
    return None


def body_for(rng, schema, name, unique, partial):
    body = {}
    for field in schema.fields[name]:
        key, kind = field["name"], field["type"]
        if kind in ("autodate", "file") or (key in ("id", "tokenKey") and rng.random() < 0.9):
            continue
        if partial and rng.random() < 0.6:
            continue
        if rng.random() < 0.8 or field.get("required"):
            if kind == "relation":
                key += rng.choice(["", "", "", "+", "-"]) if partial else ""
            if kind == "number" and partial:
                key += rng.choice(["", "", "+", "-"])
            body[key] = value_for(rng, schema, field, unique)
    if "password" in body:
        body["passwordConfirm"] = body["password"] if rng.random() < 0.8 else "different1234"
    return body


def state(server, schema_names):
    out = {}
    for name in schema_names:
        status, _, data = server.request("GET", f"/api/collections/{name}/records?perPage=1000&skipTotal=1", {"Authorization": SUPERUSER}, None)
        out[name] = json.loads(data, object_pairs_hook=Object).get("items", []) if status == 200 else f"status {status}"
    return out


def compare_state(c, group, names):
    a, b = state(c.go, names), state(c.zig, names)
    for name in names:
        def key(item):
            d = plain(item)
            for k in ("id", "created", "updated", "tokenKey"):
                if k in ("created", "updated") or d.get(k) not in c.known:
                    d.pop(k, None)
            return c.text(json.dumps(d, sort_keys=True))
        x, y = a[name], b[name]
        if isinstance(x, str) or isinstance(y, str):
            if x != y:
                c.note(group, f"state of {name}", "state", x, y)
            continue
        left = collections.Counter(key(i) for i in x)
        right = collections.Counter(c.replace_ids(key(i)) for i in y)
        if left != right:
            c.note(group, f"state of {name} after the writes", "state", " | ".join(list(left - right)[:3]), " | ".join(list(right - left)[:3]))


def write_group(c, schema, rng, amount):
    g = "write"
    names = ["demo1", "demo2", "demo3", "demo4", "demo5", "users", "clients", "nologin"]
    made = []  # (collection, go id, zig id)
    png = bytes.fromhex("89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de0000000c4944415408d763f8cfc000000301010018dd8db00000000049454e44ae426082")
    for n in range(amount):
        name = rng.choice(names)
        who = rng.choice(["superuser"] * 4 + ["user", "guest", "client"])
        existing = schema.records.get(name) or []
        choice = rng.random()
        query = rng.choice(["", "", "?expand=rel_one,rel_many,rel", "?fields=id,title,expand"])
        if choice < 0.45:
            body = body_for(rng, schema, name, n, False)
            files = [f for f in schema.fields[name] if f["type"] == "file"]
            if files and rng.random() < 0.4:
                field = rng.choice(files)["name"]
                parts = [("@jsonPayload", None, None, json.dumps(body))]
                for k in range(rng.choice([1, 1, 2])):
                    parts.append((field, rng.choice(["a b.PNG", "photo.png", "..x.tar.gz", "noext", "ü.txt"]), "application/octet-stream",
                                  rng.choice([png, b"hello", b""])))
                raw, kind = multipart(parts)
                _, _, a, b = c.send("upload", "POST", f"/api/collections/{name}/records{query}", who, body=raw, content_type=kind)
            else:
                _, _, a, b = c.send(g, "POST", f"/api/collections/{name}/records{query}", who, body=body)
            ids = [x.get("id") if isinstance(x, Object) else None for x in (a, b)]
            if all(isinstance(i, str) for i in ids):
                c.pair_ids(*ids)
                made.append((name, ids[0], ids[1]))
        else:
            mine = [(g_, z_) for cn, g_, z_ in made if cn == name]
            if mine and rng.random() < 0.6:
                go_id, zig_id = rng.choice(mine)
            elif existing:
                go_id = zig_id = rng.choice(existing)["id"]
            else:
                go_id = zig_id = "missing"
            path, path_zig = f"/api/collections/{name}/records/{go_id}{query}", f"/api/collections/{name}/records/{zig_id}{query}"
            if choice < 0.8:
                c.send(g, "PATCH", path, who, body=body_for(rng, schema, name, n, True), path_zig=path_zig)
            else:
                c.send(g, "DELETE", path, who, path_zig=path_zig)
    compare_state(c, g, names)


def batch_group(c, schema, rng):
    g = "batch"
    c.send(g, "PATCH", "/api/settings", "superuser", body={"batch": {"enabled": True, "maxRequests": 10, "timeout": 5}}, quiet=True)
    create = lambda t: {"method": "POST", "url": "/api/collections/demo2/records", "body": {"title": t}}
    bodies = [{}, {"requests": []}, {"requests": [{}]}, {"requests": "x"}, {"requests": [create("batch one"), create("batch two")]},
              {"requests": [create("batch ok"), create("")]}, {"requests": [{"method": "GET", "url": "/api/health"}]},
              {"requests": [{"method": "PUT", "url": "/api/collections/demo2/records", "body": {"id": "achvryl401bhse3", "title": "upserted"}},
                            {"method": "PATCH", "url": "/api/collections/demo2/records/achvryl401bhse3?fields=title", "body": {"title": "patched"}},
                            {"method": "DELETE", "url": "/api/collections/demo2/records/llvuca81nly1qls"}]},
              {"requests": [create("x")] * 11}]
    for body in bodies:
        for who in ("superuser", "guest"):
            c.send(g, "POST", "/api/batch", who, body=body)
    raw, kind = multipart([("@jsonPayload", None, None, json.dumps({"requests": [{"method": "POST", "url": "/api/collections/demo3/records", "body": {"title": "f"}}]})),
                           ("requests.0.files", "a.txt", "text/plain", "hello")])
    c.send(g, "POST", "/api/batch", "client", body=raw, content_type=kind)
    compare_state(c, g, ["demo2", "demo3"])


class Events(threading.Thread):
    """One SSE connection."""

    def __init__(self, server, headers=None):
        super().__init__(daemon=True)
        self.connection = http.client.HTTPConnection("127.0.0.1", server.port, timeout=8)
        self.events, self.status, self.headers, self.client = [], 0, {}, ""
        try:
            self.connection.request("GET", "/api/realtime", headers=headers or {})
            self.response = self.connection.getresponse()
            self.status = self.response.status
            self.headers = {k.lower(): v for k, v in self.response.getheaders()}
            self.sock = self.connection.sock or self.response.fp.raw._sock
        except (OSError, http.client.HTTPException) as error:
            self.status, self.response = 0, None
            self.events.append(("error", repr(error)))
        self.start()

    def run(self):
        event = {}
        try:
            while self.response:
                line = self.response.fp.readline()
                if not line:
                    break
                line = line.decode(errors="replace").rstrip("\r\n")
                if re.fullmatch(r"[0-9a-fA-F]+", line):
                    continue  # the size of a chunk
                if not line:
                    if "event" in event:
                        self.events.append((event["event"], event.get("data", "")))
                        if event["event"] == "PB_CONNECT":
                            self.client = json.loads(event["data"])["clientId"]
                    event = {}
                    continue
                key, _, value = line.partition(":")
                event[key] = value
        except (OSError, ValueError):
            pass

    def close(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except (OSError, AttributeError):
            pass
        self.connection.close()


def wait_for(condition, seconds=2.0):
    end = time.time() + seconds
    while time.time() < end:
        if condition():
            return True
        time.sleep(0.02)
    return False


def realtime_group(c):
    g = "realtime"
    topics = [("guest", ["demo2/*", "demo1/*", "demo2/achvryl401bhse3"]), ("superuser", ["demo2", "demo1/*?options=%7B%22query%22%3A%7B%22fields%22%3A%22id%2Ctext%22%7D%7D"]),
              ("user", ["demo2/*?options=%7B%22query%22%3A%7B%22filter%22%3A%22title%3D'rt one'%22%7D%7D", "users/*", "demo4/*"]),
              ("client", ["demo3/*", "clients/*", "demo2/*?options=%7B%22query%22%3A%7B%22expand%22%3A%22rel%22%7D%2C%22headers%22%3A%7B%22x-token%22%3A%221%22%7D%7D"])]
    streams = []
    try:
        for who, subscriptions in topics:
            pair = [Events(c.go), Events(c.zig)]
            streams.append(pair)
            wait_for(lambda: all(s.client for s in pair))
            for name in ("content-type", "cache-control", "x-accel-buffering"):
                if pair[0].headers.get(name) != pair[1].headers.get(name):
                    c.note(g, "GET /api/realtime", f"header {name}", pair[0].headers.get(name), pair[1].headers.get(name))
            if pair[0].status != pair[1].status or bool(pair[0].client) != bool(pair[1].client):
                c.note(g, "GET /api/realtime", "status", f"{pair[0].status} {pair[0].events[:1]}", f"{pair[1].status} {pair[1].events[:1]}")
                continue
            c.send(g, "POST", "/api/realtime", who, body={"clientId": pair[0].client, "subscriptions": subscriptions},
                   body_zig={"clientId": pair[1].client, "subscriptions": subscriptions})
        c.send(g, "POST", "/api/realtime", None, body={"clientId": "missing", "subscriptions": []})
        c.send(g, "POST", "/api/realtime", None, body={})
        if streams:
            # A signed in connection does not become a guest again.
            c.send(g, "POST", "/api/realtime", None, body={"clientId": streams[1][0].client, "subscriptions": []},
                   body_zig={"clientId": streams[1][1].client, "subscriptions": []})
        made = []
        for method, path, who, body in [
                ("POST", "/api/collections/demo2/records", "superuser", {"title": "rt one"}),
                ("POST", "/api/collections/demo2/records", "superuser", {"title": "rt two"}),
                ("PATCH", "/api/collections/demo2/records/achvryl401bhse3", "superuser", {"title": "rt changed"}),
                ("PATCH", "/api/collections/users/records/4q1xlclmfloku33", "superuser", {"name": "rt name"}),
                ("DELETE", "/api/collections/demo2/records/0yxhwia2amd8gec", "superuser", None),
                ("DELETE", "/api/collections/demo1/records/84nmscqy84lsi1t", "superuser", None)]:
            _, _, a, b = c.send(g, method, path, who, body=body, quiet=True)
        time.sleep(0.7)
        for (who, _), pair in zip(topics, streams):
            got = []
            for stream, server in zip(pair, (c.go, c.zig)):
                messages = []
                for name, data in stream.events[1:]:
                    try:
                        messages.append((name, json.loads(data, object_pairs_hook=Object)))
                    except ValueError:
                        messages.append((name, data))
                # Go sends in no order.
                messages.sort(key=lambda m: (m[0], c.text(c.replace_ids(json.dumps(masked(m[1]), sort_keys=True)))))
                got.append(messages)
            a, b = got
            if [m[0] for m in a] != [m[0] for m in b]:
                c.note(g, f"events of the {who} client", "events", [m[0] for m in a], [m[0] for m in b])
                continue
            for (name, x), (_, y) in zip(a, b):
                for path, left, right in c.differ("data", x, y):
                    c.note(g, f"event {name} of the {who} client", path, left, right)
    finally:
        for pair in streams:
            for stream in pair:
                stream.close()


def masked(v):
    d = plain(v)
    if isinstance(d, dict) and isinstance(d.get("record"), dict):
        for k in ("id", "created", "updated"):
            d["record"].pop(k, None)
    return d


def auth_group(c):
    g = "auth"
    for name in ["users", "clients", "_superusers", "nologin", "demo1"]:
        base = f"/api/collections/{name}"
        c.send(g, "GET", base + "/auth-methods")
        for body in [{"identity": "test@example.com", "password": "1234567890"}, {"identity": "test@example.com", "password": "bad"},
                     {"identity": "missing@example.com", "password": "1234567890"}, {}, {"identity": "test@example.com", "password": "1234567890", "identityField": "x"}]:
            c.send(g, "POST", base + "/auth-with-password", body=body)
        c.send(g, "POST", base + "/auth-with-password?expand=rel&fields=record.id", body={"identity": "test@example.com", "password": "1234567890"})
        for who in ("guest", "user", "superuser"):
            c.send(g, "POST", base + "/auth-refresh", who)
        for action in ["request-password-reset", "request-verification", "request-otp", "request-email-change"]:
            c.send(g, "POST", f"{base}/{action}", body={"email": "missing@example.com"})
        for action in ["confirm-password-reset", "confirm-verification", "auth-with-otp", "auth-with-oauth2", "confirm-email-change"]:
            c.send(g, "POST", f"{base}/{action}", body={})
        c.send(g, "POST", f"{base}/impersonate/4q1xlclmfloku33", "superuser", body={"duration": 10})


def known_ids(data):
    ids = set()
    db = sqlite3.connect(f"file:{data}/data.db?mode=ro&immutable=1", uri=True)
    for (table,) in db.execute("select name from sqlite_master where type='table'"):
        columns = [r[1] for r in db.execute(f'pragma table_info("{table}")')]
        if "id" in columns:
            ids.update(str(r[0]) for r in db.execute(f'select id from "{table}"'))
    db.close()
    return ids


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--go", required=True)
    p.add_argument("--zig", required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--port", type=int, default=18700)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--amount", type=int, default=1200, help="random queries; writes are a third")
    p.add_argument("--only", default="", help="groups, comma separated")
    p.add_argument("--show", type=int, default=80)
    p.add_argument("--keep", action="store_true", help="keep the folders of the servers")
    args = p.parse_args()

    def stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)

    root = tempfile.mkdtemp(prefix="pbcompare-")
    servers = []
    try:
        hooks_failed = ""
        for i, (name, binary) in enumerate((("go", args.go), ("zig", args.zig))):
            servers.append(Server(name, os.path.abspath(binary), args.port + i, args.data, root))
            try:
                servers[-1].start()
            except RuntimeError as error:
                if name != "zig":
                    raise
                # Without the routes, then without any hook, so that the rest is compared.
                hooks_failed = str(error)
                for level in ("routes", "all"):
                    for server in servers:
                        server.stop()
                        server.connection = None
                        kept = [line for line in HOOKS.splitlines() if level != "all" and not line.startswith("routerAdd")]
                        with open(os.path.join(server.dir, "hooks", "compare.pb.js"), "w") as f:
                            f.write("\n".join(kept))
                    try:
                        for server in servers:
                            server.start()
                        break
                    except RuntimeError as again:
                        hooks_failed += f"\nwithout {level}: {again}"
        c = Compare(servers[0], servers[1], known_ids(args.data))
        rng = random.Random(args.seed)
        if hooks_failed:
            c.note("hooks", "the server with JS hooks", "start", "starts", hooks_failed)
        schema = Schema(c)
        # The groups that only read come first: later ones leave records with random ids behind.
        groups = {
            "records": lambda: records_group(c, schema, rng, args.amount),
            "files": lambda: files_group(c, schema, rng),
            "protocol": lambda: protocol_group(c),
            "realtime": lambda: realtime_group(c),
            "auth": lambda: auth_group(c),
            "write": lambda: write_group(c, schema, rng, args.amount // 3),
            "batch": lambda: batch_group(c, schema, rng),
            "admin": lambda: admin_group(c, schema),
        }
        started = time.time()
        for name, run in groups.items():
            if args.only and name not in args.only.split(","):
                continue
            before, at = len(c.found), time.time()
            try:
                run()
            except Exception as error:  # one broken group does not hide the others
                import traceback
                traceback.print_exc()
                c.note(name, "the group stopped", "error", "", repr(error))
            print(f"-- {name}: {len(c.found) - before} kinds of difference, {time.time() - at:.1f} s", file=sys.stderr)
        c.report(args.show)
        print(f"{time.time() - started:.1f} s, seed {args.seed}")
        for server in servers:
            if server.process.poll() is not None:
                print(f"{server.name} exited: {server.tail()}")
        return 1 if c.found else 0
    finally:
        for server in servers:
            server.stop()
        if args.keep:
            print("kept", root)
        else:
            shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
