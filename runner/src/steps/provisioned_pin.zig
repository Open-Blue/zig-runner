//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/release/provisioned-pin.sh update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

const std = @import("std");
const Variant = @import("provisioned.zig").Variant;

pub const pins: std.enums.EnumFieldStruct(Variant, Pin, null) = .{
    .@"24.04-root" = .{ .fingerprint = "59480b2ac893", .digest = "sha256:0a5022561d7daae74504fa74e718bcfb42c439b1c167688c8a44fb4044178a3d" },
    .@"24.04-runner" = .{ .fingerprint = "64fac0dfacb8", .digest = "sha256:0e207d4ea8be4375057188b739793427920315d8bcffee35468012046e158a49" },
    .@"26.04-root" = .{ .fingerprint = "07c424210f5d", .digest = "sha256:2b5215a66bda9f1fa5c1ba14871e9a04acc064abee6fea93e64af2eb8b102262" },
    .@"26.04-runner" = .{ .fingerprint = "a5f3025da712", .digest = "sha256:99c31ce9f2a2df2fcdfd47c6ae45ed3e6a52257125f8c9d69458edfca9a86048" },
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with the variant's name), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
