//! The app through its views, in ui.Tester (offscreen, no window): the
//! home screen lists the library's recording, a click opens it in the
//! editor, the preview shows its frame, the inspector's tabs switch, S
//! splits the clip under the playhead, and Export writes the file.
//! HOME is a temporary folder; nothing records the screen.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const App = @import("app.zig").App;
const view = @import("view.zig");
const theme = @import("theme.zig");
const testvideo = @import("testvideo.zig");
const snap = @import("snap.zig");

test "the library, the editor, a split and an export, through the views" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-ui";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const dir = home ++ "/Movies/Shitty Screen Studio/recording-1792477920";
    try testvideo.recording(gpa, io, dir, 3);
    theme.apply(true);
    var a = try App.init(gpa, io, home);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, view.view), .{ .width = 1240, .height = 820, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.3);
    try std.testing.expect(t.hasText("Ready when you are."));
    try std.testing.expect(t.hasText("Start recording"));
    try std.testing.expectEqual(@as(usize, 1), a.entries.len);
    try t.screenshot("/tmp/nanoloom-home.png");

    // The recording, by when it was made: opened in the editor.
    try t.clickText(a.entries[0].when);
    t.settle(0.3);
    try std.testing.expect(a.project != null);
    try std.testing.expect(t.hasText("Export…") and t.hasText("VIDEO") and t.hasText("ZOOMS"));
    // Its click at 1.5 s made a zoom.
    try std.testing.expectEqual(@as(usize, 1), a.project.?.zooms.items.len);
    a.player.?.seek(1.8, a.project.?.timeline);
    t.settle(0.3);
    try t.screenshot("/tmp/nanoloom-editor.png");
    try t.clickText("Motion");
    t.settle(0.2);
    try std.testing.expect(t.hasText("Cursor smoothing") and t.hasText("Auto from Clicks"));
    try t.screenshot("/tmp/nanoloom-editor-motion.png");

    // Design: the Color tab, a color behind the screen.
    try t.clickText("Design");
    t.settle(0.1);
    try t.clickText("Color");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Background") or t.containsText("BACKGROUND"));
    // The first color's swatch: a click picks it.
    a.project.?.edit();
    a.project.?.style.background_color = 0x3b6fb0;
    a.project.?.changed();
    t.settle(0.1);
    try t.screenshot("/tmp/nanoloom-editor-color.png");
    // Presets: Minimal's look.
    try t.clickText("Presets");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Minimal") and t.hasText("Social vertical"));
    try t.clickText("Minimal");
    t.settle(0.1);
    try std.testing.expectEqual(@as(?u24, 0x16140f), a.project.?.style.background_color);
    try std.testing.expectEqual(@as(f32, 40), a.project.?.style.padding);
    // An empty zoom track: a click adds a zoom there.
    a.project.?.zooms.clearRetainingCapacity();
    a.project.?.changed();
    t.settle(0.1);
    try std.testing.expect(t.hasText("Click or drag to add zoom on cursor"));
    const hint = t.findText("Click or drag to add zoom on cursor").?;
    t.click(hint.x - 200, hint.y + hint.h / 2);
    t.settle(0.1);
    try std.testing.expectEqual(@as(usize, 1), a.project.?.zooms.items.len);
    a.project.?.undo();
    a.project.?.undo();

    // S splits the clip under the playhead (1.8 s).
    t.typeText("s");
    t.settle(0.1);
    try std.testing.expectEqual(@as(usize, 2), a.project.?.timeline.slices.items.len);
    try std.testing.expect(t.hasText("Clip 2 of 2") or t.containsText("CLIP 2 OF 2"));
    // ⌘Z undoes it.
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    t.settle(0.1);
    try std.testing.expectEqual(@as(usize, 1), a.project.?.timeline.slices.items.len);

    // Subtitles: inject a cue, preview it, and write export.srt.
    try t.clickText("Subtitles");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Generate Subtitles") and t.hasText("Export SRT"));
    try std.testing.expect(t.hasText("Burn subtitles into video") and t.hasText("Merge into Video"));
    try t.clickText("Burn subtitles into video");
    t.settle(0.1);
    try std.testing.expect(!a.project.?.subtitle_style.burn_in);
    try t.clickText("Burn subtitles into video");
    t.settle(0.1);
    try std.testing.expect(a.project.?.subtitle_style.burn_in);
    a.project.?.setSubtitles(&.{.{ .start = 0.5, .end = 2.5, .text = "Hello subtitles" }});
    a.player.?.seek(1.0, a.project.?.timeline);
    t.settle(0.2);
    try std.testing.expect(t.hasText("Hello subtitles"));
    try t.screenshot("/tmp/nanoloom-editor-subtitles.png");
    try t.clickText("Export SRT");
    t.settle(0.1);
    try std.Io.Dir.cwd().access(io, dir ++ "/export.srt", .{});
    try std.Io.Dir.cwd().access(io, dir ++ "/export.vtt", .{});
    // Select the cue on its row and edit the text.
    a.project.?.selection = .{ .subtitle = 0 };
    a.cue_edit_for = 0;
    a.cue_text.set("Edited subtitle");
    t.settle(0.1);
    try std.testing.expectEqualStrings("Edited subtitle", a.project.?.subtitles.items[0].text);
    a.project.?.selection = .none;
    a.project.?.changed();

    // Export, run to its end.
    try t.clickText("Export…");
    var waited: f64 = 0;
    while (a.exporting != null) : (waited += 0.02) {
        if (waited > 60) return error.Timeout;
        nanoui.runFor(0.02);
        t.frame();
    }
    try std.testing.expectEqual(@as(?[]const u8, null), a.export_failed);
    try std.testing.expect(a.exported != null);
    t.settle(0.1);
    try std.testing.expect(t.hasText("Export finished"));
    try std.Io.Dir.cwd().access(io, dir ++ "/export.mp4", .{});
    // With S3 configured, the finished export offers an upload.
    const cfg = try @import("s3.zig").Config.fromText(gpa, "https://s3.us-west-2.amazonaws.com", "us-west-2", "my-takes", "AKIAEXAMPLE", "secret-example", "");
    a.s3.deinit(gpa);
    a.s3 = cfg;
    t.settle(0.1);
    try std.testing.expect(t.hasText("Upload to S3"));

    // Back to the library: the edits were saved.
    try t.clickText("Library");
    t.settle(0.2);
    try std.testing.expect(a.project == null and t.hasText("Ready when you are."));
}

