//! What keeps test support out of the runner. Every file in this directory asks `tests` as it is
//! compiled, which the compiler does only for a file that something reaches: an import used by
//! tests alone costs a build of the runner nothing, and one its own code uses does not compile.

pub fn tests() void {
    if (@import("builtin").is_test) return;
    // The comparison programs (.github/tools) use some of it too, on purpose.
    if (@import("root") != @import("../main.zig")) return;
    @compileError("runner/src/testing/ is for tests: the runner's own code must not use it");
}
