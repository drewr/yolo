//! The ec2 backend: one EC2 instance per session, reached by SSH over iroh.
//!
//! Instances are named `yolo-NAME` and come from the latest AL2023 x86_64 AMI,
//! with Docker installed by user-data. The pinned general-purpose image runs
//! in `YOLO_MODE=datum`, so attach is SSH over iroh with the host key pinned
//! and no inbound security-group rules; lifecycle and logs go through SSM
//! RunCommand. The image is mirrored into the session account's ECR once per
//! digest, so the instance itself needs no ghcr credentials.
//!
//! The aws CLI, ssh, ssh-keygen and ssh-add come from PATH; dumbpipe and crane
//! come from the flake wrapper; the image comes from
//! `image/images-general-purpose`.

const std = @import("std");
const mem = std.mem;

const util = @import("util.zig");
const json = @import("json.zig");
const Ctx = util.Ctx;

// ---------------------------------------------------------------------------
// Pure
// ---------------------------------------------------------------------------

/// The security group and instance profile every session shares.
pub const containerTag = "yolo-ec2";

/// The SSM parameter for the latest AL2023 x86_64 AMI (`aml` is the plan's
/// spelling, kept so the tasks and the code agree).
pub const aml2023_ami = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64";

/// The registry of an image reference: "ghcr.io" from
/// "ghcr.io/drewr/x@sha256:..", "" for a bare Docker Hub name.
pub fn registryOf(ref: []const u8) []const u8 {
    const slash = mem.indexOfScalar(u8, ref, '/') orelse return "";
    const first = ref[0..slash];
    if (mem.eql(u8, first, "localhost") or mem.indexOfAny(u8, first, ".:") != null) return first;
    return "";
}

/// The digest of a pinned reference: "sha256:.." after '@', else null.
pub fn imageDigest(ref: []const u8) ?[]const u8 {
    const at = mem.lastIndexOfScalar(u8, ref, '@') orelse return null;
    const digest = ref[at + 1 ..];
    return if (digest.len == 0) null else digest;
}

/// A docker config entry, both as stored and decoded: `auth` is the raw
/// base64 "user:token" (what `dockerConfig` writes back).
pub const Auth = struct {
    auth: []const u8,
    user: []const u8,
    token: []const u8,
};

/// The docker config entry for `registry` in `config_text`, or null when the
/// file has none (a public source registry needs no entry) or it is malformed.
pub fn dockerAuth(ctx: Ctx, config_text: []const u8, registry: []const u8) ?Auth {
    if (registry.len == 0) return null;
    const v = json.parse(ctx.arena, config_text) orelse return null;
    const auths = json.object(&.{"auths"}, v) orelse return null;
    const entry = auths.get(registry) orelse return null;
    const auth = switch (entry) {
        .object => |o| switch (o.get("auth") orelse return null) {
            .string => |s| s,
            else => return null,
        },
        else => return null,
    };
    const decoded = util.b64decode(ctx.arena, auth) catch return null;
    const colon = mem.indexOfScalar(u8, decoded, ':') orelse return null;
    return .{ .auth = auth, .user = decoded[0..colon], .token = decoded[colon + 1 ..] };
}

/// "{account}.dkr.ecr.{region}.amazonaws.com".
pub fn ecrRegistry(allocator: mem.Allocator, account: []const u8, region: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.dkr.ecr.{s}.amazonaws.com", .{ account, region });
}

/// One repository per harness: "yolo/agent-{harness}".
pub fn ecrRepo(allocator: mem.Allocator, harness: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "yolo/agent-{s}", .{harness});
}

/// The tag a digest is mirrored under: "gp-" and the digest's first 12 hex
/// characters (ECR rejects ':' in tags).
pub fn ecrTag(allocator: mem.Allocator, digest: []const u8) ![]const u8 {
    const hex = if (mem.startsWith(u8, digest, "sha256:")) digest["sha256:".len..] else digest;
    return std.fmt.allocPrint(allocator, "gp-{s}", .{hex[0..@min(hex.len, 12)]});
}

pub const AuthEntry = struct {
    registry: []const u8,
    auth: []const u8,
};

/// A minimal docker config for `crane`: registries and auths are already
/// registry/base64-safe, so this is a formatted string.
pub fn dockerConfig(allocator: mem.Allocator, entries: []const AuthEntry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "{\"auths\":{");
    for (entries, 0..) |e, i| {
        if (i != 0) try out.append(allocator, ',');
        const entry = try std.fmt.allocPrint(
            allocator,
            "\"{s}\":{{\"auth\":\"{s}\"}}",
            .{ e.registry, e.auth },
        );
        defer allocator.free(entry);
        try out.appendSlice(allocator, entry);
    }
    try out.appendSlice(allocator, "}}");
    return out.toOwnedSlice(allocator);
}

