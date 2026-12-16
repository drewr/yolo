//! Anonymous pullability of a container image, checked before `yolo new`
//! makes anything. The cluster pulls the image without credentials when the
//! Workload has no imagePullSecrets (no YOLO_DATUM_PULL_SECRET), so an image
//! the public can't pull fails the session after it exists: ImagePullBackOff,
//! and a workload to clean up. The check speaks the registry HTTP API (a HEAD
//! on the manifest, then the token flow from the 401 challenge) and is
//! anonymous: it answers only "could anyone pull this?", which is what the
//! cluster does without a pull Secret.
//!
//! Only a definitive failure stops `new`; when the registry can't be reached
//! or answers oddly, the check stands aside (a warning, never an error): the
//! cluster may have pull access the client can't see.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const datumapi = @import("datumapi.zig");
const json = @import("json.zig");
const util = @import("util.zig");

const Ctx = util.Ctx;

// ---------------------------------------------------------------------------
// Pure
// ---------------------------------------------------------------------------

pub const ImageRef = struct {
    /// Registry host[:port]. "docker.io" for an image without a registry; the
    /// URL builder maps it to registry-1.docker.io. http only for localhost.
    registry: []const u8,
    repository: []const u8,
    /// A tag ("latest") or a digest ("sha256:...").
    reference: []const u8,
};

pub const PullCheck = enum { ok, denied, unknown };

/// Registry hosts: lowercase letters, digits, '.', '-', '_', and an optional
/// ":port" of 1 to 5 digits. Must start and end with a letter or digit.
fn validRegistryHost(s: []const u8) bool {
    const colon = mem.indexOfScalar(u8, s, ':');
    const host = if (colon) |i| s[0..i] else s;
    const port = if (colon) |i| s[i + 1 ..] else null;
    if (host.len == 0 or !std.ascii.isAlphanumeric(host[0])) return false;
    if (!std.ascii.isAlphanumeric(host[host.len - 1])) return false;
    for (host) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
            else => return false,
        }
    }
    if (port) |p| {
        if (p.len == 0 or p.len > 5) return false;
        for (p) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Repository names: '/'-separated segments of [a-zA-Z0-9._-], none empty,
/// none "..", at most 255 bytes overall.
fn validRepository(s: []const u8) bool {
    if (s.len == 0 or s.len > 255) return false;
    var it = mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or mem.eql(u8, seg, "..")) return false;
        if (!std.ascii.isAlphanumeric(seg[0])) return false;
        for (seg) |c| {
            switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
                else => return false,
            }
        }
    }
    return true;
}

/// Tags: [A-Za-z0-9_] then up to 127 of [A-Za-z0-9._-].
fn validTag(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (!std.ascii.isAlphanumeric(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
            else => return false,
        }
    }
    return true;
}

/// Digests: "ALGO:HEX", algorithm [a-z0-9] up to 32, value hex (plus the '='
/// and '_' base64-ish padding some registries allow) up to 512.
fn validDigestReference(s: []const u8) bool {
    const colon = mem.indexOfScalar(u8, s, ':') orelse return false;
    const algo = s[0..colon];
    const value = s[colon + 1 ..];
    if (algo.len == 0 or algo.len > 32) return false;
    for (algo) |c| {
        switch (c) {
            'a'...'z', '0'...'9' => {},
            else => return false,
        }
    }
    if (value.len < 32 or value.len > 512) return false;
    for (value) |c| {
        switch (c) {
            '0'...'9', 'a'...'f', 'A'...'F', '=', '_', '+', '-' => {},
            else => return false,
        }
    }
    return true;
}

fn isRegistryHost(first: []const u8) bool {
    return mem.indexOfAny(u8, first, ".:") != null or mem.eql(u8, first, "localhost");
}

