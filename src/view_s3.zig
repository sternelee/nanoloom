//! The S3 settings dialog: endpoint, region, bucket, credentials and the
//! key prefix for uploads. Also reachable from the editor when an export
//! is ready to upload.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const theme = @import("theme.zig");
const App = @import("app.zig").App;

pub fn dialog(c: *ui.Context, a: *App) void {
    const d = kit.dialog(c, "s3-settings", &a.s3_open, .{
        .title = "S3 Upload",
        .description = "Connect an S3-compatible server (AWS S3, Cloudflare R2, MinIO) to upload finished exports.",
        .width = 540,
        .ok = "Save",
        .cancel = "Cancel",
    }) orelse return;
    fieldRow(c, "Endpoint", &a.s3_endpoint, "https://s3.us-east-1.amazonaws.com", false);
    fieldRow(c, "Region", &a.s3_region, "us-east-1", false);
    fieldRow(c, "Bucket", &a.s3_bucket, "my-bucket", false);
    fieldRow(c, "Access key", &a.s3_access, "Access key ID", false);
    fieldRow(c, "Secret key", &a.s3_secret, "Secret access key", true);
    fieldRow(c, "Key prefix", &a.s3_prefix, "nanoloom/", false);
    ui.text(c, "Uploads use path-style addressing and AWS Signature Version 4.", .{ .size = 11.5, .color = theme.faint, .wrap = true });
    if (a.s3_message) |m| {
        const warn = ui.div(c).row().wFull().p(10).rounded(8).bg(theme.danger.alpha(0.08)).border(theme.danger.alpha(0.3));
        defer warn.end();
        ui.text(c, m, .{ .size = 11.5, .color = theme.danger, .wrap = true });
    }
    if (d.end() == .ok) {
        if (!a.saveS3Settings()) a.s3_open = true;
    }
}

fn fieldRow(c: *ui.Context, label: []const u8, buf: *ui.TextBuffer, placeholder: []const u8, secret: bool) void {
    const row = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer row.end();
    {
        const l = ui.div(c).w(96);
        defer l.end();
        ui.text(c, label, .{ .size = 12, .color = theme.muted });
    }
    _ = ui.textField(c, buf, .{
        .placeholder = placeholder,
        .label = label,
        .width = .fill,
        .size = 12.5,
        .mono = !secret,
        .password = secret,
        .spelling = false,
    });
}
