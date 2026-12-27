//! LogSink (SPEC §5.1). The runner must work with `StdoutSink` alone; `PostgresSink` comes with M5.
const std = @import("std");
const linux = std.os.linux;
const redact = @import("redact.zig");
const pgsink = @import("pgsink.zig");

pub const Stream = enum { stdout, stderr };

/// Explicit because LogSink and CollectSink call each other.
pub const Error = std.Io.Writer.Error || std.mem.Allocator.Error;

pub const StdoutSink = struct {
    writer: *std.Io.Writer,
    secrets: []const []const u8 = &.{},
    /// `secrets` indexed, when they came from a `redact.Set` (see `LogSink.setSecretSet`).
    index: ?*const redact.Set = null,
    /// Set when several runners in the process share the sink: each line is written whole. Kept
    /// outside the sink: `LogSink`'s `switch (s.*)` copies the whole union, so a mutex in it was
    /// read, unlocked, while another job's thread held it (ThreadSanitizer, whenever two jobs
    /// log at once). A copied pointer is only ever read.
    lock: ?*Lock = null,
    /// `writer` is systemd's journal (`isJournal`): a step's lines are given to it at `debug`, and
    /// the runner's own stay at `info`. journald counts each of the two against a rate limit of its
    /// own, so a step that prints more than the limit loses its own lines there and none of the
    /// runner's, and `journalctl -p info` shows the runner's alone.
    journal: bool = false,

    /// Held for a whole line. A cancel taken in the console's write stays the writing task's: std's
    /// file writer turns `Canceled` into `WriteFailed` and keeps the `Canceled` in its `err`, which
    /// lost the cancel and left the cancelled task with uncancellable waits. The write itself stays
    /// a cancellation point, so a console whose reader has stalled (a wedged journald) does not
    /// hold a cancelled task; the line stays in the buffer for the next flush.
    pub const Lock = struct {
        io: std.Io,
        mu: std.Io.Mutex = .init,
        /// The console's file writer, when `writer` is its interface: its `err` says whether a
        /// write failed because it was cancelled.
        file: ?*std.Io.File.Writer = null,
        /// Where the holder's line starts in the console's output (`file.pos` and what is buffered,
        /// when the lock was taken): a cut line whose start was already written left the buffer
        /// empty, and only this says that something of it went out.
        line_start: u64 = 0,

        const Held = struct {
            lock: ?*Lock,

            fn give(h: Held) void {
                const k = h.lock orelse return;
                // Cleared when the lock was taken, so a `Canceled` here is this task's, from this
                // line: the task's status is `.canceled`, which `recancel` asks for.
                if (k.file) |f| if (f.err) |e| if (e == error.Canceled) {
                    f.err = null;
                    endCutLine(&f.interface, f.pos + f.interface.end > k.line_start);
                    k.io.recancel();
                };
                k.mu.unlock(k.io);
            }
        };

        /// A write cut part way leaves the line's start written or in the buffer and drops the piece
        /// that did not fit, its newline too: the line is ended here, in the buffer (no write, the
        /// task is cancelled), so the next one is not joined to it. `started`: something of the line
        /// was written or buffered (its newline is the last byte, so it was not reached).
        fn endCutLine(w: *std.Io.Writer, started: bool) void {
            if (!started) return;
            const kept = w.buffered();
            if (kept.len > 0 and kept[kept.len - 1] == '\n') return;
            const mark = " (cut)\n";
            const room = w.buffer.len - w.end;
            if (room == 0) {
                if (w.end == 0) return; // no buffer at all
                // A full buffer: its last byte gives way to the line's end.
                w.buffer[w.end - 1] = '\n';
                return;
            }
            const end = if (room >= mark.len) mark else "\n";
            @memcpy(w.buffer[w.end..][0..end.len], end);
            w.end += end.len;
        }

        fn take(l: ?*Lock) Held {
            const k = l orelse return .{ .lock = null };
            k.mu.lockUncancelable(k.io);
            if (k.file) |f| {
                f.err = null;
                k.line_start = f.pos + f.interface.end;
            }
            return .{ .lock = k };
        }
    };

    /// Buffered; never blocks on anything but the underlying writer.
    pub fn append(
        s: *StdoutSink,
        job_id: u64,
        step_number: u32,
        stream: Stream,
        line: []const u8,
    ) Error!void {
        const held = Lock.take(s.lock);
        defer held.give();
        var one: ConsoleLine = .init(s.writer, .{
            // Step 0 is the runner speaking about the job.
            .debug = s.journal and step_number > 0,
            .job = job_id,
            .step = step_number,
            .stream = stream,
        });
        try redact.writeWith(&one.interface, line, s.secrets, s.index);
        try one.finish();
        // Dev sink: show lines as they arrive so streaming is visible.
        try s.writer.flush();
    }

    /// A line from the runner itself, bare: a `[job 0 step 0 ...]` prefix would pass it off as
    /// some step's output.
    pub fn say(s: *StdoutSink, line: []const u8) Error!void {
        const held = Lock.take(s.lock);
        defer held.give();
        var one: ConsoleLine = .init(s.writer, null);
        try redact.writeWith(&one.interface, line, s.secrets, s.index);
        try one.finish();
        try s.writer.flush();
    }

    pub fn flush(s: *StdoutSink) Error!void {
        const held = Lock.take(s.lock);
        defer held.give();
        try s.writer.flush();
    }

    pub fn close(s: *StdoutSink) void {
        s.flush() catch {};
    }
};