/// "registry/repository[:tag]" or "repository@digest", per the usual rules:
/// the first path element is a registry host when it contains '.' or ':' or is
/// "localhost", otherwise everything is on docker.io (with "library/" for a
/// single component). The reference is a digest after '@', else the tag after
/// the last ':' of the repository part, else "latest". `null` when it can't be
/// one. Allocates only for a bare docker.io image (the "library/" prefix).
pub fn parseImage(allocator: std.mem.Allocator, s: []const u8) ?ImageRef {
    const image = mem.trim(u8, s, " \t\r\n");
    if (image.len == 0 or mem.indexOfAny(u8, image, " \t\r\n") != null) return null;
    var name = image;
    var reference: []const u8 = "latest";
    var digest = false;
    if (mem.indexOfScalar(u8, name, '@')) |at| {
        if (mem.indexOfScalar(u8, name[at + 1 ..], '@') != null) return null;
        reference = name[at + 1 ..];
        name = name[0..at];
        digest = true;
        if (!validDigestReference(reference)) return null;
    }
    var registry: []const u8 = "docker.io";
    var repo = name;
    if (mem.indexOfScalar(u8, name, '/')) |fs| {
        const first = name[0..fs];
        if (isRegistryHost(first)) {
            if (!validRegistryHost(first)) return null;
            registry = first;
            repo = name[fs + 1 ..];
        }
    }
    if (!digest) {
        if (mem.lastIndexOfScalar(u8, repo, ':')) |colon| {
            reference = repo[colon + 1 ..];
            repo = repo[0..colon];
            if (!validTag(reference)) return null;
        }
    }
    if (mem.eql(u8, registry, "docker.io") and mem.indexOfScalar(u8, repo, '/') == null) {
        repo = std.fmt.allocPrint(allocator, "library/{s}", .{repo}) catch return null;
    }
    if (!validRepository(repo)) return null;
    return .{ .registry = registry, .repository = repo, .reference = reference };
}

/// The manifest endpoint path for an image.
pub fn manifestPath(allocator: std.mem.Allocator, ref: ImageRef) ?[]u8 {
    return std.fmt.allocPrint(allocator, "/v2/{s}/manifests/{s}", .{ ref.repository, ref.reference }) catch null;
}

fn isLocalhost(registry: []const u8) bool {
    if (mem.eql(u8, registry, "localhost")) return true;
    if (mem.startsWith(u8, registry, "localhost:")) return true;
    if (mem.eql(u8, registry, "127.0.0.1")) return true;
    if (mem.startsWith(u8, registry, "127.0.0.1:")) return true;
    return mem.eql(u8, registry, "[::1]") or mem.startsWith(u8, registry, "[::1]:");
}

/// http only for localhost registries; https everywhere else, with docker.io
/// mapped to its real host.
pub fn registryUrl(allocator: std.mem.Allocator, registry: []const u8, path: []const u8) ?[]u8 {
    const scheme: []const u8 = if (isLocalhost(registry)) "http" else "https";
    const host = if (mem.eql(u8, registry, "docker.io") or mem.eql(u8, registry, "index.docker.io"))
        "registry-1.docker.io"
    else
        registry;
    return std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ scheme, host, path }) catch null;
}

/// The token flow a 401 challenge names: the realm to ask, the service and
/// scope to ask for.
pub const Challenge = struct {
    realm: []const u8,
    service: ?[]const u8,
    scope: ?[]const u8,
};

/// Parse a `WWW-Authenticate: Bearer ...` value: parameters in any order,
/// `realm` required, quoted values without escapes (the realms, services and
/// scopes registries use carry none). The scheme name is case-insensitive.
/// `null` when it isn't a Bearer challenge.
pub fn parseChallenge(header: []const u8) ?Challenge {
    const h = mem.trim(u8, header, " \t\r\n");
    if (!mem.startsWith(u8, h, "Bearer") and !mem.startsWith(u8, h, "bearer") and
        !mem.startsWith(u8, h, "BEARER")) return null;
    const rest = mem.trimStart(u8, h["Bearer".len..], " \t");
    if (rest.len == 0) return null;
    var realm: ?[]const u8 = null;
    var service: ?[]const u8 = null;
    var scope: ?[]const u8 = null;
    var it = mem.splitScalar(u8, rest, ',');
    while (it.next()) |raw| {
        const part = mem.trim(u8, raw, " \t");
        const eq = mem.indexOfScalar(u8, part, '=') orelse continue;
        const key = mem.trim(u8, part[0..eq], " \t");
        const value = mem.trim(u8, part[eq + 1 ..], " \t");
        if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') continue;
        const v = value[1 .. value.len - 1];
        if (mem.eql(u8, key, "realm")) {
            if (v.len == 0) return null;
            realm = v;
        } else if (mem.eql(u8, key, "service")) {
            service = v;
        } else if (mem.eql(u8, key, "scope")) {
            scope = v;
        }
    }
    return .{ .realm = realm orelse return null, .service = service, .scope = scope };
}

/// The scope to ask for when the challenge names none.
pub fn defaultScope(allocator: std.mem.Allocator, ref: ImageRef) ?[]const u8 {
    return std.fmt.allocPrint(allocator, "repository:{s}:pull", .{ref.repository}) catch null;
}