test "the capture bar: Display or Window; a window picked from the list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-bar";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    theme.apply(false);
    var a = try App.init(gpa, io, home);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, @import("view_bar.zig").view), .{ .width = @as(f32, @floatCast(@import("view_bar.zig").width)), .height = 376, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(t.hasText("Display") and t.hasText("Region") and t.hasText("Window") and t.hasText("Record") and t.hasText("System audio"));
    try t.clickText("System audio");
    t.settle(0.1);
    try std.testing.expect(!a.recorder.system_audio);
    try t.screenshot("/tmp/nanoloom-bar.png");
    // Windows as ScreenCaptureKit would list them (no capture here).
    for ([_][2][]const u8{ .{ "Safari", "nanoui on GitHub" }, .{ "Zed", "capture.zig" } }, 0..) |w, i| {
        try a.recorder.windows.append(gpa, .{ .id = @intCast(100 + i), .app = try gpa.dupe(u8, w[0]), .title = try gpa.dupe(u8, w[1]), .width = 1200, .height = 800 });
    }
    a.bar_mode = .window;
    t.settle(0.1);
    try std.testing.expect(t.hasText("Pick a window below") and t.hasText("capture.zig"));
    try t.clickText("capture.zig");
    t.settle(0.1);
    try std.testing.expectEqual(@as(?u32, 101), a.bar_window);
    try std.testing.expectEqualStrings("Zed", a.barWindow().?.app);
    try t.screenshot("/tmp/nanoloom-bar-window.png");
}