/// Whether `fd` is the journal's own stream, as systemd says in `JOURNAL_STREAM` ("device:inode").
/// The variable is inherited, so by itself it does not say where this process's output goes.
pub fn isJournal(journal_stream: ?[]const u8, fd: linux.fd_t) bool {
    const said = journal_stream orelse return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return false;
    const colon = std.mem.indexOfScalar(u8, said, ':') orelse return false;
    const dev = std.fmt.parseInt(u64, said[0..colon], 10) catch return false;
    const ino = std.fmt.parseInt(u64, said[colon + 1 ..], 10) catch return false;
    return ino == st.ino and dev == deviceNumber(st.dev_major, st.dev_minor);
}

/// `st_dev` as the C library and systemd write it, from its two halves.
fn deviceNumber(major: u64, minor: u64) u64 {
    return (minor & 0xff) | (major & 0xfff) << 8 | (minor & ~@as(u64, 0xff)) << 12 | (major & ~@as(u64, 0xfff)) << 32;
}

/// One logged line as the console shows it (the job's own log keeps it as it was). A step's line is
/// written in pieces of at most `max_piece` bytes, each with the line's prefix: journald and
/// container engines start a new record at a length of their own (48 KiB and 16 KiB by default),
/// at a newline and, for journald, at a NUL, and a record with no prefix would not say whose it is.
/// The runner's own line has no prefix and stays one line. A carriage return inside a line is shown
/// as a space, and one at its end is left out.
const ConsoleLine = struct {
    interface: std.Io.Writer,
    out: *std.Io.Writer,
    /// Null for the runner's own line.
    from: ?From,
    /// Bytes of text in the piece under way.
    len: usize = 0,
    begun: bool = false,
    returns: bool = false,

    const max_piece = 8 * 1024;
    const From = struct { debug: bool, job: u64, step: u32, stream: Stream };

    fn init(out: *std.Io.Writer, from: ?From) ConsoleLine {
        return .{
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = &.{}, .end = 0 },
            .out = out,
            .from = from,
        };
    }

    /// Ends the line. A line of no text is still a line.
    fn finish(l: *ConsoleLine) Error!void {
        try l.begin();
        try l.out.writeByte('\n');
    }

    fn begin(l: *ConsoleLine) Error!void {
        if (l.begun) return;
        l.begun = true;
        const f = l.from orelse return;
        // journald takes a leading `<7>` as the record's level (sd-daemon(3)) and leaves it out.
        if (f.debug) try l.out.writeAll("<7>");
        try l.out.print("[job {d} step {d} {s}] ", .{ f.job, f.step, @tagName(f.stream) });
    }

    fn nextPiece(l: *ConsoleLine) Error!void {
        try l.finish();
        l.begun = false;
        l.len = 0;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const l: *ConsoleLine = @fieldParentPtr("interface", w);
        var n: usize = 0;
        for (data, 1..) |bytes, i| {
            for (0..if (i == data.len) splat else 1) |_| {
                l.text(bytes) catch return error.WriteFailed;
                n += bytes.len;
            }
        }
        return n;
    }

    fn text(l: *ConsoleLine, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const plain = std.mem.indexOfAny(u8, rest, "\n\r\x00") orelse rest.len;
            if (plain > 0) try l.plainText(rest[0..plain]);
            if (plain == rest.len) return;
            if (rest[plain] == '\r') {
                l.returns = true;
            } else if (l.from == null) {
                try l.plainText(" ");
            } else {
                l.returns = false;
                try l.nextPiece();
            }
            rest = rest[plain + 1 ..];
        }
    }

    fn plainText(l: *ConsoleLine, bytes: []const u8) Error!void {
        try l.begin();
        if (l.returns) {
            l.returns = false;
            try l.out.writeByte(' ');
            l.len += 1;
        }
        if (l.from == null) return l.out.writeAll(bytes);
        var rest = bytes;
        while (l.len + rest.len > max_piece) {
            var at = max_piece -| l.len;
            // Not inside a character: up to three more bytes finish it.
            while (at < rest.len and rest[at] & 0xc0 == 0x80 and l.len + at < max_piece + 3) at += 1;
            try l.out.writeAll(rest[0..at]);
            rest = rest[at..];
            l.len += at;
            if (rest.len == 0) return;
            try l.nextPiece();
            try l.begin();
        }
        try l.out.writeAll(rest);
        l.len += rest.len;
    }
};

/// `seq` is the line's place in its step's output, counted from 1 and assigned when the line is
/// logged rather than when it is sent. Everything downstream — the live feed's `startLine`, a
/// retry, an upload — can then say where a line belongs without counting arrivals, which is what
/// let the feed's numbering and the uploaded log's drift apart when a line was dropped at the cap.
pub const CollectedLine = struct { step: u32, seq: u64, ts_ms: i64, text: []const u8 };