/// The token endpoint URL, with `service` and `scope` as query parameters
/// (percent-encoded), appended to any query the realm already carries.
/// `null` when the realm isn't https (or http for localhost).
pub fn tokenUrl(allocator: std.mem.Allocator, realm: []const u8, service: ?[]const u8, scope: ?[]const u8) ?[]u8 {
    const ok_scheme = mem.startsWith(u8, realm, "https://") or
        (isLocalhostRealm(realm) and mem.startsWith(u8, realm, "http://"));
    if (!ok_scheme) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    const w = &out.writer;
    var sep: u8 = '?';
    if (mem.indexOfScalar(u8, realm, '?')) |i| {
        const existing = mem.trimEnd(u8, realm[i + 1 ..], "&");
        if (existing.len != 0) {
            w.print("{s}?{s}", .{ realm[0..i], existing }) catch return null;
            sep = '&';
        } else {
            w.writeAll(realm[0..i]) catch return null;
        }
    } else {
        w.writeAll(realm) catch return null;
    }
    if (service) |s| {
        w.writeByte(sep) catch return null;
        sep = '&';
        w.writeAll("service=") catch return null;
        writePercentEncoded(w, s) catch return null;
    }
    if (scope) |s| {
        w.writeByte(sep) catch return null;
        w.writeAll("scope=") catch return null;
        writePercentEncoded(w, s) catch return null;
    }
    return out.toArrayList().items;
}

fn isLocalhostRealm(realm: []const u8) bool {
    return mem.startsWith(u8, realm, "http://localhost/") or mem.startsWith(u8, realm, "http://localhost:") or
        mem.startsWith(u8, realm, "http://127.0.0.1/") or mem.startsWith(u8, realm, "http://127.0.0.1:") or
        mem.startsWith(u8, realm, "http://[::1]/") or mem.startsWith(u8, realm, "http://[::1]:");
}

fn writePercentEncoded(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try w.writeByte(c),
            else => try w.print("%{X:0>2}", .{c}),
        }
    }
}

/// The token out of a token-endpoint response body (`token`, or
/// `access_token`), `null` when it isn't one.
pub fn parseToken(allocator: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const root = json.parse(allocator, body) orelse return null;
    for ([_][]const u8{ "token", "access_token" }) |key| {
        const t = json.str(&.{key}, root);
        if (t.len != 0) return t;
    }
    return null;
}

/// One header out of a raw header block, case-insensitive on the name,
/// trimmed; `null` when absent.
pub fn findHeader(block: []const u8, name: []const u8) ?[]const u8 {
    var it = mem.splitSequence(u8, block, "\r\n");
    while (it.next()) |line| {
        const colon = mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = mem.trim(u8, line[0..colon], " \t");
        if (key.len != name.len) continue;
        for (key, name) |a, b| {
            if (std.ascii.toLower(a) != std.ascii.toLower(b)) break;
        } else return mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// The Accept header for a manifest fetch: OCI index, docker manifest list,
/// OCI manifest, docker manifest v2 (and v1 for the oldest registries).
pub const manifest_accept =
    "application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, " ++
    "application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, " ++
    "application/vnd.docker.distribution.manifest.v1+json";

// ---------------------------------------------------------------------------
// IO boundary — everything below does IO
// ---------------------------------------------------------------------------

const HeadAnswer = struct {
    status: u16,
    www_authenticate: ?[]const u8,
};

const token_max_body = 1024 * 1024;

/// One HEAD request. `null` when it couldn't be made (DNS, TLS, refusal): the
/// caller stands aside.
fn httpHead(ctx: Ctx, client: *std.http.Client, url: []const u8, authorization: ?[]const u8) ?HeadAnswer {
    const uri = std.Uri.parse(url) catch return null;
    var extra: [3]std.http.Header = undefined;
    var n: usize = 0;
    extra[n] = .{ .name = "accept", .value = manifest_accept };
    n += 1;
    if (authorization) |a| {
        extra[n] = .{ .name = "authorization", .value = a };
        n += 1;
    }
    var req = client.request(.HEAD, uri, .{
        .redirect_behavior = .unhandled,
        .extra_headers = extra[0..n],
    }) catch return null;
    defer req.deinit();
    req.sendBodiless() catch return null;
    var redirect_buf: [8192]u8 = undefined;
    const res = req.receiveHead(&redirect_buf) catch return null;
    return .{
        .status = @intCast(@backingInt(res.head.status)),
        .www_authenticate = if (findHeader(res.head.bytes, "www-authenticate")) |v|
            ctx.arena.dupe(u8, v) catch null
        else
            null,
    };
}

/// One GET request with a 1 MiB cap, for the token endpoint. `null` when it
/// couldn't be made or the answer was larger than that.
fn httpGet(ctx: Ctx, client: *std.http.Client, url: []const u8) ?struct { status: u16, body: []const u8 } {
    const buf = ctx.arena.alloc(u8, token_max_body) catch return null;
    var w: std.Io.Writer = .fixed(buf);
    const extra = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};
    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .payload = null,
        .response_writer = &w,
        .redirect_behavior = .unhandled,
        .extra_headers = &extra,
    }) catch return null;
    return .{ .status = @intCast(@backingInt(res.status)), .body = w.buffered() };
}

