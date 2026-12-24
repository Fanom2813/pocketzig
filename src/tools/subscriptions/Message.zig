// Ported from: tools/subscriptions/message.go
//! A message for the channel of a client. It is reference counted and never changes, so that one buffer
//! serves every client that receives it.
const std = @import("std");
const Self = @This();
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

gpa: Allocator,
refs: std.atomic.Value(usize) = .init(1),
/// `name` and `data` share one allocation.
name: Bytes,
data: Bytes,

/// Copies both. The caller has one reference.
pub fn create(gpa: Allocator, name: Bytes, data: Bytes) !*Self {
    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);
    const buffer = try std.mem.concat(gpa, u8, &.{ name, data });
    self.* = .{ .gpa = gpa, .name = buffer[0..name.len], .data = buffer[name.len..] };
    return self;
}

pub fn retain(self: *Self) void {
    _ = self.refs.fetchAdd(1, .monotonic);
}

pub fn release(self: *Self) void {
    if (self.refs.fetchSub(1, .acq_rel) != 1) return;
    const gpa = self.gpa;
    gpa.free(self.name.ptr[0 .. self.name.len + self.data.len]);
    gpa.destroy(self);
}

/// Writes the message as a server-sent event.
pub fn writeSSE(self: *const Self, writer: *std.Io.Writer, event_id: Bytes) std.Io.Writer.Error!void {
    var parts = [_]Bytes{ "id:", event_id, "\nevent:", self.name, "\ndata:", self.data, "\n\n" };
    try writer.writeVecAll(&parts);
}

test "Message.WriteSSE" {
    const message = try create(std.testing.allocator, "test_name", "test_data");
    defer message.release();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try message.writeSSE(&out.writer, "test_id");
    try std.testing.expectEqualStrings("id:test_id\nevent:test_name\ndata:test_data\n\n", out.written());
}