/// A job's log on disk, written as it is logged, so that the copy the upload reads is not the only
/// copy and does not sit in memory for the length of the job. Other runners spool the same way:
/// Airflow's task handlers write a local file and serve it live, Buildkite's agent has
/// `--enable-job-log-tmpfile` (docs/RELATED.md, "Streaming a step's output").
///
/// A record is `<step> <seq> <ts_ms> <bytes>\n<text>\n`, length-prefixed so a line may contain
/// anything. Writing is best-effort: logging must never fail a job, so a failed write turns the
/// spool off for the rest of the job and falls back to keeping lines in memory.
pub const Spool = struct {
    file: std.Io.File,
    io: std.Io,
    buf: [8 * 1024]u8 = undefined,
    /// One writer for the spool's lifetime, so the file position advances: `File.writer` is
    /// positional and would put every record at the start. It points at `buf`, so a Spool must not
    /// be copied once it has been written to.
    w: ?std.Io.File.Writer = null,
    /// Bytes written, for the same cap the in-memory path has.
    bytes: usize = 0,
    /// The file's length: `bytes` and each record's header, which is what `read` reads back.
    file_bytes: usize = 0,
    /// Set when a write failed: the sink then keeps lines in memory instead.
    broken: bool = false,

    fn write(sp: *Spool, line: CollectedLine) void {
        // Not a cancellation point: a cancel taken here would turn the spool off for the rest of
        // the job and be lost to the task that was cancelled (see `StdoutSink.Lock`). A write to a
        // regular file does not wait on a reader, so nothing is held up by it.
        const protection = sp.io.swapCancelProtection(.blocked);
        defer _ = sp.io.swapCancelProtection(protection);
        if (sp.w == null) sp.w = sp.file.writerStreaming(sp.io, &sp.buf);
        const w = &sp.w.?.interface;
        w.print(
            "{d} {d} {d} {d}\n{s}\n",
            .{ line.step, line.seq, line.ts_ms, line.text.len, line.text },
        ) catch {
            sp.broken = true;
            return;
        };
        // Flushed per line: the point of the spool is that it is on disk before the job ends.
        w.flush() catch {
            sp.broken = true;
            return;
        };
        sp.bytes += line.text.len;
        sp.file_bytes += std.fmt.count(
            "{d} {d} {d} {d}\n",
            .{ line.step, line.seq, line.ts_ms, line.text.len },
        ) + line.text.len + 1;
    }

    /// Every record, in the order they were written. The caller owns the result.
    pub fn read(sp: *Spool, arena: std.mem.Allocator) ![]CollectedLine {
        var out: std.ArrayList(CollectedLine) = .empty;
        // A positional reader: it starts at the beginning whatever the write position is, and does
        // not disturb it.
        var buf: [64 * 1024]u8 = undefined;
        var r = sp.file.reader(sp.io, &buf);
        // The whole file. It was read up to `max_bytes`, the cap on the lines' text alone, so a log
        // near the cap had a file past it (its headers on top), the read failed, and the job's log
        // was uploaded empty.
        const all = r.interface.allocRemaining(arena, .limited(sp.file_bytes + 1)) catch
            return out.items;
        var rest = all;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            const header = rest[0..nl];
            rest = rest[nl + 1 ..];
            var it = std.mem.tokenizeScalar(u8, header, ' ');
            const step = std.fmt.parseInt(u32, it.next() orelse break, 10) catch break;
            const seq = std.fmt.parseInt(u64, it.next() orelse break, 10) catch break;
            const ts = std.fmt.parseInt(i64, it.next() orelse break, 10) catch break;
            const len = std.fmt.parseInt(usize, it.next() orelse break, 10) catch break;
            if (len >= rest.len) break; // and `len + 1` cannot overflow
            try out.append(arena, .{ .step = step, .seq = seq, .ts_ms = ts, .text = rest[0..len] });
            rest = rest[len + 1 ..];
        }
        return out.items;
    }
};

/// Redacts every line with the job's secrets, forwards it to `inner`, and keeps a timestamped copy
/// so the job's logs can be uploaded to GitHub once it finishes — on disk when a `spool` is set, in
/// memory otherwise. Either way it is capped; lines past the cap are forwarded and counted, not
/// kept. Redacting here, not in `inner`, keeps the job's secrets (which live as long as the job)
/// out of the runner's shared sinks.
pub const CollectSink = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    inner: *LogSink,
    secrets: []const []const u8 = &.{},
    index: ?*const redact.Set = null,
    lines: std.ArrayList(CollectedLine) = .empty,
    /// The line being logged, redacted. Reused, so a line costs memory only when it is kept in
    /// `lines`: redacting into the arena kept a copy of every line, past the cap and spooled ones
    /// too, and logging 200 MB grew the arena by 280 MB.
    redacted: std.ArrayList(u8) = .empty,
    /// What is kept, in bytes of text: `max_bytes`, smaller in tests.
    cap: usize = max_bytes,
    /// Where the lines go instead of `lines`, when the runner could open one.
    spool: ?*Spool = null,
    /// The last result of `collected`, so reading the spool twice at the end of a job reads the
    /// file once. Cleared by `append`, so a line logged in between is never missed.
    cache: ?[]const CollectedLine = null,
    /// The next sequence number for each step, indexed by step number.
    seqs: std.ArrayList(u64) = .empty,
    bytes: usize = 0,
    dropped: usize = 0,
    /// Told of every line as it is logged, redacted (the live log in GitHub's UI, see `live.zig`).
    listener: ?Listener = null,

    pub const max_bytes: usize = 64 * 1024 * 1024;

    /// Step numbers counted; a line under a larger one is kept unnumbered.
    const max_steps = 1 << 16;

    pub const Listener = struct {
        ptr: *anyopaque,
        onLine: *const fn (ptr: *anyopaque, step: u32, seq: u64, text: []const u8) void,
    };

    /// The next number for `step`, counted from 1. A line dropped at the cap still takes one, so a
    /// gap in what was kept is visible rather than silent.
    fn nextSeq(s: *CollectSink, step: u32) u64 {
        // Never grown past what a job can have (GitHub allows 1000 steps): a step number is read
        // from markers in a step's output, and one of 4000000000 grew this to 32 GB.
        if (step >= max_steps) return 0;
        while (s.seqs.items.len <= step) s.seqs.append(s.arena, 0) catch return 0;
        s.seqs.items[step] += 1;
        return s.seqs.items[step];
    }

    pub fn append(
        s: *CollectSink,
        job_id: u64,
        step_number: u32,
        stream: Stream,
        line: []const u8,
    ) Error!void {
        s.redacted.clearRetainingCapacity();
        var aw: std.Io.Writer.Allocating = .fromArrayList(s.arena, &s.redacted);
        defer s.redacted = aw.toArrayList();
        try redact.writeWith(&aw.writer, line, s.secrets, s.index);
        const text = aw.written();
        s.cache = null;
        const seq = s.nextSeq(step_number);
        // The number goes down with the line, so the database row and the line GitHub shows carry
        // the same one rather than two counters that happen to agree.
        // The console is a copy: a write cut there (a cancel, a closed pipe) does not lose the line
        // from the job's own log, which is kept below before the console's error is returned.
        const forwarded = s.inner.appendStep(job_id, step_number, seq, stream, text);
        if (s.listener) |l| l.onLine(l.ptr, step_number, seq, text);
        try s.keep(step_number, seq, text);
        return forwarded;
    }

    fn keep(s: *CollectSink, step_number: u32, seq: u64, text: []const u8) Error!void {
        if (s.bytes + text.len > s.cap) {
            s.dropped += 1;
            return;
        }
        s.bytes += text.len;
        var line_kept: CollectedLine = .{
            .step = step_number,
            .seq = seq,
            .ts_ms = std.Io.Clock.real.now(s.io).toMilliseconds(),
            .text = text,
        };
        if (s.spool) |sp| {
            if (!sp.broken) {
                sp.write(line_kept);
                if (!sp.broken) return;
            }
        }
        line_kept.text = try s.arena.dupe(u8, text);
        try s.lines.append(s.arena, line_kept);
    }

    pub fn flush(s: *CollectSink) Error!void {
        try s.inner.flush();
    }

    /// Every line the job logged and the sink kept: from the spool when there is one, and from
    /// memory otherwise — including the lines memory holds because a spool write failed part way.
    pub fn collected(s: *CollectSink, arena: std.mem.Allocator) []const CollectedLine {
        const sp = s.spool orelse return s.lines.items;
        if (s.cache) |c| return c;
        const spooled = sp.read(arena) catch return s.lines.items;
        const all = if (s.lines.items.len == 0)
            spooled
        else
            std.mem.concat(arena, CollectedLine, &.{ spooled, s.lines.items }) catch spooled;
        s.cache = all;
        return all;
    }

    /// What the sink has kept so far, to be read back line by line (`Kept`) rather than all at
    /// once as `collected` does. Lines logged after this are not in it.
    pub fn kept(s: *CollectSink) Kept {
        const sp = s.spool orelse return .{ .memory = s.lines.items };
        return .{ .spool = sp, .spool_bytes = sp.file_bytes, .memory = s.lines.items };
    }

    /// The inner sink is owned by the caller.
    pub fn close(s: *CollectSink) void {
        _ = s;
    }
};