/// Whether anyone could pull `image`, without credentials: `ok` when a
/// manifest HEAD succeeds, `denied` when the registry answered and it didn't
/// work (or the image doesn't exist), `unknown` when it can't be told.
pub fn anonymousPull(ctx: Ctx, client: *std.http.Client, image: []const u8) PullCheck {
    const ref = parseImage(ctx.arena, image) orelse return .unknown;
    const path = manifestPath(ctx.arena, ref) orelse return .unknown;
    const url = registryUrl(ctx.arena, ref.registry, path) orelse return .unknown;
    const first = httpHead(ctx, client, url, null) orelse return .unknown;
    switch (first.status) {
        200 => return .ok,
        403, 404 => return .denied,
        401 => {},
        else => return .unknown,
    }
    const challenge = parseChallenge(first.www_authenticate orelse return .unknown) orelse return .unknown;
    const scope = challenge.scope orelse (defaultScope(ctx.arena, ref) orelse return .unknown);
    const turl = tokenUrl(ctx.arena, challenge.realm, challenge.service, scope) orelse return .unknown;
    const tok = httpGet(ctx, client, turl) orelse return .unknown;
    if (tok.status != 200) {
        return switch (tok.status) {
            401, 403, 404 => .denied,
            else => .unknown,
        };
    }
    const token = parseToken(ctx.arena, tok.body) orelse return .unknown;
    const auth = std.fmt.allocPrint(ctx.arena, "Bearer {s}", .{token}) catch return .unknown;
    const second = httpHead(ctx, client, url, auth) orelse return .unknown;
    return switch (second.status) {
        200 => .ok,
        401, 403, 404 => .denied,
        else => .unknown,
    };
}

/// `yolo new` calls this before making anything. An image this refuses means
/// the Workload would fail to start for lack of credentials: die with the
/// remedies. When it can't be told, warn and carry on — the cluster may have
/// pull access the client can't see. YOLO_IMAGE_PULL_CHECK=0 skips the check.
pub fn preflight(ctx: Ctx, image: []const u8) void {
    if (!mem.eql(u8, ctx.opt("IMAGE_PULL_CHECK", "1"), "1")) return;
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io };
    defer client.deinit();
    datumapi.configureCa(ctx, &client);
    switch (anonymousPull(ctx, &client, image)) {
        .ok => {},
        .unknown => util.warn("can't verify that the image is pullable; carrying on (see YOLO_DATUM_PULL_SECRET, or YOLO_IMAGE_PULL_CHECK=0)", .{}),
        .denied => util.dief(
            "the image {s} is not pullable without credentials.\n" ++
                "the Workload would fail to start (ImagePullBackOff). Make the package public, set\n" ++
                "YOLO_DATUM_PULL_SECRET to a Secret in the project with the registry's credentials\n" ++
                "(docs/datum.md, 'Private images'), or build your own images with YOLO_REGISTRY set\n" ++
                "(yolo build HARNESS --backend datum). YOLO_IMAGE_PULL_CHECK=0 skips this check.",
            .{image},
        ),
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const digest_ref = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const digest_image = "ghcr.io/drewr/agent-jump@" ++ digest_ref;

test "parseImage: registry, name and tag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { in: []const u8, registry: []const u8, repository: []const u8, reference: []const u8 }{
        .{ .in = digest_image, .registry = "ghcr.io", .repository = "drewr/agent-jump", .reference = digest_ref },
        .{ .in = "ghcr.io/drewr/agent-claude:v1", .registry = "ghcr.io", .repository = "drewr/agent-claude", .reference = "v1" },
        .{ .in = "ghcr.io/a-b.c/x_y/z:t_2", .registry = "ghcr.io", .repository = "a-b.c/x_y/z", .reference = "t_2" },
        .{ .in = "host:5000/team/img:tag", .registry = "host:5000", .repository = "team/img", .reference = "tag" },
        .{ .in = "localhost:5000/team/img@" ++ digest_ref, .registry = "localhost:5000", .repository = "team/img", .reference = digest_ref },
        .{ .in = "localhost/team/img", .registry = "localhost", .repository = "team/img", .reference = "latest" },
        .{ .in = "alpine", .registry = "docker.io", .repository = "library/alpine", .reference = "latest" },
        .{ .in = "library/alpine:3.20", .registry = "docker.io", .repository = "library/alpine", .reference = "3.20" },
        .{ .in = "drewr/agent-jump", .registry = "docker.io", .repository = "drewr/agent-jump", .reference = "latest" },
    };
    for (cases) |c| {
        const ref = parseImage(a, c.in) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(c.registry, ref.registry);
        try testing.expectEqualStrings(c.repository, ref.repository);
        try testing.expectEqualStrings(c.reference, ref.reference);
    }
}

