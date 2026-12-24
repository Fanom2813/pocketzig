// Ported from: tools/filesystem/internal/s3blob/s3/s3.go (HTTPClient)
//! The interface is `tools/net/client.zig`; this keeps the name the S3 driver knows it by.
const client = @import("../../net/client.zig");

pub const Header = client.Header;
pub const Request = client.Request;
pub const Response = client.Response;
pub const Client = client.Client;
pub const find = client.find;
