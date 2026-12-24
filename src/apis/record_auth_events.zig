// Partial port of: core/events.go (the request events of record sign-in)
//! What the hooks of `record_auth*.zig` receive. A handler may change the fields before it calls `next`.
const ApiEvent = @import("ApiEvent.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const Otp = @import("../core/otp_model.zig").Otp;
const auth = @import("../tools/auth/auth.zig");
const Provider = @import("../tools/auth/Provider.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

/// OnRecordAuthRequest: a token is about to be answered.
pub const Auth = struct {
    api: *ApiEvent,
    collection: *const Collection,
    record: *Record,
    token: Bytes,
    meta: json.Value = .null,
    auth_method: Bytes,
};
pub const WithPassword = struct {
    api: *ApiEvent,
    collection: *const Collection,
    /// Null when no record has the identity.
    record: ?*Record,
    identity: Bytes,
    identity_field: Bytes,
    password: Bytes,
};
pub const WithOAuth2 = struct {
    api: *ApiEvent,
    collection: *const Collection,
    provider_name: Bytes,
    provider: *const Provider,
    /// Null for a sign up.
    record: ?*Record,
    user: *auth.User,
    create_data: json.Object,
    is_new_record: bool,
    /// The link of the account to the record, if there is one.
    link: ?@import("../core/external_auth_model.zig").ExternalAuth = null,
};
/// The events that are about one record and nothing else.
pub const Subject = struct { api: *ApiEvent, collection: *const Collection, record: *Record };
pub const EmailChange = struct { api: *ApiEvent, collection: *const Collection, record: *Record, new_email: Bytes };
pub const OtpRequest = struct {
    api: *ApiEvent,
    collection: *const Collection,
    /// Null when no record has the email.
    record: ?*Record,
    password: Bytes,
};
pub const WithOtp = struct { api: *ApiEvent, collection: *const Collection, record: *Record, otp: Otp };
/// `token` and `password` are those of the request.
pub const PasswordReset = struct { api: *ApiEvent, collection: *const Collection, record: *Record, token: Bytes, password: Bytes };