/// A job's kept log, read back one line at a time: from the spool, then the lines memory holds
/// (all of them without a spool, the ones after a failed spool write otherwise). Reading the whole
/// spool into memory at the job's end (`CollectSink.collected`), then formatting it once for a
/// step and again for the job, grew the runner by over 1 GB after a 200 MB log; this holds one
/// line's header at a time, and its text goes from the file to wherever it is written.
pub const Kept = struct {
    spool: ?*Spool = null,
    /// The spool's length when this was taken: what was written after it is not read.
    spool_bytes: usize = 0,
    memory: []const CollectedLine = &.{},

    pub fn iterate(k: *const Kept, io: std.Io, buf: []u8) Iterator {
        return .{
            .kept = k,
            .reader = if (k.spool) |sp| sp.file.reader(io, buf) else null,
            .spool_left = k.spool_bytes,
        };
    }

    /// The lines in order. After `next`, the line's text is read with `writeText` or `textIs`, or
    /// skipped by the next `next`.
    pub const Iterator = struct {
        kept: *const Kept,
        /// Positional: each iterator reads the file from its start, whatever else reads or writes
        /// it.
        reader: ?std.Io.File.Reader,
        spool_left: usize,
        memory_next: usize = 0,
        /// Text of the current line not read yet (from the spool), and the newline after it.
        text_left: usize = 0,
        current: CollectedLine = undefined,

        /// The next line; its `text` is set only when it is held in memory. A cancel while the
        /// spool is read is `error.Canceled`, here and in `writeText` and `textIs`: the file
        /// reader gives it as `ReadFailed`, with its cause in `err`, and a caller would report a
        /// log that could not be read.
        pub fn next(it: *Iterator) !?CollectedLine {
            return it.nextLine() catch |e| return it.cause(e);
        }

        /// `e`, or `error.Canceled` when it is the reader's `ReadFailed` for a cancel.
        fn cause(it: *const Iterator, e: anyerror) anyerror {
            if (e == error.ReadFailed) if (it.reader) |r| if (r.err) |re| if (re == error.Canceled)
                return error.Canceled;
            return e;
        }

        fn nextLine(it: *Iterator) !?CollectedLine {
            if (it.reader) |*r| {
                try it.skipText();
                if (it.spool_left > 0) {
                    const header = try r.interface.takeDelimiterInclusive('\n');
                    it.spool_left -|= header.len;
                    var fields = std.mem.tokenizeScalar(u8, header[0 .. header.len - 1], ' ');
                    const step = try headerField(u32, &fields);
                    const seq = try headerField(u64, &fields);
                    const ts = try headerField(i64, &fields);
                    const len = try headerField(usize, &fields);
                    if (len >= it.spool_left) return error.BadSpool;
                    it.spool_left -= len + 1;
                    it.text_left = len + 1;
                    it.current = .{ .step = step, .seq = seq, .ts_ms = ts, .text = "" };
                    return it.current;
                }
            }
            if (it.memory_next == it.kept.memory.len) return null;
            it.current = it.kept.memory[it.memory_next];
            it.memory_next += 1;
            return it.current;
        }

        /// The current line's text's length.
        pub fn textLen(it: *const Iterator) usize {
            return if (it.text_left == 0) it.current.text.len else it.text_left - 1;
        }

        /// The current line's text, written to `w`.
        pub fn writeText(it: *Iterator, w: *std.Io.Writer) !void {
            return it.writeTextOf(w) catch |e| return it.cause(e);
        }

        fn writeTextOf(it: *Iterator, w: *std.Io.Writer) !void {
            if (it.text_left == 0) return w.writeAll(it.current.text);
            // Through the reader's buffer, not `streamExact`: a file reader streams into the
            // writer's buffer, and an HTTP request's body writer has none (`broker.send`), which
            // fails an assertion (`Writer.defaultRebase`) and took the runner down.
            const r = &it.reader.?.interface;
            var left = it.text_left - 1;
            while (left > 0) {
                const piece = try r.take(@min(left, r.buffer.len));
                try w.writeAll(piece);
                left -= piece.len;
            }
            try r.discardAll(1);
            it.text_left = 0;
        }

        /// Whether the current line's text is `s`.
        pub fn textIs(it: *Iterator, s: []const u8) !bool {
            return it.textIsOf(s) catch |e| return it.cause(e);
        }

        fn textIsOf(it: *Iterator, s: []const u8) !bool {
            if (it.text_left == 0) return std.mem.eql(u8, it.current.text, s);
            if (it.text_left != s.len + 1) return false;
            return std.mem.eql(u8, try it.reader.?.interface.peek(s.len), s);
        }

        fn skipText(it: *Iterator) !void {
            if (it.text_left == 0) return;
            try it.reader.?.interface.discardAll(it.text_left);
            it.text_left = 0;
        }

        fn headerField(comptime T: type, fields: *std.mem.TokenIterator(u8, .scalar)) !T {
            return std.fmt.parseInt(T, fields.next() orelse return error.BadSpool, 10);
        }
    };
};

