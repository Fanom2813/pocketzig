//! Creates the databases of an empty data directory: compare-fresh <directory>. fresh.py compares them with the ones of gen_fresh.go.
const std = @import("std");
const bootstrap = @import("pocketzig").core.bootstrap;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var started = try bootstrap.bootstrap(std.heap.smp_allocator, init.io, args[1], .{});
    started.deinit();
}
