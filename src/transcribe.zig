//! Speech recognition through Apple's Speech Framework, called through the
//! Objective-C runtime (no headers). The edited timeline is mixed to a
//! temporary M4A first, so speech timestamps are already output time; the
//! result comes back on the main thread as subtitle cues.
const std = @import("std");
const nanoui = @import("nanoui");
const av = @import("av.zig");
const subtitles = @import("subtitles.zig");
const objc = av.objc;

const ca = std.heap.c_allocator;

pub const AuthStatus = enum { not_determined, denied, restricted, authorized };

pub fn authStatus() AuthStatus {
    const v = objc.msg(objc.NSInteger, objc.class("SFSpeechRecognizer"), "authorizationStatus", .{});
    return switch (v) {
        0 => .not_determined,
        1 => .denied,
        2 => .restricted,
        else => .authorized,
    };
}

pub const AuthDone = *const fn (ctx: *anyopaque, status: AuthStatus) void;

pub fn requestAuth(ctx: *anyopaque, done: AuthDone) void {
    const P = struct {
        ctx: *anyopaque,
        done: AuthDone,
        status: AuthStatus = .not_determined,
        fn answered(p: *@This(), v: objc.NSInteger) void {
            p.status = switch (v) {
                0 => .not_determined,
                1 => .denied,
                2 => .restricted,
                else => .authorized,
            };
            objc.dispatchMain(p, delivered);
        }
        fn delivered(raw: ?*anyopaque) callconv(.c) void {
            const p: *@This() = @ptrCast(@alignCast(raw.?));
            p.done(p.ctx, p.status);
            ca.destroy(p);
        }
    };
    const p = ca.create(P) catch {
        done(ctx, .denied);
        return;
    };
    p.* = .{ .ctx = ctx, .done = done };
    var block = objc.Block(P, &.{objc.NSInteger}).init(p, P.answered);
    objc.msg(void, objc.class("SFSpeechRecognizer"), "requestAuthorization:", .{@as(*anyopaque, @ptrCast(&block))});
}

pub const Done = *const fn (ctx: *anyopaque, seq: u64, cues: []const subtitles.Cue, err: ?[]const u8) void;

const Job = struct {
    ctx: *anyopaque,
    done: Done,
    seq: u64,
    temp_path: []u8,
    comp: av.Object,
    locale_copy: ?[]u8 = null,
    session: ?av.Object = null,
    recognizer: ?av.Object = null,
    request: ?av.Object = null,
    task: ?av.Object = null,
    cues: []subtitles.Cue = &.{},
    err: ?[]u8 = null,
    finished: bool = false,
};

/// Starts transcribing `comp` (a timeline audio composition, owned and
/// released by this job) for `locale` (empty: the system's).
pub fn start(comp: av.Object, locale: []const u8, seq: u64, ctx: *anyopaque, done: Done) void {
    const job = ca.create(Job) catch {
        objc.release(comp);
        done(ctx, seq, &.{}, "out of memory");
        return;
    };
    const ns: u64 = @intFromFloat(@max(0, av.CACurrentMediaTime() * 1000));
    const path = std.fmt.allocPrint(ca, "/tmp/nanoloom-transcribe-{d}-{d}.m4a", .{ ns, @intFromPtr(job) }) catch {
        ca.destroy(job);
        objc.release(comp);
        done(ctx, seq, &.{}, "out of memory");
        return;
    };
    std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {};
    job.* = .{ .ctx = ctx, .done = done, .seq = seq, .temp_path = path, .comp = comp, .locale_copy = ca.dupe(u8, locale) catch null };

    const pool = objc.Pool.push();
    defer pool.pop();
    const session = objc.msg(?av.Object, objc.class("AVAssetExportSession"), "exportSessionWithAsset:presetName:", .{ comp, av.AVAssetExportPresetAppleM4A }) orelse {
        fail(job, "Could not prepare the audio for transcription.");
        return;
    };
    job.session = objc.retain(session);
    objc.msg(void, session, "setOutputURL:", .{av.fileUrl(path)});
    objc.msg(void, session, "setOutputFileType:", .{av.AVFileTypeAppleM4A});
    var block = objc.Block(Job, &.{}).init(job, exported);
    objc.msg(void, session, "exportAsynchronouslyWithCompletionHandler:", .{@as(*anyopaque, @ptrCast(&block))});
}

fn exported(job: *Job) void {
    objc.dispatchMain(job, exportDelivered);
}

fn exportDelivered(raw: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    const pool = objc.Pool.push();
    defer pool.pop();
    const session = job.session orelse {
        finishOnMain(job);
        return;
    };
    if (objc.msg(i64, session, "status", .{}) != 3) {
        const why = av.errorText(objc.msg(?av.Object, session, "error", .{}));
        setErr(job, if (why.len > 0) why else "Could not export the audio for transcription.");
        finishOnMain(job);
        return;
    }
    startRecognition(job);
}