/// Closed set of implementations; dispatch is a switch, so no vtable or allocation.
pub const LogSink = union(enum) {
    stdout: StdoutSink,
    collect: CollectSink,
    postgres: pgsink.PgSink,

    /// As `append`, with the line's number in its own step where the caller knows it. Only
    /// `CollectSink` does; everything else logs through `append`.
    pub fn appendStep(
        s: *LogSink,
        job_id: u64,
        step_number: u32,
        step_seq: ?u64,
        stream: Stream,
        line: []const u8,
    ) Error!void {
        return switch (s.*) {
            .postgres => |*p| p.appendStep(job_id, step_number, step_seq, stream, line),
            // The console and the collector show a line the same way whatever its number is.
            else => s.append(job_id, step_number, stream, line),
        };
    }

    pub fn append(
        s: *LogSink,
        job_id: u64,
        step_number: u32,
        stream: Stream,
        line: []const u8,
    ) Error!void {
        switch (s.*) {
            inline else => |*impl| try impl.append(job_id, step_number, stream, line),
        }
    }

    /// A line from the runner itself that belongs to no job (registering, waiting for work): the
    /// console prints it without a job and step, and no job's log, here or in the database, gets
    /// it. A message about one job goes through `append` with that job's id, to stay in its log.
    pub fn say(s: *LogSink, line: []const u8) Error!void {
        switch (s.*) {
            .stdout => |*o| try o.say(line),
            inline .collect, .postgres => |*impl| try impl.inner.say(line),
        }
    }

    /// The current redaction list.
    pub fn currentSecrets(s: *LogSink) []const []const u8 {
        return switch (s.*) {
            inline else => |*impl| impl.secrets,
        };
    }

    /// Replaces the redaction list (e.g. with a job's secrets once it is known).
    pub fn setSecrets(s: *LogSink, secrets: []const []const u8) void {
        switch (s.*) {
            .collect => |*c| {
                c.secrets = secrets;
                c.index = null;
            },
            .postgres => |*p| {
                p.secrets = secrets;
                p.index = null;
                p.inner.setSecrets(secrets);
            },
            inline else => |*impl| {
                impl.secrets = secrets;
                impl.index = null;
            },
        }
    }

    /// Replaces the redaction list with `set`'s, redacting through its index. Called again after
    /// each change to `set`, which can move its list.
    pub fn setSecretSet(s: *LogSink, set: *const redact.Set) void {
        switch (s.*) {
            .postgres => |*p| {
                p.secrets = set.all.items;
                p.index = set;
                p.inner.setSecretSet(set);
            },
            inline else => |*impl| {
                impl.secrets = set.all.items;
                impl.index = set;
            },
        }
    }

    pub fn flush(s: *LogSink) Error!void {
        switch (s.*) {
            inline else => |*impl| try impl.flush(),
        }
    }

    pub fn close(s: *LogSink) void {
        switch (s.*) {
            inline else => |*impl| impl.close(),
        }
    }
};

test "stdout sink formats and redacts" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var sink: LogSink = .{ .stdout = .{ .writer = &w, .secrets = &.{"s3cret"} } };
    try sink.append(7, 2, .stderr, "key=s3cret \x1b[31mred\x1b[0m");
    try sink.flush();
    try std.testing.expectEqualStrings("[job 7 step 2 stderr] key=*** \x1b[31mred\x1b[0m\n", w.buffered());
}

test "the runner's own lines carry no step prefix; a step's output does" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var console: LogSink = .{ .stdout = .{ .writer = &w, .secrets = &.{"s3cret"} } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var job: LogSink = .{
        .collect = .{ .arena = a.allocator(), .io = std.testing.io, .inner = &console },
    };
    try console.say("'zig-ci-1' listening for jobs (token s3cret)");
    try job.say("started 2 runners");
    try job.append(0, 0, .stderr, "Set up job");
    try std.testing.expectEqualStrings(
        "'zig-ci-1' listening for jobs (token ***)\n" ++
            "started 2 runners\n" ++
            "[job 0 step 0 stderr] Set up job\n",
        w.buffered(),
    );
    // Nor is it part of the job's log.
    try std.testing.expectEqual(@as(usize, 1), job.collect.lines.items.len);
}

