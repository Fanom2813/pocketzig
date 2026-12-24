// Partial port of: apis/collection_import.go (missing: raw database diagnostics)
const hooks = @import("request_hooks.zig");
const Event = @import("../tools/router/Event.zig");
const validation = @import("../tools/validation/validation.zig");

pub fn apply(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const invalid = "An error occurred while loading the submitted data.";
    const body = e.bindBody() catch |err| return e.badRequestError(invalid, .{ .cause = err });
    const items = body.get("collections") orelse .null;
    const remove = body.get("deleteMissing") orelse .null;
    if (body != .object or (items != .array and items != .null) or (remove != .bool and remove != .null))
        return e.badRequestError(invalid, .none);
    var failure: @import("../core/events.zig").Failure = .{};
    if (items == .null or items.array.len == 0) {
        try failure.errors.field(e.arena, "collections", validation.required(true));
        return e.badRequestError("An error occurred while validating the submitted data.", .{ .fields = failure.errors });
    }
    for (items.array) |item| if (item != .object) return e.badRequestError(invalid, .none);
    var request: hooks.Import = .{ .api = a, .items = items.array, .delete_missing = remove == .bool and remove.bool };
    try hooks.trigger("on_collections_import_request", &request, &.{}, finish);
}

fn finish(request: *hooks.Import) Event.Error!void {
    const a = request.api;
    const e = a.event;
    var failure: @import("../core/events.zig").Failure = .{};
    @import("../core/collection_import.zig").importCollections(a.app, e.arena, request.items, request.delete_missing, &failure) catch |err| {
        if (failure.errors.filter() == null) try failure.errors.field(e.arena, "collections", validation.newError(
            "validation_collections_import_failure",
            try e.arena.print("Failed to import the collections configuration. Raw error:\n{s}", .{if (failure.message.len != 0) failure.message else @errorName(err)}),
        ));
        return e.badRequestError("Failed to import collections.", .{ .fields = failure.errors });
    };
    try @import("base.zig").noContent(e);
}
