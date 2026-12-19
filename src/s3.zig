//! S3-compatible object storage: the server settings kept in
//! ~/.config/nanoloom/s3.json, and a PUT request signed with AWS Signature
//! Version 4 (path-style addressing, so AWS S3, Cloudflare R2, MinIO and
//! other compatible servers all work).
const std = @import("std");
const nanoui = @import("nanoui");

pub const Config = struct {
    endpoint: []const u8,
    region: []const u8,
    bucket: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    prefix: []const u8,

    pub fn init(gpa: std.mem.Allocator) !Config {
        const endpoint = try gpa.dupe(u8, "");
        errdefer gpa.free(endpoint);
        const region = try gpa.dupe(u8, "us-east-1");
        errdefer gpa.free(region);
        const bucket = try gpa.dupe(u8, "");
        errdefer gpa.free(bucket);
        const access_key = try gpa.dupe(u8, "");
        errdefer gpa.free(access_key);
        const secret_key = try gpa.dupe(u8, "");
        errdefer gpa.free(secret_key);
        const prefix = try gpa.dupe(u8, "nanoloom/");
        return .{ .endpoint = endpoint, .region = region, .bucket = bucket, .access_key = access_key, .secret_key = secret_key, .prefix = prefix };
    }

    pub fn deinit(c: *Config, gpa: std.mem.Allocator) void {
        gpa.free(c.endpoint);
        gpa.free(c.region);
        gpa.free(c.bucket);
        gpa.free(c.access_key);
        gpa.free(c.secret_key);
        gpa.free(c.prefix);
        c.* = .{ .endpoint = "", .region = "", .bucket = "", .access_key = "", .secret_key = "", .prefix = "" };
    }

    pub fn fromText(gpa: std.mem.Allocator, endpoint: []const u8, region: []const u8, bucket: []const u8, access_key: []const u8, secret_key: []const u8, prefix: []const u8) !Config {
        var c: Config = .{ .endpoint = "", .region = "", .bucket = "", .access_key = "", .secret_key = "", .prefix = "" };
        errdefer c.deinit(gpa);
        c.endpoint = try gpa.dupe(u8, std.mem.trim(u8, endpoint, " \t\r\n"));
        c.region = try gpa.dupe(u8, if (std.mem.trim(u8, region, " \t\r\n").len > 0) std.mem.trim(u8, region, " \t\r\n") else "us-east-1");
        c.bucket = try gpa.dupe(u8, std.mem.trim(u8, bucket, " \t\r\n"));
        c.access_key = try gpa.dupe(u8, std.mem.trim(u8, access_key, " \t\r\n"));
        c.secret_key = try gpa.dupe(u8, std.mem.trim(u8, secret_key, " \t\r\n"));
        c.prefix = try gpa.dupe(u8, std.mem.trim(u8, prefix, " \t\r\n"));
        return c;
    }

    /// Endpoint, bucket and credentials are present.
    pub fn configured(c: *const Config) bool {
        return c.endpoint.len > 0 and c.bucket.len > 0 and c.access_key.len > 0 and c.secret_key.len > 0;
    }

    pub fn configPath(gpa: std.mem.Allocator, home: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ home, ".config", "nanoloom", "s3.json" });
    }

    pub fn load(gpa: std.mem.Allocator, io: std.Io, home: []const u8) !Config {
        var c = try Config.init(gpa);
        errdefer c.deinit(gpa);
        const path = try configPath(gpa, home);
        defer gpa.free(path);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch return c;
        const Stored = struct {
            endpoint: []const u8 = "",
            region: []const u8 = "us-east-1",
            bucket: []const u8 = "",
            access_key: []const u8 = "",
            secret_key: []const u8 = "",
            prefix: []const u8 = "nanoloom/",
        };
        const parsed = std.json.parseFromSliceLeaky(Stored, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return c;
        const next = try Config.fromText(gpa, parsed.endpoint, parsed.region, parsed.bucket, parsed.access_key, parsed.secret_key, parsed.prefix);
        c.deinit(gpa);
        return next;
    }

    pub fn save(c: *const Config, gpa: std.mem.Allocator, io: std.Io, home: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const dir = try std.fs.path.join(a, &.{ home, ".config", "nanoloom" });
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const path = try std.fs.path.join(a, &.{ dir, "s3.json" });
        const Stored = struct {
            endpoint: []const u8,
            region: []const u8,
            bucket: []const u8,
            access_key: []const u8,
            secret_key: []const u8,
            prefix: []const u8,
        };
        const json = try std.json.Stringify.valueAlloc(a, Stored{
            .endpoint = c.endpoint,
            .region = c.region,
            .bucket = c.bucket,
            .access_key = c.access_key,
            .secret_key = c.secret_key,
            .prefix = c.prefix,
        }, .{ .whitespace = .indent_2 });
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = @fromBackingInt(@intCast(0o600)) });
        defer file.close(io);
        file.setPermissions(io, @fromBackingInt(@intCast(0o600))) catch {};
        try file.writeStreamingAll(io, json);
    }
};