fn startRecognition(job: *Job) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const locale_id = job.locale_copy orelse "";
    const locale_obj = if (locale_id.len > 0)
        objc.msg(av.Object, objc.class("NSLocale"), "localeWithLocaleIdentifier:", .{objc.nsString(locale_id)})
    else
        objc.msg(av.Object, objc.class("NSLocale"), "currentLocale", .{});
    const recognizer = objc.msg(?av.Object, objc.alloc("SFSpeechRecognizer"), "initWithLocale:", .{locale_obj}) orelse {
        setErr(job, "Speech recognition is not available for this language.");
        finishOnMain(job);
        return;
    };
    job.recognizer = recognizer;
    if (!objc.msg(bool, recognizer, "isAvailable", .{})) {
        setErr(job, "Speech recognition is not available right now.");
        finishOnMain(job);
        return;
    }
    const request = objc.msg(?av.Object, objc.alloc("SFSpeechURLRecognitionRequest"), "initWithURL:", .{av.fileUrl(job.temp_path)}) orelse {
        setErr(job, "Could not create the speech request.");
        finishOnMain(job);
        return;
    };
    job.request = request;
    objc.msg(void, request, "setShouldReportPartialResults:", .{false});
    if (objc.msg(bool, recognizer, "supportsOnDeviceRecognition", .{})) {
        objc.msg(void, request, "setRequiresOnDeviceRecognition:", .{true});
    }
    var block = objc.Block(Job, &.{ ?av.Object, ?av.Object }).init(job, recognized);
    const task = objc.msg(?av.Object, recognizer, "recognitionTaskWithRequest:resultHandler:", .{ request, @as(*anyopaque, @ptrCast(&block)) }) orelse {
        setErr(job, "Speech recognition could not start.");
        finishOnMain(job);
        return;
    };
    job.task = objc.retain(task);
}

fn recognized(job: *Job, result: ?av.Object, err_obj: ?av.Object) void {
    if (job.finished) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    if (err_obj) |e| {
        const why = av.errorText(e);
        setErr(job, if (why.len > 0) why else "Speech recognition failed.");
        job.finished = true;
        objc.dispatchMain(job, finishOnMain);
        return;
    }
    const res = result orelse return;
    if (!objc.msg(bool, res, "isFinal", .{})) return;
    const transcription = objc.msg(av.Object, res, "bestTranscription", .{});
    const segments = objc.msg(av.Object, transcription, "segments", .{});
    const n = objc.msg(objc.NSUInteger, segments, "count", .{});
    const raw = ca.alloc(subtitles.SpeechSegment, n) catch {
        setErr(job, "out of memory");
        job.finished = true;
        objc.dispatchMain(job, finishOnMain);
        return;
    };
    defer ca.free(raw);
    for (0..n) |i| {
        const seg = objc.msg(av.Object, segments, "objectAtIndex:", .{@as(objc.NSUInteger, i)});
        const text = objc.fromNSString(objc.msg(av.Object, seg, "substring", .{}));
        raw[i] = .{
            .start = objc.msg(f64, seg, "timestamp", .{}),
            .duration = objc.msg(f64, seg, "duration", .{}),
            .text = ca.dupe(u8, text) catch "",
        };
    }
    job.cues = subtitles.groupSegments(ca, raw) catch &.{};
    for (raw) |r| if (r.text.len > 0) ca.free(@constCast(r.text));
    job.finished = true;
    objc.dispatchMain(job, finishOnMain);
}

fn setErr(job: *Job, why: []const u8) void {
    job.err = ca.dupe(u8, why) catch null;
}

fn fail(job: *Job, why: []const u8) void {
    setErr(job, why);
    finishOnMain(job);
}

fn finishOnMain(raw: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(raw.?));
    job.done(job.ctx, job.seq, job.cues, job.err);
    cleanup(job);
}

fn cleanup(job: *Job) void {
    for (job.cues) |c| ca.free(@constCast(c.text));
    if (job.cues.len > 0) ca.free(job.cues);
    if (job.err) |e| ca.free(e);
    std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), job.temp_path) catch {};
    if (job.locale_copy) |l| ca.free(l);
    ca.free(job.temp_path);
    if (job.task) |o| objc.msg(void, o, "cancel", .{});
    if (job.task) |o| objc.release(o);
    if (job.request) |o| objc.release(o);
    if (job.recognizer) |o| objc.release(o);
    if (job.session) |o| objc.release(o);
    objc.release(job.comp);
    ca.destroy(job);
}