test "a take that couldn't start says why across the card, in a narrow window too" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-failed";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    theme.apply(false);
    var a = try App.init(gpa, io, home);
    defer a.deinit();
    a.screen_access = false;
    a.recorder.state = .failed;
    a.recorder.failure = @import("capture.zig").no_access;
    a.recorder.needs_relaunch = true;
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, view.view), .{ .width = 900, .height = 760, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.2);
    try t.screenshot("/tmp/nanoloom-home-failed.png");
    // Words, not a column of letters; and the access card's buttons fit.
    const why = t.findText(a.recorder.failure) orelse return error.NoFailure;
    try std.testing.expect(why.w > 200 and why.h < 80);
    const again = t.findText("Check Again") orelse return error.NoButton;
    try std.testing.expect(again.x + again.w <= 900);
    // A permission just given takes a relaunch: the way to one is there.
    try std.testing.expect(t.hasText("Quit & Reopen"));

    // The capture bar says the same, with Quit & Reopen for Record.
    var b: ui.Tester = undefined;
    try b.init(gpa, .init(&a, @import("view_bar.zig").view), .{ .width = @as(f32, @floatCast(@import("view_bar.zig").width)), .height = 76, .theme = theme.ui() });
    defer b.deinit();
    b.settle(0.1);
    try b.screenshot("/tmp/nanoloom-bar-relaunch.png");
    try std.testing.expect(b.hasText("Quit & Reopen") and !b.hasText("Record"));
}

test "S3 settings: the dialog opens, saves a config and says it is connected" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-ui-s3";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    theme.apply(false);
    var a = try App.init(gpa, io, home);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, view.view), .{ .width = 1240, .height = 820, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.2);
    try std.testing.expect(t.hasText("S3 settings…"));
    try t.clickText("S3 settings…");
    t.settle(0.2);
    try std.testing.expect(t.hasText("S3 Upload") and t.hasText("Endpoint") and t.hasText("Secret key"));
    a.s3_endpoint.set("https://s3.us-west-2.amazonaws.com");
    a.s3_region.set("us-west-2");
    a.s3_bucket.set("my-takes");
    a.s3_access.set("AKIAEXAMPLE");
    a.s3_secret.set("secret-example");
    a.s3_prefix.set("nanoloom/clips");
    t.settle(0.1);
    try t.screenshot("/tmp/nanoloom-s3.png");
    try t.clickText("Save");
    t.settle(0.2);
    try std.testing.expect(a.s3.configured());
    try std.testing.expectEqualStrings("my-takes", a.s3.bucket);
    try std.testing.expectEqualStrings("nanoloom/clips", a.s3.prefix);
    try std.testing.expect(!a.s3_open);
    try std.testing.expect(t.hasText("S3 configured"));
    try std.Io.Dir.cwd().access(io, home ++ "/.config/nanoloom/s3.json", .{});
    var loaded = try @import("s3.zig").Config.load(gpa, io, home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqualStrings("secret-example", loaded.secret_key);
    // Clearing the connection fields disables S3, even with default region/prefix.
    a.openS3Settings();
    a.s3_endpoint.clear();
    a.s3_bucket.clear();
    a.s3_access.clear();
    a.s3_secret.clear();
    t.settle(0.1);
    try t.clickText("Save");
    t.settle(0.2);
    try std.testing.expect(!a.s3.configured());
    try std.testing.expect(t.hasText("S3 settings…"));
}