fn hexSha256(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hmac(key: []const u8, msg: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&out, msg, key);
    return out;
}

fn appendEncoded(list: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8, keep_slash: bool) !void {
    const hex = "0123456789ABCDEF";
    for (s) |ch| {
        const unreserved = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (unreserved or (keep_slash and ch == '/')) {
            try list.append(gpa, ch);
        } else {
            try list.append(gpa, '%');
            try list.append(gpa, hex[ch >> 4]);
            try list.append(gpa, hex[ch & 0xf]);
        }
    }
}

pub fn encoded(gpa: std.mem.Allocator, s: []const u8, keep_slash: bool) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try appendEncoded(&list, gpa, s, keep_slash);
    return list.toOwnedSlice(gpa);
}

pub fn amzDate(buf: *[16]u8, unix_seconds: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, unix_seconds)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

const Endpoint = struct {
    scheme: []const u8,
    authority: []const u8,
    base_path: []const u8,
};

fn parseEndpoint(raw: []const u8) !Endpoint {
    const sep = std.mem.indexOf(u8, raw, "://") orelse return error.NotAUrl;
    const scheme = raw[0..sep];
    if (!std.ascii.eqlIgnoreCase(scheme, "https") and !std.ascii.eqlIgnoreCase(scheme, "http")) return error.UnsupportedScheme;
    const rest = raw[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.NotAUrl;
    // A default port is not part of the Host header S3 signs.
    const default_port = if (std.ascii.eqlIgnoreCase(scheme, "https")) ":443" else ":80";
    if (std.mem.endsWith(u8, authority, default_port) and authority.len > default_port.len) authority = authority[0 .. authority.len - default_port.len];
    var base_path = rest[end..];
    if (std.mem.indexOfAny(u8, base_path, "?#")) |q| base_path = base_path[0..q];
    while (base_path.len > 1 and base_path[base_path.len - 1] == '/') base_path = base_path[0 .. base_path.len - 1];
    if (std.mem.eql(u8, base_path, "/")) base_path = "";
    return .{ .scheme = scheme, .authority = authority, .base_path = base_path };
}

/// The object key for `name`: the configured prefix (a trailing slash is
/// added when missing) followed by the file's name.
pub fn objectKey(gpa: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    const p = std.mem.trim(u8, prefix, "/ \t\r\n");
    if (p.len == 0) return gpa.dupe(u8, name);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ p, name });
}

pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    req: nanoui.http.Request,

    pub fn deinit(p: *Prepared) void {
        p.arena.deinit();
    }
};