/// `'x'` for sh, with each `'` written as `'\''`.
pub fn shellQuote(allocator: mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Cloud-init user-data: Docker for the harness container (the start command
/// comes over SSM once the agent is online). `name` only labels the comment.
pub fn userData(allocator: mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\set -eu
        \\# yolo ec2 session {s}: Docker for the harness container (the start command
        \\# comes over SSM once the agent is online).
        \\dnf install -y docker
        \\systemctl enable --now docker
        \\
    , .{name});
}

pub const EnvInput = struct {
    name: []const u8,
    secret_hex: []const u8,
    authorized_b64: []const u8,
    host_key_b64: []const u8,
    provider_keys: []const []const u8,
    provider_lines: []const []const u8,
};

/// The container's environment file: `init.sh` base64-decodes the two `_B64`
/// values once (there is no Kubernetes base64 layer here).
pub fn envFile(allocator: mem.Allocator, in: EnvInput) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const head = try std.fmt.allocPrint(
        allocator,
        "YOLO_MODE=datum\nSESSION_NAME={s}\nIROH_SECRET={s}\nAUTHORIZED_KEYS_B64={s}\nSSH_HOST_KEY_B64={s}\nPROVIDER_KEYS=",
        .{ in.name, in.secret_hex, in.authorized_b64, in.host_key_b64 },
    );
    defer allocator.free(head);
    try out.appendSlice(allocator, head);
    for (in.provider_keys, 0..) |k, i| {
        if (i != 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, k);
    }
    try out.append(allocator, '\n');
    for (in.provider_lines) |line| {
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

pub const StartInput = struct {
    name: []const u8,
    container: []const u8,
    image: []const u8,
    registry: []const u8,
    user: []const u8,
    token: []const u8,
    env_text: []const u8,
};

/// The POSIX sh script that starts the container on the instance. Every
/// interpolation is quoted; the env file is a quoted heredoc, so its text is
/// passed through verbatim.
pub fn startScript(allocator: mem.Allocator, in: StartInput) ![]const u8 {
    const name = try shellQuote(allocator, in.name);
    defer allocator.free(name);
    const container = try shellQuote(allocator, in.container);
    defer allocator.free(container);
    const image = try shellQuote(allocator, in.image);
    defer allocator.free(image);
    const registry = try shellQuote(allocator, in.registry);
    defer allocator.free(registry);
    const user = try shellQuote(allocator, in.user);
    defer allocator.free(user);
    const token = try shellQuote(allocator, in.token);
    defer allocator.free(token);
    return std.fmt.allocPrint(allocator,
        \\set -eu
        \\mkdir -p /opt/yolo && chmod 700 /opt/yolo
        \\cat > /opt/yolo/session.env <<'YOLO_EC2_ENV'
        \\{s}
        \\YOLO_EC2_ENV
        \\chmod 600 /opt/yolo/session.env
        \\i=0
        \\until docker info >/dev/null 2>&1; do
        \\  i=$((i+1)); [ "$i" -gt 120 ] && {{ echo "docker isn't running after 4 min" >&2; exit 1; }}
        \\  sleep 2
        \\done
        \\if [ -n {s} ]; then
        \\  printf '%s' {s} | docker login {s} -u {s} --password-stdin
        \\fi
        \\# For ECR: user is 'AWS' and token is `aws ecr get-login-password`.
        \\docker pull {s}
        \\docker rm -f {s} >/dev/null 2>&1 || true
        \\docker run -d --name {s} --hostname {s} --restart unless-stopped \
        \\  --cap-add NET_ADMIN --log-opt max-size=10m --log-opt max-file=3 \
        \\  --env-file /opt/yolo/session.env {s}
        \\[ -n {s} ] && docker logout {s} >/dev/null 2>&1 || true
        \\
    , .{
        in.env_text,
        token,
        token,
        registry,
        user,
        image,
        container,
        container,
        name,
        image,
        token,
        registry,
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "ec2: env file is the six-line header plus provider lines" {
    const a = std.testing.allocator;
    const keys = [_][]const u8{ "ANTHROPIC_API_KEY", "OPENAI_API_KEY" };
    const lines = [_][]const u8{ "ANTHROPIC_API_KEY=sk-a", "OPENAI_API_KEY=sk-o" };
    const text = try envFile(a, .{
        .name = "x",
        .secret_hex = "ab",
        .authorized_b64 = "YXV0aA==",
        .host_key_b64 = "aG9zdA==",
        .provider_keys = &keys,
        .provider_lines = &lines,
    });
    defer a.free(text);
    try std.testing.expectEqualStrings(
        "YOLO_MODE=datum\n" ++
            "SESSION_NAME=x\n" ++
            "IROH_SECRET=ab\n" ++
            "AUTHORIZED_KEYS_B64=YXV0aA==\n" ++
            "SSH_HOST_KEY_B64=aG9zdA==\n" ++
            "PROVIDER_KEYS=ANTHROPIC_API_KEY OPENAI_API_KEY\n" ++
            "ANTHROPIC_API_KEY=sk-a\n" ++
            "OPENAI_API_KEY=sk-o\n",
        text,
    );
}

test "ec2: shellQuote escapes single quotes" {
    const a = std.testing.allocator;
    const q = try shellQuote(a, "a'b");
    defer a.free(q);
    try std.testing.expectEqualStrings("'a'\\''b'", q);
}

test "ec2: start script quotes names and logs in only with a token" {
    const a = std.testing.allocator;
    const in = StartInput{
        .name = "x",
        .container = "yolo-x",
        .image = "1.dkr.ecr.us-east-2.amazonaws.com/yolo/agent-claude:gp-abc",
        .registry = "1.dkr.ecr.us-east-2.amazonaws.com",
        .user = "AWS",
        .token = "tok",
        .env_text = "YOLO_MODE=datum\n",
    };
    const script = try startScript(a, in);
    defer a.free(script);
    try std.testing.expect(mem.indexOf(u8, script, "--name 'yolo-x'") != null);
    try std.testing.expect(mem.indexOf(u8, script, "if [ -n 'tok' ]; then") != null);
    try std.testing.expect(mem.indexOf(u8, script, "docker login '1.dkr.ecr.us-east-2.amazonaws.com' -u 'AWS'") != null);
    try std.testing.expect(mem.indexOf(u8, script, "--env-file /opt/yolo/session.env") != null);
    try std.testing.expect(mem.indexOf(u8, script, "cat > /opt/yolo/session.env <<'YOLO_EC2_ENV'\nYOLO_MODE=datum\n") != null);
    try std.testing.expect(mem.indexOf(u8, script, "\nYOLO_EC2_ENV\nchmod 600 /opt/yolo/session.env\n") != null);

    const no_token = try startScript(a, .{
        .name = "x",
        .container = "yolo-x",
        .image = "img",
        .registry = "",
        .user = "AWS",
        .token = "",
        .env_text = "",
    });
    defer a.free(no_token);
    try std.testing.expect(mem.indexOf(u8, no_token, "if [ -n '' ]; then") != null);
}

test "ec2: registryOf takes a registry and ignores a bare name" {
    try std.testing.expectEqualStrings("ghcr.io", registryOf("ghcr.io/drewr/agent-claude@sha256:abcd"));
    try std.testing.expectEqualStrings("", registryOf("agent-claude:latest"));
    try std.testing.expectEqualStrings("localhost:5000", registryOf("localhost:5000/x/y"));
}

test "ec2: imageDigest takes the pinned digest" {
    try std.testing.expectEqualStrings("sha256:abcd", imageDigest("ghcr.io/d/r@sha256:abcd").?);
    try std.testing.expect(imageDigest("ghcr.io/d/r:latest") == null);
    try std.testing.expect(imageDigest("ghcr.io/d/r@") == null);
}

test "ec2: ECR registry, repository and tag" {
    const a = std.testing.allocator;
    const reg = try ecrRegistry(a, "123", "us-east-2");
    defer a.free(reg);
    try std.testing.expectEqualStrings("123.dkr.ecr.us-east-2.amazonaws.com", reg);
    const repo = try ecrRepo(a, "claude");
    defer a.free(repo);
    try std.testing.expectEqualStrings("yolo/agent-claude", repo);
    const tag = try ecrTag(a, "sha256:abcdef1234567890");
    defer a.free(tag);
    try std.testing.expectEqualStrings("gp-abcdef123456", tag);
}

test "ec2: dockerConfig renders the two entries" {
    const a = std.testing.allocator;
    const text = try dockerConfig(a, &.{
        .{ .registry = "a", .auth = "x" },
        .{ .registry = "b", .auth = "y" },
    });
    defer a.free(text);
    try std.testing.expectEqualStrings("{\"auths\":{\"a\":{\"auth\":\"x\"},\"b\":{\"auth\":\"y\"}}}", text);
}

test "ec2: dockerAuth decodes a registry entry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var threaded: std.Io.Threaded = .init(arena_state.allocator(), .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const ctx = Ctx{
        .io = threaded.io(),
        .gpa = arena_state.allocator(),
        .arena = arena_state.allocator(),
        .env = &env,
    };
    const auth = try util.b64encode(ctx.arena, "drewr:s3cret");
    const text = try std.fmt.allocPrint(ctx.arena, "{{\"auths\":{{\"ghcr.io\":{{\"auth\":\"{s}\"}}}}}}", .{auth});
    const got = dockerAuth(ctx, text, "ghcr.io").?;
    try std.testing.expectEqualStrings("drewr", got.user);
    try std.testing.expectEqualStrings("s3cret", got.token);
    try std.testing.expectEqualStrings(auth, got.auth);

    try std.testing.expect(dockerAuth(ctx, "{}", "ghcr.io") == null);
    try std.testing.expect(dockerAuth(ctx, "{\"auths\":{\"ghcr.io\":{\"auth\":\"!!\"}}}", "ghcr.io") == null);
    try std.testing.expect(dockerAuth(ctx, "not json", "ghcr.io") == null);
}

test "ec2: user data installs docker" {
    const a = std.testing.allocator;
    const text = try userData(a, "x");
    defer a.free(text);
    try std.testing.expect(mem.indexOf(u8, text, "dnf install -y docker") != null);
    try std.testing.expect(mem.startsWith(u8, text, "#!/bin/sh\n"));
}
