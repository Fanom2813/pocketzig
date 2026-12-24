// Ported from: tools/template/renderer.go
const Renderer = @This();
const std = @import("std");
const Template = @import("Template.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = Template.Error || error{InvalidTemplate};

/// Set for a renderer that was loaded: who frees it, and its template.
gpa: ?Allocator = null,
/// The registry's cache and every caller that loaded it hold one.
refs: std.atomic.Value(usize) = .init(1),
/// Null when there is nothing to render.
template: ?*Template = null,
/// The set of a loaded renderer. It holds the messages of a failed load too.
owned: ?*Template = null,
/// The template that is rendered.
name: Bytes = "",
parse_error: ?Bytes = null,
/// Why the template can not be escaped.
escape_error: ?Bytes = null,

pub fn retain(self: *Renderer) void {
    _ = self.refs.fetchAdd(1, .monotonic);
}

pub fn release(self: *Renderer) void {
    const gpa = self.gpa orelse return;
    if (self.refs.fetchSub(1, .acq_rel) != 1) return;
    if (self.owned) |template| {
        template.deinit();
        gpa.destroy(template);
    }
    gpa.destroy(self);
}

/// Renders with `data` as the dot. The result and the message of `diag` live in `arena`.
pub fn render(self: *const Renderer, arena: Allocator, data: Template.Value, diag: *Template.Diagnostic) Error!Bytes {
    return self.renderWith(arena, data, null, diag);
}

/// `render` with `funcs`, if not null, in place of the functions of the set: the same names, for this call only.
pub fn renderWith(self: *const Renderer, arena: Allocator, data: Template.Value, funcs: ?*const Template.Funcs, diag: *Template.Diagnostic) Error!Bytes {
    if (self.parse_error) |message| {
        // A copy: the renderer may be released before the message is read.
        diag.message = try arena.dupe(u8, message);
        return error.TemplateParse;
    }
    const template = self.template orelse {
        diag.message = "invalid or nil template";
        return error.InvalidTemplate;
    };
    if (self.escape_error) |message| {
        diag.message = try arena.dupe(u8, message);
        return error.TemplateExec;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    // The writer only fails when it has no memory left.
    template.executeWith(arena, &out.writer, self.name, data, funcs orelse &template.funcs, diag) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    return out.written();
}