test "every line the console shows of a step's output says whose it is" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var console: LogSink = .{ .stdout = .{ .writer = &out.writer, .secrets = &.{"s3cret"} } };
    const prefix = "[job 7 step 2 stdout] ";

    // Longer than a record of the journal or a container engine, a character across a cut, and a
    // secret where a cut would be.
    const long = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(long);
    @memset(long, 'x');
    const cut = ConsoleLine.max_piece;
    @memcpy(long[cut - 1 ..][0.."\u{20ac}".len], "\u{20ac}");
    @memcpy(long[2 * cut - 1 ..][0..6], "s3cret");
    try console.append(7, 2, .stdout, long);
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(gpa);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    while (lines.next()) |l| {
        try std.testing.expectStringStartsWith(l, prefix);
        try std.testing.expect(l.len < 16 * 1024);
        try std.testing.expect(std.unicode.utf8ValidateSlice(l));
        try shown.appendSlice(gpa, l[prefix.len..]);
    }
    const want = try std.mem.replaceOwned(u8, gpa, long, "s3cret", "***");
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, shown.items);

    out.clearRetainingCapacity();
    try console.append(7, 2, .stdout, "a\nb\x00c");
    try console.append(7, 2, .stdout, "10%\r20%\r");
    try console.append(7, 2, .stdout, "");
    try console.say("the runner's\nown\r\x00line");
    try std.testing.expectEqualStrings(prefix ++ "a\n" ++ prefix ++ "b\n" ++ prefix ++ "c\n" ++
        prefix ++ "10% 20%\n" ++ prefix ++ "\n" ++ "the runner's own  line\n", out.written());
}

test "the journal is given a step's lines at debug and the runner's own at its default level" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var console: LogSink = .{ .stdout = .{ .writer = &w, .journal = true } };
    try console.say("listening for jobs");
    try console.append(7, 0, .stdout, "job acquired");
    try console.append(7, 1, .stderr, "a\nb");
    try std.testing.expectEqualStrings("listening for jobs\n[job 7 step 0 stdout] job acquired\n" ++
        "<7>[job 7 step 1 stderr] a\n<7>[job 7 step 1 stderr] b\n", w.buffered());
}

test "output is the journal's when JOURNAL_STREAM names the descriptor's own file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var st: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(
        linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st),
    ));
    const dev = deviceNumber(st.dev_major, st.dev_minor);
    var buf: [64]u8 = undefined;
    try std.testing.expect(isJournal(try std.fmt.bufPrint(&buf, "{d}:{d}", .{ dev, st.ino }), file.handle));
    try std.testing.expect(!isJournal(try std.fmt.bufPrint(&buf, "{d}:{d}", .{ dev, st.ino + 1 }), file.handle));
    try std.testing.expect(!isJournal(try std.fmt.bufPrint(&buf, "{d}:{d}", .{ dev + 1, st.ino }), file.handle));
    try std.testing.expect(!isJournal(null, file.handle));
    try std.testing.expect(!isJournal("nonsense", file.handle));
    // sda1's, and one whose minor is over a byte, as stat(1) prints them.
    try std.testing.expectEqual(@as(u64, 0x801), deviceNumber(8, 1));
    try std.testing.expectEqual(@as(u64, 0x100802), deviceNumber(8, 0x102));
}

test "collect sink forwards, redacts and timestamps" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = std.testing.io, .inner = &inner } };
    sink.setSecrets(&.{"s3cret"});
    try sink.append(1, 2, .stdout, "token=s3cret ok");
    // The job's secrets stay with the job's sink; the shared sink gets redacted text.
    try std.testing.expectEqual(@as(usize, 0), inner.currentSecrets().len);
    try std.testing.expectEqualStrings("[job 1 step 2 stdout] token=*** ok\n", w.buffered());
    const c = sink.collect;
    try std.testing.expectEqual(@as(usize, 1), c.lines.items.len);
    try std.testing.expectEqual(@as(u32, 2), c.lines.items[0].step);
    try std.testing.expectEqualStrings("token=*** ok", c.lines.items[0].text);
    try std.testing.expect(c.lines.items[0].ts_ms > 0);
}

test "collect sink numbers each step's lines from one, and a dropped line still takes a number" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = std.testing.io, .inner = &inner } };

    // Two steps, interleaved: each counts its own lines.
    try sink.append(1, 1, .stdout, "one");
    try sink.append(1, 2, .stdout, "a");
    try sink.append(1, 1, .stdout, "two");
    try sink.append(1, 2, .stdout, "b");
    const seqs = [_]u64{ 1, 1, 2, 2 };
    const steps = [_]u32{ 1, 2, 1, 2 };
    for (sink.collect.lines.items, seqs, steps) |l, seq, step| {
        try std.testing.expectEqual(seq, l.seq);
        try std.testing.expectEqual(step, l.step);
    }

    // A step number no job has (a step can print a marker naming one) is kept unnumbered, without
    // growing the count to it: 4000000000 counters were 32 GB.
    try sink.append(1, 4_000_000_000, .stdout, "forged");
    try std.testing.expectEqual(@as(u64, 0), sink.collect.lines.items[4].seq);
    try std.testing.expect(sink.collect.seqs.items.len < 100);
    sink.collect.lines.items.len = 4;

    // Past the cap a line is forwarded and counted but not kept — and it still takes its number, so
    // the next line that is kept does not quietly inherit it. A gap in the numbers is the record of
    // a gap in the log.
    sink.collect.bytes = CollectSink.max_bytes;
    try sink.append(1, 1, .stdout, "dropped");
    try std.testing.expectEqual(@as(usize, 1), sink.collect.dropped);
    sink.collect.bytes = 0;
    try sink.append(1, 1, .stdout, "kept");
    const last = sink.collect.lines.items[sink.collect.lines.items.len - 1];
    try std.testing.expectEqual(@as(u64, 4), last.seq);
    try std.testing.expectEqualStrings("kept", last.text);
}

