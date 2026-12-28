//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/provisioned-pin.sh update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

const std = @import("std");
const Variant = @import("provisioned.zig").Variant;

pub const pins: std.enums.EnumFieldStruct(Variant, Pin, null) = .{
    .@"24.04-root" = .{ .fingerprint = "a505df4244b8", .digest = "sha256:7c8568df85f5d3b325061f0ec193cb0116887be628d8d214d268dfba484d1c03" },
    .@"24.04-runner" = .{ .fingerprint = "d3e4c4bff6a2", .digest = "sha256:e0daa8b62db5d123870d25c5291141fdbc60fcd395246ff4e5575eb3f5a08050" },
    .@"26.04-root" = .{ .fingerprint = "42bdb10973b3", .digest = "sha256:e59fcbe070713886e305bc76cc7489f38036c97ee660ef406839073ca342b8f6" },
    .@"26.04-runner" = .{ .fingerprint = "a19fc3a69ddd", .digest = "sha256:8fba376bc728fec9ce3969da0f258e9741e73f8c5c19542ab108c88babb9d150" },
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with the variant's name), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