/// A signed PUT request for `key` with `body` at `unix_seconds`.
pub fn prepare(gpa: std.mem.Allocator, cfg: *const Config, key: []const u8, body: []const u8, unix_seconds: i64) !Prepared {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();

    const raw_endpoint = if (std.mem.indexOf(u8, cfg.endpoint, "://") == null)
        try std.fmt.allocPrint(a, "https://{s}", .{cfg.endpoint})
    else
        try a.dupe(u8, cfg.endpoint);
    const ep = try parseEndpoint(raw_endpoint);
    const region = if (cfg.region.len > 0) cfg.region else "us-east-1";

    var path_list: std.ArrayList(u8) = .empty;
    try path_list.appendSlice(a, ep.base_path);
    try path_list.append(a, '/');
    try appendEncoded(&path_list, a, cfg.bucket, false);
    try path_list.append(a, '/');
    try appendEncoded(&path_list, a, key, true);
    const path = path_list.items;

    const url = try std.fmt.allocPrint(a, "{s}://{s}{s}", .{ ep.scheme, ep.authority, path });
    const payload_digest = hexSha256(body);
    const payload_hash = try a.dupe(u8, &payload_digest);
    var date_buf: [16]u8 = undefined;
    const amz_date = try a.dupe(u8, amzDate(&date_buf, unix_seconds));
    const date_stamp = amz_date[0..8];
    const scope = try std.fmt.allocPrint(a, "{s}/{s}/s3/aws4_request", .{ date_stamp, region });
    const signed_headers = "host;x-amz-content-sha256;x-amz-date";
    const canonical_headers = try std.fmt.allocPrint(a, "host:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n", .{ ep.authority, payload_hash, amz_date });
    const canonical_request = try std.fmt.allocPrint(a, "PUT\n{s}\n\n{s}\n{s}\n{s}", .{ path, canonical_headers, signed_headers, payload_hash });
    const canonical_hash = hexSha256(canonical_request);
    const string_to_sign = try std.fmt.allocPrint(a, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ amz_date, scope, canonical_hash });

    const secret = try std.fmt.allocPrint(a, "AWS4{s}", .{cfg.secret_key});
    const k_date = hmac(secret, date_stamp);
    const k_region = hmac(&k_date, region);
    const k_service = hmac(&k_region, "s3");
    const k_signing = hmac(&k_service, "aws4_request");
    const signature = std.fmt.bytesToHex(hmac(&k_signing, string_to_sign), .lower);
    const authorization = try std.fmt.allocPrint(a, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{ cfg.access_key, scope, signed_headers, signature });

    const headers = try a.alloc(nanoui.http.Header, 4);
    headers[0] = .{ .name = "Authorization", .value = authorization };
    headers[1] = .{ .name = "x-amz-content-sha256", .value = payload_hash };
    headers[2] = .{ .name = "x-amz-date", .value = amz_date };
    headers[3] = .{ .name = "Content-Type", .value = "video/mp4" };

    const req: nanoui.http.Request = .{ .url = url, .method = "PUT", .headers = headers, .body = body, .timeout = 300 };
    return .{ .arena = arena_state, .req = req };
}

test "S3 config saves and loads; keys keep the prefix" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const home = "/tmp/nanoloom-test-s3-config";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    var c = try Config.fromText(gpa, "https://s3.example.com", "us-west-2", "takes", "AKIA", "SECRET", "clips");
    defer c.deinit(gpa);
    try std.testing.expect(c.configured());
    try c.save(gpa, io, home);
    var loaded = try Config.load(gpa, io, home);
    defer loaded.deinit(gpa);
    try std.testing.expectEqualStrings("https://s3.example.com", loaded.endpoint);
    try std.testing.expectEqualStrings("takes", loaded.bucket);
    try std.testing.expectEqualStrings("SECRET", loaded.secret_key);
    const key = try objectKey(gpa, loaded.prefix, "recording-1.mp4");
    defer gpa.free(key);
    try std.testing.expectEqualStrings("clips/recording-1.mp4", key);
}

test "SigV4 PUT: canonical path is encoded and the signature matches the reference" {
    const gpa = std.testing.allocator;
    const cfg: Config = .{
        .endpoint = "https://s3.us-west-2.amazonaws.com",
        .region = "us-west-2",
        .bucket = "my-bucket",
        .access_key = "AKIAIOSFODNN7EXAMPLE",
        .secret_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        .prefix = "",
    };
    var p = try prepare(gpa, &cfg, "nanoloom/my take.mp4", "hello s3", 1369353600);
    defer p.deinit();
    try std.testing.expectEqualStrings("PUT", p.req.method);
    try std.testing.expectEqualStrings("https://s3.us-west-2.amazonaws.com/my-bucket/nanoloom/my%20take.mp4", p.req.url);
    try std.testing.expectEqualStrings("20130524T000000Z", p.req.headers[2].value);
    // Reference computed independently with Python's hashlib/hmac.
    try std.testing.expectEqualStrings("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-west-2/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=6cc51fe7e10862e0da9bc370c168c539b316089f032742bf53dbf6b1c9914015", p.req.headers[0].value);
}

test "S3 endpoint with a default port signs and requests without it" {
    const gpa = std.testing.allocator;
    const cfg: Config = .{ .endpoint = "https://s3.example.com:443/", .region = "us-east-1", .bucket = "b", .access_key = "a", .secret_key = "s", .prefix = "" };
    var p = try prepare(gpa, &cfg, "k.mp4", "x", 0);
    defer p.deinit();
    try std.testing.expectEqualStrings("https://s3.example.com/b/k.mp4", p.req.url);
    try std.testing.expect(std.mem.indexOf(u8, p.req.headers[0].value, "host;x-amz-content-sha256;x-amz-date") != null);
    // Headers stay valid after another stack frame uses its own buffers.
    var scratch: [512]u8 = undefined;
    @memset(&scratch, 'x');
    try std.testing.expectEqualStrings("19700101T000000Z", p.req.headers[2].value);
}
