//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/release/provisioned-pin.sh update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

const std = @import("std");
const Variant = @import("provisioned.zig").Variant;

pub const pins: std.enums.EnumFieldStruct(Variant, Pin, null) = .{
    .@"24.04-root" = .{ .fingerprint = "ac11f17f6c09", .digest = "sha256:9e3d25ac19b51e825ff91b2f802afbcaadab9e3ad4284ac0788a79d9d2852e16" },
    .@"24.04-runner" = .{ .fingerprint = "a7b5c7912056", .digest = "sha256:7791ae0b95ee0746e85b3a79c4ee2138014134b37a16a7f36df8b6c83d721f45" },
    .@"26.04-root" = .{ .fingerprint = "ff179ed57515", .digest = "sha256:6da2ba8328a43a2f7e1cf0b55927a87336fd684fb5a67d88f74fd00fcd8e9778" },
    .@"26.04-runner" = .{ .fingerprint = "5dd088a93376", .digest = "sha256:abedd35b499504b1023fcd765f5689b15c984014c380a40afda56e79aa7e20d2" },
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with the variant's name), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
