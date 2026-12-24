// Partial port of: core/events.go (missing: integration with App.Hooks, auth, files and realtime)
const std = @import("std");
const ApiEvent = @import("ApiEvent.zig");
const Event = @import("../tools/router/Event.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const Hook = @import("../tools/hook.zig").Hook;

const sign_in = @import("record_auth_events.zig");

pub const Collections = struct { api: *ApiEvent, result: @import("../tools/search/provider.zig").Result([]const u8) };
pub const List = struct {
    api: *ApiEvent,
    collection: *const Collection,
    result: @import("../tools/search/provider.zig").Result(*Record),
};
pub const Single = struct {
    api: *ApiEvent,
    record: *Record,
    /// For create and update: whether the caller passes the manage rule. Decided before the hooks, as in Go.
    manage: bool = false,
};
pub const Schema = struct { api: *ApiEvent, collection: *Collection };
pub const Import = struct { api: *ApiEvent, items: []const @import("../tools/json.zig").Value, delete_missing: bool };
pub const Settings = struct { api: *ApiEvent, settings: *@import("../core/settings_model.zig").Settings };

pub const FileToken = struct { api: *ApiEvent, record: *Record, token: []const u8 };
pub const FileDownload = struct {
    api: *ApiEvent,
    collection: *const Collection,
    record: *Record,
    field: *const @import("../core/field.zig").Field,
    served_path: []const u8,
    served_name: []const u8,
    /// Where the file is read from.
    storage: *const @import("../tools/filesystem/Filesystem.zig"),
    /// Why the original is served in place of the thumb that was asked for.
    thumb_error: ?anyerror = null,
};

pub const RealtimeConnect = struct {
    api: *ApiEvent,
    client: *@import("../tools/subscriptions/Client.zig"),
    idle_timeout: std.Io.Duration = .fromSeconds(5 * 60),
    max_timeout: std.Io.Duration = .fromSeconds(30 * 60),
};
pub const RealtimeSubscribe = struct {
    api: *ApiEvent,
    client: *@import("../tools/subscriptions/Client.zig"),
    subscriptions: []const []const u8,
};

pub const Batch = struct {
    api: *ApiEvent,
    requests: []@import("batch.zig").Request,
    /// How long the transaction may take, by `clock`.
    timeout: std.Io.Duration,
    clock: Clock = .{},

    pub const Clock = struct {
        context: ?*anyopaque = null,
        read: *const fn (?*anyopaque, std.Io) std.Io.Timestamp = awake,

        fn awake(_: ?*anyopaque, io: std.Io) std.Io.Timestamp {
            return .now(io, .awake);
        }
    };
};

pub const Hooks = struct {
    on_batch_request: Hook(Batch),
    on_realtime_connect_request: Hook(RealtimeConnect),
    on_realtime_subscribe_request: Hook(RealtimeSubscribe),
    on_file_token_request: Hook(FileToken),
    on_file_download_request: Hook(FileDownload),
    on_collections_list_request: Hook(Collections),
    on_records_list_request: Hook(List),
    on_record_view_request: Hook(Single),
    on_record_create_request: Hook(Single),
    on_record_update_request: Hook(Single),
    on_record_delete_request: Hook(Single),
    on_collection_view_request: Hook(Schema),
    on_collection_create_request: Hook(Schema),
    on_collection_update_request: Hook(Schema),
    on_collection_delete_request: Hook(Schema),
    on_collections_import_request: Hook(Import),
    on_settings_list_request: Hook(Settings),
    on_settings_update_request: Hook(Settings),
    on_record_auth_request: Hook(sign_in.Auth),
    on_record_auth_with_password_request: Hook(sign_in.WithPassword),
    on_record_auth_with_oauth2_request: Hook(sign_in.WithOAuth2),
    on_record_auth_refresh_request: Hook(sign_in.Subject),
    on_record_request_password_reset_request: Hook(sign_in.Subject),
    on_record_confirm_password_reset_request: Hook(sign_in.PasswordReset),
    on_record_request_verification_request: Hook(sign_in.Subject),
    on_record_confirm_verification_request: Hook(sign_in.Subject),
    on_record_request_email_change_request: Hook(sign_in.EmailChange),
    on_record_confirm_email_change_request: Hook(sign_in.EmailChange),
    on_record_request_otp_request: Hook(sign_in.OtpRequest),
    on_record_auth_with_otp_request: Hook(sign_in.WithOtp),

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Hooks {
        var hooks: Hooks = undefined;
        inline for (@typeInfo(Hooks).@"struct".field_names) |name| @field(hooks, name) = .init(gpa, io);
        return hooks;
    }

    pub fn deinit(hooks: *Hooks) void {
        inline for (@typeInfo(Hooks).@"struct".field_names) |name| @field(hooks, name).deinit();
    }
};

pub fn trigger(comptime name: []const u8, request: anytype, tags: []const []const u8, comptime finish: fn (@TypeOf(request)) Event.Error!void) Event.Error!void {
    const hooks = request.api.hooks orelse return finish(request);
    const hook = &@field(hooks, name);
    if (hook.length() == 0) return finish(request);
    const Final = struct {
        fn call(_: void, r: @TypeOf(request)) anyerror!void {
            try finish(r);
        }
    };
    const e = request.api.event;
    @import("../core/events.zig").trigger(hook, e.arena, request, tags, {}, Final.call) catch |err| {
        if (e.failure != null) return error.Api;
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // Go's ToApiError: a plain error of a handler is a 400, or a 404 for a missing row or file.
        e.failure = try @import("../tools/router/ApiError.zig").from(e.arena, .{ .cause = err });
        return error.Api;
    };
}
