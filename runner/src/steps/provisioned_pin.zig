//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/release/provisioned-pin.sh update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

const std = @import("std");
const Variant = @import("provisioned.zig").Variant;

pub const pins: std.enums.EnumFieldStruct(Variant, Pin, null) = .{
    .@"24.04-root" = .{ .fingerprint = "6494da63be94", .digest = "sha256:99c0e5329412a8ed7f7211646d650dd2929ee8de4002d46d4cd6fd8a9c4cdb6c" },
    .@"24.04-runner" = .{ .fingerprint = "cdf8d76a02d6", .digest = "sha256:9379d7e910a3f6bc0a23efb338ca06c5a551e46968870075613000eee2ab7f0d" },
    .@"26.04-root" = .{ .fingerprint = "8728881a151a", .digest = "sha256:3e03f6d01d03ba33174695b3f297b2cd0b3323f09eeece077005396bb7ca4f1f" },
    .@"26.04-runner" = .{ .fingerprint = "2d8bdd334813", .digest = "sha256:98f4a91de341a23e6a62c8933be7fe2137d1f00d07645e0f3ffe06d0f9188876" },
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with the variant's name), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
