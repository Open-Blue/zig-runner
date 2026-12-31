//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/release/provisioned-pin.sh update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

const std = @import("std");
const Variant = @import("provisioned.zig").Variant;

pub const pins: std.enums.EnumFieldStruct(Variant, Pin, null) = .{
    .@"24.04-root" = .{ .fingerprint = "", .digest = "" },
    .@"24.04-runner" = .{ .fingerprint = "", .digest = "" },
    .@"26.04-root" = .{ .fingerprint = "", .digest = "" },
    .@"26.04-runner" = .{ .fingerprint = "", .digest = "" },
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with the variant's name), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