test "a spooled job's lines come back from disk, in order, with their numbers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    defer file.close(std.testing.io);

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var spool: Spool = .{ .file = file, .io = std.testing.io };
    var sink: LogSink = .{ .collect = .{
        .arena = a.allocator(),
        .io = std.testing.io,
        .inner = &inner,
        .spool = &spool,
    } };

    try sink.append(1, 1, .stdout, "first");
    try sink.append(1, 2, .stdout, "other step");
    // A line with a newline in it: the record is length-prefixed, so it survives whole.
    try sink.append(1, 1, .stdout, "two\nlines");

    // Nothing is held in memory for the length of the job.
    try std.testing.expectEqual(@as(usize, 0), sink.collect.lines.items.len);

    const back = sink.collect.collected(a.allocator());
    try std.testing.expectEqual(@as(usize, 3), back.len);
    try std.testing.expectEqual(@as(u32, 1), back[0].step);
    try std.testing.expectEqual(@as(u64, 1), back[0].seq);
    try std.testing.expectEqualStrings("first", back[0].text);
    try std.testing.expectEqual(@as(u32, 2), back[1].step);
    try std.testing.expectEqual(@as(u64, 1), back[1].seq);
    try std.testing.expectEqual(@as(u64, 2), back[2].seq);
    try std.testing.expectEqualStrings("two\nlines", back[2].text);
}

test "a cancel while a kept log is read from its spool is a cancel, not a log that cannot be read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "spool", .{ .read = true });
    defer file.close(io);

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var spool: Spool = .{ .file = file, .io = io };
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = io, .inner = &inner, .spool = &spool } };
    try sink.append(1, 1, .stdout, "first");
    try sink.append(1, 2, .stdout, "second");
    const kept = sink.collect.kept();

    const Task = struct {
        kept: *const Kept,
        next: anyerror!?CollectedLine = null,

        fn run(t: *@This()) void {
            // Waits until it is cancelled, then takes the cancel up again: it is pending when the
            // spool is read, as when a job is cancelled while its log goes up.
            std.testing.io.sleep(.fromSeconds(600), .awake) catch {};
            std.testing.io.recancel();
            var read_buf: [256]u8 = undefined;
            var it = t.kept.iterate(std.testing.io, &read_buf);
            t.next = it.next();
        }
    };
    var t: Task = .{ .kept = &kept };
    var task = try io.concurrent(Task.run, .{&t});
    task.cancel(io);
    try std.testing.expectError(error.Canceled, t.next);
}

test "a spool whose lines are near the cap comes back whole, headers and all" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    defer file.close(std.testing.io);
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var spool: Spool = .{ .file = file, .io = std.testing.io };

    // 64 lines just under 1 MiB: their text is under the cap, the file with its headers is over it.
    const text = try a.allocator().alloc(u8, 1024 * 1024 - 8);
    @memset(text, 'x');
    for (0..64) |i| spool.write(.{ .step = 1, .seq = i + 1, .ts_ms = 0, .text = text });
    try std.testing.expect(!spool.broken);
    try std.testing.expect(spool.bytes <= CollectSink.max_bytes);
    try std.testing.expect(spool.file_bytes > CollectSink.max_bytes);

    const back = try spool.read(a.allocator());
    try std.testing.expectEqual(@as(usize, 64), back.len);
    try std.testing.expectEqual(@as(u64, 64), back[63].seq);
    try std.testing.expectEqual(text.len, back[63].text.len);
}

test "a spool that breaks falls back to memory, and both halves come back" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    // Marked broken from the start: a disk that stopped taking writes, without needing one.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    defer file.close(std.testing.io);
    var spool: Spool = .{ .file = file, .io = std.testing.io, .broken = true };
    var sink: LogSink = .{ .collect = .{
        .arena = a.allocator(),
        .io = std.testing.io,
        .inner = &inner,
        .spool = &spool,
    } };
    try sink.append(1, 1, .stdout, "kept in memory");
    const back = sink.collect.collected(a.allocator());
    try std.testing.expectEqual(@as(usize, 1), back.len);
    try std.testing.expectEqualStrings("kept in memory", back[0].text);
}

test "a spool is read once for two callers, and again after a new line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    defer file.close(std.testing.io);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var inner: LogSink = .{ .stdout = .{ .writer = &w } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var spool: Spool = .{ .file = file, .io = std.testing.io };
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = std.testing.io, .inner = &inner, .spool = &spool } };

    try sink.append(1, 1, .stdout, "one");
    const first = sink.collect.collected(a.allocator());
    const again = sink.collect.collected(a.allocator());
    try std.testing.expectEqual(first.ptr, again.ptr); // the same read, not a second one
    try sink.append(1, 1, .stdout, "two");
    const after = sink.collect.collected(a.allocator());
    try std.testing.expectEqual(@as(usize, 2), after.len);
}