test "a webcam recording exposes picture-in-picture controls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-ui-webcam";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const dir = home ++ "/Movies/Shitty Screen Studio/recording-1792477921";
    try testvideo.recordingWithWebcam(gpa, io, dir, 2);
    theme.apply(false);
    var a = try App.init(gpa, io, home);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, view.view), .{ .width = 1240, .height = 820, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.2);
    try t.clickText(a.entries[0].when);
    t.settle(0.2);
    try std.testing.expect(a.project != null and a.project.?.webcam_path != null);
    try t.clickText("Motion");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Show webcam") and t.hasText("Mirror webcam") and t.hasText("Circular webcam"));
    t.scroll(1100, 500, -600);
    t.settle(0.1);
    try t.clickText("Circular webcam");
    t.settle(0.1);
    try std.testing.expect(a.project.?.style.camera_circle);
    try t.screenshot("/tmp/nanoloom-editor-webcam.png");
}

test "the region picker drags a clear rectangle and maps it to the display" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    theme.apply(false);
    var a = try App.init(gpa, io, "/tmp/nanoloom-test-region-ui");
    defer a.deinit();
    a.displays[0] = .{ .id = 7, .x = 100, .y = 50, .width = 400, .height = 300, .scale = 2, .main = true };
    a.display_count = 1;
    a.region_pick_display = 0;
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, @import("view_region.zig").view), .{ .width = 400, .height = 300, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(t.containsText("Hover to snap"));
    t.drag(50, 40, 250, 180);
    t.settle(0.1);
    const rg = a.region orelse return error.NoRegion;
    try std.testing.expectEqual(@as(u32, 7), rg.display.id);
    try std.testing.expectApproxEqAbs(@as(f64, 150), rg.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 90), rg.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 200), rg.w, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 140), rg.h, 1e-6);
    try std.testing.expectEqual(@as(@TypeOf(a.bar_mode), .region), a.bar_mode);
    try t.screenshot("/tmp/nanoloom-region-picker.png");
}

test "region picker snaps to a hovered window and click accepts it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    theme.apply(false);
    var a = try App.init(gpa, io, "/tmp/nanoloom-test-region-snap");
    defer a.deinit();
    a.displays[0] = .{ .id = 7, .x = 100, .y = 50, .width = 400, .height = 300, .scale = 2, .main = true };
    a.display_count = 1;
    a.region_pick_display = 0;
    a.region_snap.deinit();
    var wins = try gpa.alloc(snap.Window, 1);
    wins[0] = .{ .id = 55, .pid = 999999, .layer = 0, .rect = .{ .x = 150, .y = 90, .w = 200, .h = 140 }, .owner = try gpa.dupe(u8, "Test") };
    a.region_snap = .{ .gpa = gpa, .windows = wins };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, @import("view_region.zig").view), .{ .width = 400, .height = 300, .theme = theme.ui() });
    defer t.deinit();
    t.moveTo(100, 100);
    t.settle(0.05);
    const sn = a.currentRegionSnap() orelse return error.NoSnap;
    try std.testing.expectApproxEqAbs(@as(f64, 50), sn.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 40), sn.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 200), sn.w, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 140), sn.h, 1e-6);
    try t.screenshot("/tmp/nanoloom-region-snap.png");
    t.click(100, 100);
    t.settle(0.1);
    const rg = a.region orelse return error.NoRegion;
    try std.testing.expectApproxEqAbs(@as(f64, 150), rg.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 90), rg.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 200), rg.w, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 140), rg.h, 1e-6);
}

