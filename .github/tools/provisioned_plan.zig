//! Prints what each provisioned default image is made from, as JSON, for provisioned-pin.sh.
//! Its `runner` module is only that file, so it runs without a build of the runner.

const std = @import("std");
const provisioned = @import("runner").provisioned;

const Plan = struct { base: []const u8, fingerprint: []const u8, script: []const u8, update: []const u8 };

pub fn main(init: std.process.Init) !void {
    var plans: std.enums.EnumFieldStruct(provisioned.Variant, Plan, null) = undefined;
    inline for (comptime std.enums.values(provisioned.Variant)) |v| {
        const fingerprint = provisioned.fingerprint(v);
        @field(plans, @tagName(v)) = .{
            .base = v.release().image(),
            .fingerprint = try init.arena.allocator().dupe(u8, &fingerprint),
            .script = v.script(),
            .update = provisioned.update_script,
        };
    }
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try std.json.Stringify.value(plans, .{}, &out.interface);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}
