//! The transparent region picker: a dim layer over one display with a
//! clear rectangle dragged on it. Releasing keeps the region and returns
//! to the capture bar; Escape (or a click without a drag) cancels.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const App = @import("app.zig").App;

const min_w: f32 = 40;
const min_h: f32 = 30;

pub fn view(a: *App, c: *ui.Context) void {
    if (c.shortcut(.{ .key = ui.Shortcut.escape })) {
        a.cancelRegionPicker();
        return;
    }
    const w = c.size.w;
    const h = c.size.h;
    const mx = std.math.clamp(c.input.mouse.x, 0, w);
    const my = std.math.clamp(c.input.mouse.y, 0, h);
    if (a.bar_mode == .region and !a.region_dragging) {
        // Reached through the bar's "click to reselect" without starting a
        // new drag yet: wait for a press.
    }
    if (c.input.pressed) {
        a.region_dragging = true;
        a.region_from = .{ mx, my };
        a.region_to = .{ mx, my };
    }
    if (a.region_dragging and c.input.down) a.region_to = .{ mx, my };
    if (a.region_dragging and !c.input.down) {
        const x0 = @min(a.region_from[0], a.region_to[0]);
        const y0 = @min(a.region_from[1], a.region_to[1]);
        const rw = @abs(a.region_to[0] - a.region_from[0]);
        const rh = @abs(a.region_to[1] - a.region_from[1]);
        if (rw >= min_w and rh >= min_h) {
            a.finishRegion(x0, y0, rw, rh);
        } else {
            a.cancelRegionPicker();
        }
        return;
    }

    const root = ui.div(c).sizeFull();
    defer root.end();
    const dim = ui.Color.black.alpha(0.42);
    var rx: f32 = 0;
    var ry: f32 = 0;
    var rw: f32 = 0;
    var rh: f32 = 0;
    const selecting = a.region_dragging;
    if (selecting) {
        rx = @min(a.region_from[0], a.region_to[0]);
        ry = @min(a.region_from[1], a.region_to[1]);
        rw = @abs(a.region_to[0] - a.region_from[0]);
        rh = @abs(a.region_to[1] - a.region_from[1]);
    }
    if (!selecting or rw <= 1 or rh <= 1) {
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = 0 }, .width = .{ .px = w }, .height = .{ .px = h }, .background = dim }, .none, null);
    } else {
        // Four dim rectangles around the clear selection.
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = 0 }, .width = .{ .px = w }, .height = .{ .px = ry }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = ry + rh }, .width = .{ .px = w }, .height = .{ .px = @max(0, h - ry - rh) }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = ry }, .width = .{ .px = rx }, .height = .{ .px = rh }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = rx + rw, .y = ry }, .width = .{ .px = @max(0, w - rx - rw) }, .height = .{ .px = rh }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = rx, .y = ry }, .width = .{ .px = rw }, .height = .{ .px = rh }, .border = theme.accent, .border_width = 2 }, .none, null);
        const label = ui.div(c).absolute().offset(rx, if (ry > 30) ry - 26 else ry + rh + 6).rounded(6).px(8).py(3).bg(theme.accent);
        defer label.end();
        ui.text(c, c.print("{d}×{d}", .{ @as(u32, @intFromFloat(rw)), @as(u32, @intFromFloat(rh)) }), .{ .size = 11, .weight = .semibold, .color = theme.on_accent, .mono = true });
    }
    // Instructions float at the top center, over the dimmed screen.
    const hint_w: f32 = 330;
    const hint = ui.div(c).absolute().offset((w - hint_w) / 2, 32).w(hint_w).row().justifyCenter().px(14).py(8).roundedFull().bg(ui.Color.black.alpha(0.72));
    defer hint.end();
    ui.text(c, "Drag to select a region · Esc cancels", .{ .size = 12.5, .weight = .medium, .color = ui.Color.white });
}

/// A click-through outline around the region while it records: only a
/// 2-point amber border, the inside left clear.
pub fn guide(a: *App, c: *ui.Context) void {
    _ = a;
    const root = ui.div(c).sizeFull().border(theme.accent).borderW(2).rounded(3);
    defer root.end();
}
