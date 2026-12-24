// Partial port of: core/events.go (the fields of MailerEvent and MailerRecordEvent as scripts have them)
//! `e.mailer`, `e.message` and `e.meta` of the mail hooks. A script gets the message and the meta as plain objects,
//! which are read back when it calls `next`, so what it changed is what is sent.
const std = @import("std");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const app_binds = @import("app_binds.zig");
const json = @import("../../tools/json.zig");
const mailer = @import("../../tools/mailer/mailer.zig");
const Value = Engine.Value;
const Call = Engine.Call;

/// What one handler was given.
pub const Lent = struct {
    message: Value = .undef,
    meta: Value = .undef,

    pub fn deinit(lent: *Lent, engine: *Engine) void {
        engine.free(lent.message);
        engine.free(lent.meta);
        lent.* = .{};
    }
};

/// `H` is a held event with `event`, `lent` and `level`.
pub fn bind(engine: *Engine, comptime H: type, comptime Event: type, class: Engine.Class(H)) !void {
    const P = struct {
        fn client(held: *H, call: *Call) !Value {
            return app_binds.mailClient(&held.event.app, call);
        }
        fn message(held: *H, call: *Call) !Value {
            if (!held.lent.message.isUndefined()) return call.engine.dup(held.lent.message);
            const made = try app_binds.messageValue(call.engine, held.event.message.*);
            // What a deeper handler makes ends with it.
            if (call.engine.level == held.level) held.lent.message = call.engine.dup(made);
            return made;
        }
        fn setMessage(held: *H, call: *Call, value: Value) !void {
            if (!value.isObject()) return error.ExpectedObject;
            if (call.engine.level != held.level) {
                held.event.message.* = try app_binds.readMessage(call, held.event.arena, value);
                return;
            }
            const old = held.lent.message;
            held.lent.message = call.engine.dup(value);
            call.engine.free(old);
        }
        fn meta(held: *H, call: *Call) !Value {
            if (!held.lent.meta.isUndefined()) return call.engine.dup(held.lent.meta);
            const made = try call.engine.fromJson(.{ .object = held.event.meta });
            if (call.engine.level == held.level) held.lent.meta = call.engine.dup(made);
            return made;
        }
        fn setMeta(held: *H, call: *Call, value: Value) !void {
            const read = try call.engine.toJson(held.event.arena, value);
            if (read != .object) return error.ExpectedObject;
            held.event.meta = read.object;
            const old = held.lent.meta;
            held.lent.meta = .undef;
            call.engine.free(old);
        }
    };
    try engine.property(class, "mailer", P.client, null);
    try engine.property(class, "message", P.message, P.setMessage);
    if (comptime @hasField(Event, "meta")) try engine.property(class, "meta", P.meta, P.setMeta);
}

/// Takes what the script changed, before the handlers after it run. They see it as it then is.
pub fn apply(comptime Event: type, event: *Event, lent: *Lent, call: *Call) !void {
    const engine = call.engine;
    if (!lent.message.isUndefined()) event.message.* = try app_binds.readMessage(call, event.arena, lent.message);
    if (comptime @hasField(Event, "meta")) if (!lent.meta.isUndefined()) {
        const read = try engine.toJson(event.arena, lent.meta);
        if (read == .object) event.meta = read.object;
    };
}