test "the collector's memory is what it keeps: nothing past the cap, nothing it spools" {
    var dbuf: [256]u8 = undefined;
    var disc: std.Io.Writer.Discarding = .init(&dbuf);
    var inner: LogSink = .{ .stdout = .{ .writer = &disc.writer } };
    var line: [100]u8 = undefined;
    @memset(&line, 'x');
    @memcpy(line[0..6], "s3cret");
    var want: [97]u8 = undefined;
    @memcpy(want[0..3], "***");
    @memset(want[3..], 'x');

    // In memory, with a cap of ten lines: the 1990 lines past it are forwarded and counted.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = std.testing.io, .inner = &inner, .cap = 1000 } };
    sink.setSecrets(&.{"s3cret"});
    try sink.append(1, 1, .stdout, &line);
    const before = a.queryCapacity();
    for (1..2000) |_| try sink.append(1, 1, .stdout, &line);
    try std.testing.expectEqual(@as(usize, 10), sink.collect.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1990), sink.collect.dropped);
    try std.testing.expectEqualStrings(&want, sink.collect.lines.items[9].text);
    // Each line was redacted into the arena before the cap was checked: 300 KB here, 280 MB for
    // 200 MB logged.
    try std.testing.expect(a.queryCapacity() - before < 16 * 1024);

    // Spooled: nothing stays in memory, however much is logged.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
    defer file.close(std.testing.io);
    var b: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer b.deinit();
    var spool: Spool = .{ .file = file, .io = std.testing.io };
    var spooled: LogSink = .{ .collect = .{ .arena = b.allocator(), .io = std.testing.io, .inner = &inner, .spool = &spool } };
    spooled.setSecrets(&.{"s3cret"});
    try spooled.append(1, 1, .stdout, &line);
    const spool_before = b.queryCapacity();
    for (1..2000) |_| try spooled.append(1, 1, .stdout, &line);
    try std.testing.expect(b.queryCapacity() - spool_before < 16 * 1024);
    const back = spooled.collect.collected(b.allocator());
    try std.testing.expectEqual(@as(usize, 2000), back.len);
    try std.testing.expectEqualStrings(&want, back[1999].text);
}

test "a cancel taken while a line is logged stays the cancelled task's: the lines and the spool survive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer out_file.close(io);
    const spool_file = try tmp.dir.createFile(io, "spool", .{ .read = true });
    defer spool_file.close(io);

    var out_buf: [256]u8 = undefined;
    var out = out_file.writerStreaming(io, &out_buf);
    var lock: StdoutSink.Lock = .{ .io = io, .file = &out };
    var inner: LogSink = .{ .stdout = .{ .writer = &out.interface, .lock = &lock } };
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var spool: Spool = .{ .file = spool_file, .io = io };
    var sink: LogSink = .{ .collect = .{ .arena = a.allocator(), .io = io, .inner = &inner, .spool = &spool } };

    const Task = struct {
        sink: *LogSink,
        io: std.Io,
        /// Whether the cancel was still pending after each write.
        kept: [3]bool = .{ false, false, false },

        fn run(t: *@This()) void {
            // Waits until it is cancelled, then takes the cancel up again: it is pending while the
            // task logs, as when `finish` cancels a sender that is about to say why the feed was lost.
            t.io.sleep(.fromSeconds(60), .awake) catch {};
            t.io.recancel();
            t.sink.say("the feed was lost") catch {};
            t.kept[0] = std.meta.isError(t.io.checkCancel());
            if (!t.kept[0]) return;
            t.io.recancel();
            t.sink.append(1, 1, .stdout, "a step's line") catch {};
            t.kept[1] = std.meta.isError(t.io.checkCancel());
            if (!t.kept[1]) return;
            t.io.recancel();
            // Longer than the console's buffer: its write is cut part way.
            const long: [600]u8 = @splat('x');
            t.sink.append(1, 2, .stdout, &long) catch {};
            t.kept[2] = std.meta.isError(t.io.checkCancel());
        }
    };
    var t: Task = .{ .sink = &sink, .io = io };
    var task = try io.concurrent(Task.run, .{&t});
    task.cancel(io);

    try std.testing.expect(t.kept[0]);
    try std.testing.expect(t.kept[1]);
    try std.testing.expect(t.kept[2]);
    try std.testing.expect(!spool.broken);
    // The job's own log has every line, the cut one whole.
    const collected = sink.collect.collected(a.allocator());
    try std.testing.expectEqual(@as(usize, 2), collected.len);
    try std.testing.expectEqual(@as(usize, 600), collected[1].text.len);
    // The console's writes were cut by the cancel; the lines wait in its buffer for the next flush.
    try sink.flush();
    var read_buf: [256]u8 = undefined;
    var r = out_file.reader(io, &read_buf);
    var got: [1024]u8 = undefined;
    const n = try r.interface.readSliceShort(&got);
    // The cut line is ended where it was cut, so the next line starts on its own.
    try std.testing.expectEqualStrings(
        "the feed was lost\n[job 1 step 1 stdout] a step's line\n[job 1 step 2 stdout]  (cut)\n",
        got[0..n],
    );
}

test "a cut console line is ended once: after its start was written, buffered, or not at all" {
    var buf: [16]u8 = undefined;
    // Its start already written (the buffer drained, then the cut): ended all the same.
    var w: std.Io.Writer = .fixed(&buf);
    StdoutSink.Lock.endCutLine(&w, true);
    try std.testing.expectEqualStrings(" (cut)\n", w.buffered());
    // Nothing of it went out: nothing to end.
    w = .fixed(&buf);
    StdoutSink.Lock.endCutLine(&w, false);
    try std.testing.expectEqualStrings("", w.buffered());
    // Its start in the buffer.
    w = .fixed(&buf);
    try w.writeAll("[job 1] ab");
    StdoutSink.Lock.endCutLine(&w, true);
    try std.testing.expectEqualStrings("[job 1] ab\n", w.buffered());
    // A line already ended (a cancel in the last flush).
    w = .fixed(&buf);
    try w.writeAll("done\n");
    StdoutSink.Lock.endCutLine(&w, true);
    try std.testing.expectEqualStrings("done\n", w.buffered());
    // Room for less than the mark: the newline alone.
    w = .fixed(&buf);
    try w.writeAll("0123456789abc");
    StdoutSink.Lock.endCutLine(&w, true);
    try std.testing.expectEqualStrings("0123456789abc\n", w.buffered());
    // No room left: the last byte gives way, nothing is written past the buffer.
    w = .fixed(&buf);
    try w.writeAll("0123456789abcdef");
    StdoutSink.Lock.endCutLine(&w, true);
    try std.testing.expectEqualStrings("0123456789abcde\n", w.buffered());
}