test "parseImage: rejects what can't be one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        "",
        " ",
        "ghcr.io/",
        "ghcr.io/a//b",
        "ghcr.io/a/../b",
        "ghcr.io/a b/c",
        "ghcr.io/UPPER CASE/img",
        "ghcr.io/a/b:",
        "ghcr.io/a/b:t@tag",
        "ghcr.io/a/b@",
        "ghcr.io/a/b@sha256:abc",
        "not a registry!!/img",
        "-bad/host/img",
        "ghcr.io:bad port/img",
    }) |bad| {
        try testing.expect(parseImage(a, bad) == null);
    }
}

test "registryUrl: docker.io maps to registry-1.docker.io, localhost is http" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("https://ghcr.io/v2/a/b/manifests/x", (registryUrl(a, "ghcr.io", "/v2/a/b/manifests/x")).?);
    try testing.expectEqualStrings("https://registry-1.docker.io/v2/library/alpine/manifests/latest", (registryUrl(a, "docker.io", "/v2/library/alpine/manifests/latest")).?);
    try testing.expectEqualStrings("http://localhost:5000/v2/a/b/manifests/x", (registryUrl(a, "localhost:5000", "/v2/a/b/manifests/x")).?);
}

test "parseChallenge: the ghcr shape, parameters in any order" {
    const c = parseChallenge("Bearer realm=\"https://ghcr.io/token\",service=\"ghcr.io\",scope=\"repository:drewr/agent-jump:pull\"").?;
    try testing.expectEqualStrings("https://ghcr.io/token", c.realm);
    try testing.expectEqualStrings("ghcr.io", c.service.?);
    try testing.expectEqualStrings("repository:drewr/agent-jump:pull", c.scope.?);
    const reordered = parseChallenge("Bearer scope=\"repository:a/b:pull\", realm=\"https://r/t\", service=\"s\"").?;
    try testing.expectEqualStrings("https://r/t", reordered.realm);
    try testing.expectEqualStrings("s", reordered.service.?);
    try testing.expectEqualStrings("repository:a/b:pull", reordered.scope.?);
    try testing.expect(parseChallenge("Basic realm=\"x\"") == null);
    try testing.expect(parseChallenge("Bearer service=\"ghcr.io\"") == null);
    try testing.expect(parseChallenge("Bearer") == null);
}

test "tokenUrl: percent-encoded query, appended to an existing one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "https://ghcr.io/token?service=ghcr.io&scope=repository%3Aadrew%2Fo%2Fb%3Apull",
        (tokenUrl(a, "https://ghcr.io/token", "ghcr.io", "repository:adrew/o/b:pull")).?,
    );
    try testing.expectEqualStrings(
        "https://r/t?existing=1&service=s&scope=repository%3Aa%2Fb%3Apull",
        (tokenUrl(a, "https://r/t?existing=1", "s", "repository:a/b:pull")).?,
    );
    try testing.expect(tokenUrl(a, "ftp://r/t", "s", "scope") == null);
}

test "parseToken: token and access_token, nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("abc", parseToken(a, "{\"token\":\"abc\"}").?);
    try testing.expectEqualStrings("abc", parseToken(a, "{\"access_token\":\"abc\"}").?);
    try testing.expectEqualStrings("abc", parseToken(a, "{\"expires_in\":300,\"token\":\"abc\"}").?);
    try testing.expect(parseToken(a, "{\"errors\":[{\"code\":\"UNAUTHORIZED\"}]}") == null);
    try testing.expect(parseToken(a, "not json") == null);
    try testing.expect(parseToken(a, "{\"token\":\"\"}") == null);
}

test "findHeader: case-insensitive name, trimmed value" {
    const block = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer realm=\"https://ghcr.io/token\", service=\"ghcr.io\"\r\n\r\n";
    try testing.expectEqualStrings("Bearer realm=\"https://ghcr.io/token\", service=\"ghcr.io\"", findHeader(block, "www-authenticate").?);
    try testing.expectEqualStrings("0", findHeader(block, "content-length").?);
    try testing.expect(findHeader(block, "x-absent") == null);
}
