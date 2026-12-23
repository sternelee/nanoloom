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
    if (c.input.pressed) {
        if (!a.region_dragging) a.refreshRegionSnap(mx, my);
        a.region_dragging = true;
        a.region_moved = false;
        a.region_from = .{ mx, my };
        a.region_to = .{ mx, my };
    }
    if (a.region_dragging and c.input.down) {
        a.region_to = .{ mx, my };
        if (@abs(a.region_to[0] - a.region_from[0]) > 4 or @abs(a.region_to[1] - a.region_from[1]) > 4) {
            a.region_moved = true;
        }
    }
    if (a.region_dragging and !c.input.down) {
        if (a.region_moved) {
            const x0 = @min(a.region_from[0], a.region_to[0]);
            const y0 = @min(a.region_from[1], a.region_to[1]);
            const rw = @abs(a.region_to[0] - a.region_from[0]);
            const rh = @abs(a.region_to[1] - a.region_from[1]);
            if (rw >= min_w and rh >= min_h) {
                a.finishRegion(x0, y0, rw, rh);
            } else {
                a.cancelRegionPicker();
            }
        } else if (blk: {
            if (a.region_candidates.items.len == 0) a.refreshRegionSnap(mx, my);
            break :blk a.acceptRegionSnap();
        }) {} else {
            a.cancelRegionPicker();
        }
        return;
    }
    // Hover snapping: highlight the control or window under the cursor
    // (MSnip's auto-snap idea). Scroll or ↑/↓ steps to enclosing tiers.
    if (!a.region_dragging or !a.region_moved) {
        a.refreshRegionSnap(mx, my);
        if (c.input.scroll.y != 0) a.stepRegionSnap(if (c.input.scroll.y < 0) 1 else -1);
        if (c.input.key) |k| switch (k) {
            .up, .left => a.stepRegionSnap(-1),
            .down, .right => a.stepRegionSnap(1),
            else => {},
        };
    }

    const root = ui.div(c).sizeFull();
    defer root.end();
    const dim = ui.Color.black.alpha(0.42);
    var rx: f32 = 0;
    var ry: f32 = 0;
    var rw: f32 = 0;
    var rh: f32 = 0;
    const manual = a.region_dragging and a.region_moved;
    if (manual) {
        rx = @min(a.region_from[0], a.region_to[0]);
        ry = @min(a.region_from[1], a.region_to[1]);
        rw = @abs(a.region_to[0] - a.region_from[0]);
        rh = @abs(a.region_to[1] - a.region_from[1]);
    } else if (a.currentRegionSnap()) |sn| {
        rx = @floatCast(sn.x);
        ry = @floatCast(sn.y);
        rw = @floatCast(sn.w);
        rh = @floatCast(sn.h);
    }
    const has_rect = (manual and rw > 1 and rh > 1) or (!manual and rw > 1 and rh > 1);
    if (!has_rect) {
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = 0 }, .width = .{ .px = w }, .height = .{ .px = h }, .background = dim }, .none, null);
    } else {
        // Four dim rectangles around the clear selection.
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = 0 }, .width = .{ .px = w }, .height = .{ .px = ry }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = ry + rh }, .width = .{ .px = w }, .height = .{ .px = @max(0, h - ry - rh) }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = ry }, .width = .{ .px = rx }, .height = .{ .px = rh }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = rx + rw, .y = ry }, .width = .{ .px = @max(0, w - rx - rw) }, .height = .{ .px = rh }, .background = dim }, .none, null);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = rx, .y = ry }, .width = .{ .px = rw }, .height = .{ .px = rh }, .border = theme.accent, .border_width = if (manual) 2 else 2.5 }, .none, null);
        const label = ui.div(c).absolute().offset(rx, if (ry > 30) ry - 26 else ry + rh + 6).rounded(6).px(8).py(3).bg(theme.accent);
        defer label.end();
        ui.text(c, c.print("{d}×{d}", .{ @as(u32, @intFromFloat(rw)), @as(u32, @intFromFloat(rh)) }), .{ .size = 11, .weight = .semibold, .color = theme.on_accent, .mono = true });
    }
    // Instructions float at the top center, over the dimmed screen.
    const hint_w: f32 = @min(620, @max(200, w - 32));
    const hint = ui.div(c).absolute().offset((w - hint_w) / 2, 24).w(hint_w).row().justifyCenter().px(14).py(8).rounded(18).bg(ui.Color.black.alpha(0.72));
    defer hint.end();
    ui.text(c, if (manual) "Release to select · Esc cancels" else "Hover to snap · Click to select · Scroll for tier · Drag freely · Esc cancels", .{ .size = 12.5, .weight = .medium, .color = ui.Color.white, .wrap = true, .text_align = .center });
}

/// A click-through outline around the region while it records: only a
/// 2-point amber border, the inside left clear.
pub fn guide(a: *App, c: *ui.Context) void {
    _ = a;
    const root = ui.div(c).sizeFull().border(theme.accent).borderW(2).rounded(3);
    defer root.end();
}