test "region snap tiers step from control to enclosing window" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    theme.apply(false);
    var a = try App.init(gpa, io, "/tmp/nanoloom-test-region-tiers");
    defer a.deinit();
    a.displays[0] = .{ .id = 7, .x = 100, .y = 50, .width = 400, .height = 300, .scale = 2, .main = true };
    a.display_count = 1;
    a.region_pick_display = 0;
    a.region_candidates.append(gpa, .{ .rect = .{ .x = 150, .y = 90, .w = 80, .h = 30 }, .kind = .control }) catch {};
    a.region_candidates.append(gpa, .{ .rect = .{ .x = 150, .y = 90, .w = 200, .h = 140 }, .kind = .window }) catch {};
    a.region_snap_index = 0;
    const first = a.currentRegionSnap().?;
    try std.testing.expectApproxEqAbs(@as(f64, 50), first.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 80), first.w, 1e-6);
    a.stepRegionSnap(1);
    try std.testing.expectEqual(@as(usize, 1), a.region_snap_index);
    const r = a.currentRegionSnap().?;
    try std.testing.expectApproxEqAbs(@as(f64, 50), r.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 200), r.w, 1e-6);
    a.stepRegionSnap(1);
    try std.testing.expectEqual(@as(usize, 0), a.region_snap_index);
}

test "region picker falls back to pixel visual detection without AX" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    theme.apply(false);
    var a = try App.init(gpa, io, "/tmp/nanoloom-test-region-visual");
    defer a.deinit();
    a.displays[0] = .{ .id = 7, .x = 0, .y = 0, .width = 300, .height = 220, .scale = 1, .main = true };
    a.display_count = 1;
    a.region_pick_display = 0;
    // Synthetic screenshot with a bright framed card x 40..180, y 30..130.
    const w: usize = 300;
    const h: usize = 220;
    const pixels = try gpa.alloc(u8, w * h * 4);
    for (0..w * h) |i| {
        pixels[i * 4 + 0] = 35;
        pixels[i * 4 + 1] = 35;
        pixels[i * 4 + 2] = 35;
        pixels[i * 4 + 3] = 255;
    }
    for (30..131) |yy| {
        for (40..181) |xx| {
            if (yy < 32 or yy > 128 or xx < 42 or xx > 178) {
                const i = (yy * w + xx) * 4;
                pixels[i + 0] = 225;
                pixels[i + 1] = 225;
                pixels[i + 2] = 225;
            }
        }
    }
    if (a.region_bitmap) |*b| b.deinit();
    a.region_bitmap = .{ .gpa = gpa, .width = w, .height = h, .stride = w * 4, .pixels = pixels };
    // A frozen window owning the card, with a fake PID so AX yields nothing.
    a.region_snap.deinit();
    var wins = try gpa.alloc(snap.Window, 1);
    wins[0] = .{ .id = 9, .pid = 999998, .layer = 0, .rect = .{ .x = 20, .y = 15, .w = 200, .h = 150 }, .owner = try gpa.dupe(u8, "Test") };
    a.region_snap = .{ .gpa = gpa, .windows = wins };
    a.refreshRegionSnap(100, 80);
    try std.testing.expect(a.region_candidates.items.len >= 2);
    var found = false;
    for (a.region_candidates.items) |c| {
        if (@abs(c.rect.x - 40) <= 3 and @abs(c.rect.y - 30) <= 3 and @abs(c.rect.w - 140) <= 4 and @abs(c.rect.h - 100) <= 4) found = true;
    }
    try std.testing.expect(found);
    // The whole window remains the last, outermost tier.
    try std.testing.expectEqual(snap.Kind.window, a.region_candidates.items[a.region_candidates.items.len - 1].kind);
}

test "home shows screen recording and accessibility permission states" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    theme.apply(false);
    var a = try App.init(gpa, io, "/tmp/nanoloom-test-permissions");
    defer a.deinit();
    a.screen_access = false;
    a.accessibility_access = false;
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&a, view.view), .{ .width = 1240, .height = 820, .theme = theme.ui() });
    defer t.deinit();
    t.settle(0.2);
    try std.testing.expect(t.hasText("Screen Recording") and t.hasText("Accessibility"));
    try std.testing.expect(t.hasText("Allow Accessibility…"));
    a.screen_access = true;
    a.accessibility_access = true;
    t.settle(0.1);
    try std.testing.expect(t.containsText("Optional · granted"));
    try std.testing.expect(!t.hasText("Allow Accessibility…"));
}
