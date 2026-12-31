//! The Zig half of `.github/scripts/compare/rsa-diff.sh`: signs the messages .github/tools/rsadiff wrote
//! with the runner's RS256 signing (`zr_net.rs256Sign`: ring, through zr-net's C ABI), from the
//! same keys, and compares the signatures with Go's crypto/rsa SignPKCS1v15, byte for byte. A key
//! ring does not take (primes that are not a multiple of 512 bits, a modulus outside 2048 to 4096
//! bits) must be refused, and every other one signed.
//!
//!     rsacorpus <cases.jsonl>
//!
//! Prints every case where the signatures differ, or a key is refused that should be signed with
//! or the other way round, with the key (the keys are new each run), then counts.
const std = @import("std");
const zr_net = @import("zr_net");
const corpus = @import("corpus");

const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: rsacorpus <cases.jsonl>\n", .{});
        return 2;
    }
    var out_buf: [8192]u8 = undefined;
    var out_w: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    const cases = try Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
    var same: usize = 0;
    var refused: usize = 0;
    var differ: usize = 0;
    var lines = std.mem.splitScalar(u8, cases, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        var case_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer case_arena.deinit();
        const a = case_arena.allocator();
        const c = (try std.json.parseFromSliceLeaky(std.json.Value, a, l, .{})).object;
        var key: zr_net.RsaKey = undefined;
        inline for (@typeInfo(zr_net.RsaKey).@"struct".field_names) |name|
            @field(key, name) = try corpus.unhex(a, c.get(name).?.string);
        const msg = try corpus.unhex(a, c.get("msg").?.string);
        const want = try corpus.unhex(a, c.get("sig").?.string);
        const id = c.get("id").?.integer;
        const takes = ringTakes(key);
        var buf: [zr_net.rs256_max_len]u8 = undefined;
        if (zr_net.rs256Sign(&buf, key, msg)) |sig| {
            if (takes and std.mem.eql(u8, sig, want)) {
                same += 1;
                continue;
            }
            differ += 1;
            if (!takes)
                try out.print("DIFFERS  case {d}: signed with a key ring should refuse\n", .{id})
            else
                try out.print("DIFFERS  case {d}\n    Go:   {x}\n    ring: {x}\n", .{ id, want, sig });
        } else |e| {
            if (!takes) {
                refused += 1;
                continue;
            }
            differ += 1;
            try out.print("DIFFERS  case {d}: ring fails ({s}), Go signs {x}\n", .{ id, @errorName(e), want });
        }
        try out.print("    n {x}\n    d {x}\n    p {x}\n    q {x}\n    message {x}\n", .{ key.n, key.d, key.p, key.q, msg });
    }
    try out.print("\n{d} signatures the same, {d} keys refused as ring refuses them, {d} differ\n", .{ same, refused, differ });
    return if (differ == 0 and same > 0) 0 else 1;
}

/// Whether ring signs with a key Go made: a modulus of 2048 to 4096 bits (rounded up to whole
/// bytes at the bottom), two primes of half its bits each, a multiple of 512 bits.
fn ringTakes(k: zr_net.RsaKey) bool {
    const n = bits(k.n);
    const half = (n + 1) / 2;
    return n >= 2041 and n <= 4096 and half % 512 == 0 and bits(k.p) == half and bits(k.q) == half;
}

fn bits(be: []const u8) usize {
    const t = std.mem.trimStart(u8, be, &.{0});
    if (t.len == 0) return 0;
    return t.len * 8 - @clz(t[0]);
}
