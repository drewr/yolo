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
const session = @import("session.zig");
const keys = @import("keys.zig");
const docker = @import("docker.zig");
const infra = @import("infra.zig");
const images = @import("images.zig");
const datum = @import("datum.zig");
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
// IO boundary — everything below does IO
// ---------------------------------------------------------------------------

/// What `ssmRun` got back: the command's exit code, its output, and SSM's
/// own status detail (the failure text when the agent never ran it).
const SsmResult = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
    status_details: []const u8,
};

/// One session's `new`: options, the image mirrored into ECR, an instance
/// from AL2023 with Docker, and the container started over SSM.
pub fn ec2New(ctx: Ctx, root: []const u8, name: []const u8, harness: []const u8, opts: []const []const u8) u8 {
    const t0_launch = util.monoNow(ctx);

    // 1. Options and the account they run in.
    var profile_flag: ?[]const u8 = null;
    var region_flag: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var i: usize = 0;
    while (i < opts.len) {
        if (mem.eql(u8, opts[i], "--profile") and i + 1 < opts.len) {
            profile_flag = opts[i + 1];
            i += 2;
        } else if (mem.eql(u8, opts[i], "--region") and i + 1 < opts.len) {
            region_flag = opts[i + 1];
            i += 2;
        } else if (mem.eql(u8, opts[i], "--key") and i + 1 < opts.len) {
            key = opts[i + 1];
            i += 2;
        } else {
            util.dief("ec2: unknown option {s}", .{opts[i]});
        }
    }
    if (util.findExecutable(ctx, "aws") == null) util.die("the aws CLI isn't in PATH");
    const profile = profile_flag orelse (ctx.envNonEmpty("AWS_PROFILE") orelse "default");
    const region = region_flag orelse blk: {
        if (ctx.envNonEmpty("AWS_REGION")) |r| break :blk r;
        if (ctx.envNonEmpty("AWS_DEFAULT_REGION")) |r| break :blk r;
        const probe = infra.Profile{ .profile = profile, .region = "us-east-1" };
        const trimmed = probe_region: {
            const r = infra.awsTry(ctx, probe, &.{ "configure", "get", "region", "--profile", profile }) orelse
                break :probe_region "";
            if (r.term != .exited or r.code != 0) break :probe_region "";
            break :probe_region util.trim(r.stdout);
        };
        break :blk if (trimmed.len != 0) trimmed else "us-east-1";
    };
    const p = infra.Profile{ .profile = profile, .region = region };

    // 2. The pinned general-purpose image, and its digest.
    const source = blk: {
        const from_env = ctx.opt("EC2_IMAGE", "");
        if (from_env.len != 0) break :blk from_env;
        const file = util.join(ctx, &.{ root, "image/images-general-purpose" });
        break :blk images.lookupImage(ctx, file, harness) orelse util.dief(
            "ec2: no general-purpose image for harness '{s}' in {s} (yolo build {s} --backend datum --class general-purpose)",
            .{ harness, file, harness },
        );
    };
    const digest = imageDigest(source) orelse util.dief("ec2: the pinned image {s} has no digest", .{source});

    // 3. Mirror it into the session account's ECR, once per digest.
    const account = infra.awsFor(ctx, p, &.{ "sts", "get-caller-identity", "--query", "Account", "--output", "text" });
    const registry = ecrRegistry(ctx.arena, account, p.region) catch util.die("out of memory");
    const repo = ecrRepo(ctx.arena, harness) catch util.die("out of memory");
    var ecr_ref = std.fmt.allocPrint(ctx.arena, "{s}/{s}@{s}", .{ registry, repo, digest }) catch util.die("out of memory");
    const image_id = std.fmt.allocPrint(ctx.arena, "imageDigest={s}", .{digest}) catch util.die("out of memory");

    const described = infra.awsTry(ctx, p, &.{ "ecr", "describe-repositories", "--repository-names", repo }) orelse
        util.die("the aws CLI isn't in PATH");
    if (described.term != .exited or described.code != 0) {
        _ = infra.awsFor(ctx, p, &.{ "ecr", "create-repository", "--repository-name", repo });
        const again = infra.awsTry(ctx, p, &.{ "ecr", "describe-repositories", "--repository-names", repo }) orelse
            util.die("the aws CLI isn't in PATH");
        if (again.term != .exited or again.code != 0)
            util.dief("ec2: can't use the ECR repository {s}: {s}", .{ repo, util.trim(again.stderr) });
    }

    const present = infra.awsTry(ctx, p, &.{ "ecr", "describe-images", "--repository-name", repo, "--image-ids", image_id }) orelse
        util.die("the aws CLI isn't in PATH");
    if (present.term != .exited or present.code != 0) {
        const password = infra.awsFor(ctx, p, &.{ "ecr", "get-login-password" });
        const src_registry = registryOf(source);
        const host_config = if (ctx.envNonEmpty("DOCKER_CONFIG")) |dc|
            util.join(ctx, &.{ dc, "config.json" })
        else
            util.join(ctx, &.{ util.homeDir(ctx), ".docker/config.json" });
        const config_text = util.readFileMaybe(ctx, host_config) orelse "";
        var entries: std.ArrayList(AuthEntry) = .empty;
        if (dockerAuth(ctx, config_text, src_registry)) |a|
            entries.append(ctx.arena, .{ .registry = src_registry, .auth = a.auth }) catch util.die("out of memory");
        const ecr_secret = std.fmt.allocPrint(ctx.arena, "AWS:{s}", .{password}) catch util.die("out of memory");
        const ecr_auth = util.b64encode(ctx.arena, ecr_secret) catch util.die("out of memory");
        entries.append(ctx.arena, .{ .registry = registry, .auth = ecr_auth }) catch util.die("out of memory");

        const tmp = ctx.envNonEmpty("TMPDIR") orelse "/tmp";
        const cfg_dir = util.join(ctx, &.{
            tmp,
            std.fmt.allocPrint(ctx.arena, "yolo-ec2-docker-{d}", .{std.os.linux.getpid()}) catch "yolo-ec2-docker",
        });
        util.createDirPath(ctx, cfg_dir) catch |e| util.dief("ec2: can't create {s}: {t}", .{ cfg_dir, e });
        const cfg_text = dockerConfig(ctx.arena, entries.items) catch util.die("out of memory");
        util.writeFile(ctx, util.join(ctx, &.{ cfg_dir, "config.json" }), cfg_text, .fromMode(0o600)) catch |e|
            util.dief("ec2: can't write the docker config: {t}", .{e});
        ctx.setEnv("DOCKER_CONFIG", cfg_dir);
        defer util.removeTree(ctx, cfg_dir);

        if (util.findExecutable(ctx, "crane") == null)
            util.die("ec2: crane isn't in PATH (use the flake's yolo)");
        const tag = ecrTag(ctx.arena, digest) catch util.die("out of memory");
        const target = std.fmt.allocPrint(ctx.arena, "{s}/{s}:{s}", .{ registry, repo, tag }) catch util.die("out of memory");
        const copied = util.capture(ctx, &.{ "crane", "copy", source, target }, .{}) catch |e|
            util.dief("ec2: could not copy {s} to ECR: {t}", .{ source, e });
        if (copied.term != .exited or copied.code != 0)
            util.dief("ec2: could not copy {s} to ECR: {s}", .{ source, util.trim(copied.stderr) });

        // ECR may store another digest for the tag; use the one it reports.
        const verified = infra.awsTry(ctx, p, &.{ "ecr", "describe-images", "--repository-name", repo, "--image-ids", image_id }) orelse
            util.die("the aws CLI isn't in PATH");
        if (verified.term != .exited or verified.code != 0) {
            const by_tag = std.fmt.allocPrint(ctx.arena, "imageTag={s}", .{tag}) catch util.die("out of memory");
            const stored = infra.awsFor(ctx, p, &.{
                "ecr",         "describe-images", "--repository-name", repo,
                "--image-ids", by_tag,            "--query",           "imageDetails[0].imageDigest",
                "--output",    "text",
            });
            if (stored.len != 0)
                ecr_ref = std.fmt.allocPrint(ctx.arena, "{s}/{s}@{s}", .{ registry, repo, stored }) catch util.die("out of memory");
        }
    }

    // 4. What to authorize, and how big the instance is.
    const authorized = keys.authorizedKeys(ctx, key) catch |e| switch (e) {
        error.NoPublicKey => util.die(keys.no_public_key),
        else => util.die("out of memory"),
    };
    const instance_type = ctx.opt("EC2_INSTANCE_TYPE", "t3a.large");
    const disk_gb = ctx.opt("EC2_DISK_GB", "500");

    // 5. The session's local state, from here on.
    const dir = session.create(ctx, name, "ec2", harness);
    writeMeta(ctx, dir, "profile", profile);
    writeMeta(ctx, dir, "region", region);
    writeMeta(ctx, dir, "image", ecr_ref);
    writeMeta(ctx, dir, "state", "launching");
    util.writeFileOrDie(ctx, util.join(ctx, &.{ dir, "authorized_keys" }), authorized);
    const cname = docker.containerName(ctx.arena, name) catch util.die("out of memory");
    keys.prepareIrohSession(ctx, dir, cname, ctx.opt("RELAY", datum.default_relay));
    keys.recordIdentity(ctx, dir, key);

    // 6. The shared security group and instance profile (SSM needs the role).
    const sg = infra.ensureSecurityGroupFor(ctx, p, containerTag);
    infra.ensureInstanceProfileFor(ctx, p, containerTag);

    // 7. The AMI, and its root device name.
    const ami = infra.awsFor(ctx, p, &.{
        "ssm",     "get-parameter",   "--name",   aml2023_ami,
        "--query", "Parameter.Value", "--output", "text",
    });
    const root_dev = infra.awsFor(ctx, p, &.{
        "ec2",     "describe-images",          "--image-ids", ami,
        "--query", "Images[0].RootDeviceName", "--output",    "text",
    });

    // 8. The instance itself.
    const user_data = userData(ctx.arena, name) catch util.die("out of memory");
    const tmp = ctx.envNonEmpty("TMPDIR") orelse "/tmp";
    const ud_path = util.join(ctx, &.{
        tmp,
        std.fmt.allocPrint(ctx.arena, "yolo-ec2-user-data-{d}", .{std.os.linux.getpid()}) catch "yolo-ec2-user-data",
    });
    util.writeFileOrDie(ctx, ud_path, user_data);
    defer util.removeTree(ctx, ud_path);
    const id = infra.awsFor(ctx, p, &.{
        "ec2",
        "run-instances",
        "--image-id",
        ami,
        "--instance-type",
        instance_type,
        "--security-group-ids",
        sg,
        "--iam-instance-profile",
        std.fmt.allocPrint(ctx.arena, "Name={s}", .{containerTag}) catch "",
        "--block-device-mappings",
        std.fmt.allocPrint(ctx.arena, "DeviceName={s},Ebs={{VolumeSize={s},VolumeType=gp3,DeleteOnTermination=true}}", .{ root_dev, disk_gb }) catch "",
        "--metadata-options",
        "HttpTokens=required,HttpPutResponseHopLimit=1",
        "--user-data",
        std.fmt.allocPrint(ctx.arena, "file://{s}", .{ud_path}) catch "",
        "--tag-specifications",
        std.fmt.allocPrint(
            ctx.arena,
            "ResourceType=instance,Tags=[{{Key=Name,Value={s}}},{{Key=yolo,Value=1}},{{Key=yolo-session,Value={s}}},{{Key=yolo-harness,Value={s}}}]",
            .{ cname, name, harness },
        ) catch "",
        "--query",
        "Instances[0].InstanceId",
        "--output",
        "text",
    });
    writeMeta(ctx, dir, "instance", id);
    writeMeta(ctx, dir, "state", "starting");
    util.errPrint("launched {s} ({s}, profile {s}, {s})\n", .{ id, cname, p.profile, p.region });

    // 9. Start the container over SSM; the command carries a fresh ECR token,
    //    so it is deleted as soon as it has run.
    infra.waitSsmOnline(ctx, p, id, name);
    const secret_hex = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "iroh_secret" }), ""));
    const host_key = util.readFileMaybe(ctx, util.join(ctx, &.{ dir, "host_key" })) orelse "";
    const authorized_b64 = util.b64encode(ctx.arena, authorized) catch util.die("out of memory");
    const host_key_b64 = util.b64encode(ctx.arena, host_key) catch util.die("out of memory");
    const providers_env = ctx.opt("PROVIDERS_ENV", util.join(ctx, &.{ util.homeDir(ctx), ".config", "yolo", "providers.env" }));
    var provider_keys: std.ArrayList([]const u8) = .empty;
    var provider_lines: std.ArrayList([]const u8) = .empty;
    if (util.readFileMaybe(ctx, providers_env)) |text| {
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const k = util.providerName(line) orelse continue;
            provider_keys.append(ctx.arena, k) catch util.die("out of memory");
            provider_lines.append(ctx.arena, line) catch util.die("out of memory");
        }
    }
    const env_text = envFile(ctx.arena, .{
        .name = name,
        .secret_hex = secret_hex,
        .authorized_b64 = authorized_b64,
        .host_key_b64 = host_key_b64,
        .provider_keys = provider_keys.items,
        .provider_lines = provider_lines.items,
    }) catch util.die("out of memory");
    const script = startScript(ctx.arena, .{
        .name = name,
        .container = cname,
        .image = ecr_ref,
        .registry = registry,
        .user = "AWS",
        .token = infra.awsFor(ctx, p, &.{ "ecr", "get-login-password" }),
        .env_text = env_text,
    }) catch util.die("out of memory");
    const started = ssmRun(ctx, p, id, script, 900, true);
    if (started.stdout.len != 0) util.errPrint("{s}", .{started.stdout});
    if (started.stderr.len != 0) util.errPrint("{s}", .{started.stderr});
    if (started.code != 0) {
        writeMeta(ctx, dir, "state", "failed");
        util.dief("ec2: the session did not start: {s} (yolo logs {s})", .{ started.status_details, name });
    }

    // 10. Wait for SSH over iroh, then the session is ready.
    waitForSsh(ctx, dir, name);
    util.removeFile(ctx, util.join(ctx, &.{ dir, "state" }));
    util.errPrint("ready after {d}s: yolo attach {s}\n", .{ util.secondsSince(ctx, t0_launch), name });
    return 0;
}

fn writeMeta(ctx: Ctx, dir: []const u8, file: []const u8, value: []const u8) void {
    util.writeFileOrDie(
        ctx,
        util.join(ctx, &.{ dir, file }),
        std.fmt.allocPrint(ctx.arena, "{s}\n", .{value}) catch "",
    );
}

/// Poll SSH through the session's pinned host key until it answers, for up to
/// 10 minutes.
fn waitForSsh(ctx: Ctx, dir: []const u8, name: []const u8) void {
    const t0 = util.monoNow(ctx);
    while (true) {
        const ticket = util.readMeta(ctx, util.join(ctx, &.{ dir, "ticket" }), "");
        const identity = util.readFileMaybe(ctx, util.join(ctx, &.{ dir, "identity" }));
        const ident = if (identity) |i| util.trim(i) else null;
        const cname = docker.containerName(ctx.arena, name) catch name;
        const argv = session.sshArgs(ctx, .{
            .dir = dir,
            .alias = cname,
            .ticket = ticket,
            .identity = ident,
            .user = ctx.opt("USER", "drewr"),
            .forward_agent = mem.eql(u8, ctx.opt("FORWARD_AGENT", "1"), "1"),
            .args = &.{ "-o", "ConnectTimeout=20", "-o", "BatchMode=yes", "true" },
        });
        if (util.quiet(ctx, argv) == 0) return;
        if (util.secondsSince(ctx, t0) >= 600) {
            writeMeta(ctx, dir, "state", "failed");
            util.dief("no SSH after 10 min; try: yolo logs {s}", .{name});
        }
        util.sleep(ctx, 10_000);
    }
}

/// Run `script` on `instance` through SSM RunCommand and wait for it to finish.
/// The command is base64-wrapped so the parameters file stays small; with
/// `delete`, the invocation is removed afterwards (it holds the ECR token).
fn ssmRun(ctx: Ctx, p: infra.Profile, instance: []const u8, script: []const u8, timeout_s: i64, delete: bool) SsmResult {
    const encoded = util.b64encode(ctx.arena, script) catch util.die("out of memory");
    const params = std.fmt.allocPrint(ctx.arena, "{{\"commands\":[\"printf '%s' '{s}' | base64 -d | sh\"]}}", .{encoded}) catch
        util.die("out of memory");
    if (params.len > 22000)
        util.dief("ec2: the session setup is too large for an SSM command ({d} bytes)", .{params.len});
    const tmp = ctx.envNonEmpty("TMPDIR") orelse "/tmp";
    const path = util.join(ctx, &.{
        tmp,
        std.fmt.allocPrint(ctx.arena, "yolo-ec2-ssm-{d}.json", .{std.os.linux.getpid()}) catch "yolo-ec2-ssm.json",
    });
    util.writeFileOrDie(ctx, path, params);
    defer util.removeTree(ctx, path);

    const cid = infra.awsFor(ctx, p, &.{
        "ssm",               "send-command",                                                 "--document-name", "AWS-RunShellScript",
        "--instance-ids",    instance,                                                       "--parameters",    std.fmt.allocPrint(ctx.arena, "file://{s}", .{path}) catch "",
        "--timeout-seconds", std.fmt.allocPrint(ctx.arena, "{d}", .{timeout_s}) catch "900", "--query",         "Command.CommandId",
        "--output",          "text",
    });

    const t0 = util.monoNow(ctx);
    var result = SsmResult{ .code = 1, .stdout = "", .stderr = "", .status_details = "" };
    while (true) {
        const out = infra.awsFor(ctx, p, &.{
            "ssm",           "get-command-invocation", "--command-id", cid,
            "--instance-id", instance,                 "--query",      "[Status,StatusDetails,ResponseCode,StandardOutputContent,StandardErrorContent]",
            "--output",      "json",
        });
        const v = json.parse(ctx.arena, out) orelse util.dief("ec2: unexpected SSM answer: {s}", .{out});
        const items = switch (v) {
            .array => |a| a.items,
            else => &.{},
        };
        const status = if (items.len > 0) switch (items[0]) {
            .string => |s| s,
            else => "",
        } else "";
        const details = if (items.len > 1) switch (items[1]) {
            .string => |s| s,
            else => "",
        } else "";
        const code: u8 = if (items.len > 2) switch (items[2]) {
            .integer => |n| if (n >= 0 and n <= 255) @intCast(n) else 1,
            else => 0,
        } else 0;
        const stdout = if (items.len > 3) switch (items[3]) {
            .string => |s| s,
            else => "",
        } else "";
        const stderr = if (items.len > 4) switch (items[4]) {
            .string => |s| s,
            else => "",
        } else "";
        result = .{ .code = code, .stdout = stdout, .stderr = stderr, .status_details = details };
        const running = mem.eql(u8, status, "Pending") or mem.eql(u8, status, "InProgress") or
            mem.eql(u8, status, "Delayed") or mem.eql(u8, status, "Cancelling");
        if (!running) break;
        if (util.secondsSince(ctx, t0) > timeout_s + 60)
            util.die("the command on the instance didn't finish");
        util.sleep(ctx, 2_000);
    }
    if (delete) {
        const argv = infra.awsArgsFor(ctx.arena, p, &.{ "ssm", "delete-command", "--command-id", cid }) catch &.{};
        _ = util.quiet(ctx, argv);
    }
    return result;
}

/// SSH into the session: exec, so the exit code is ssh's.
pub fn ec2Attach(ctx: Ctx, name: []const u8, args: []const []const u8) u8 {
    const dir = session.dir(ctx, name);
    if (!util.fileExists(ctx, util.join(ctx, &.{ dir, "ticket" }))) util.dief("no local state for {s}", .{name});
    const ticket = util.readMeta(ctx, util.join(ctx, &.{ dir, "ticket" }), "");
    const identity = util.readFileMaybe(ctx, util.join(ctx, &.{ dir, "identity" }));
    const ident = if (identity) |i| util.trim(i) else null;
    const cname = docker.containerName(ctx.arena, name) catch name;
    util.replace(ctx, session.sshArgs(ctx, .{
        .dir = dir,
        .alias = cname,
        .ticket = ticket,
        .identity = ident,
        .user = ctx.opt("USER", "drewr"),
        .forward_agent = mem.eql(u8, ctx.opt("FORWARD_AGENT", "1"), "1"),
        .args = args,
    }));
}

/// A snapshot of the container's logs: SSM can't follow.
pub fn ec2Logs(ctx: Ctx, name: []const u8, args: []const []const u8) u8 {
    const dir = session.dir(ctx, name);
    if (!util.fileExists(ctx, util.join(ctx, &.{ dir, "instance" }))) util.dief("no local state for {s}", .{name});
    const instance = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "instance" }), ""));
    if (instance.len == 0) util.dief("ec2: no instance recorded for {s}", .{name});
    const p = infra.Profile{
        .profile = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "profile" }), "default")),
        .region = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "region" }), "us-east-1")),
    };
    for (args) |a| {
        if (mem.eql(u8, a, "-f") or mem.eql(u8, a, "--follow"))
            util.die("ec2: logs can't follow (-f) through SSM; run it again for a snapshot");
    }
    const cname = docker.containerName(ctx.arena, name) catch name;
    var script: std.ArrayList(u8) = .empty;
    script.appendSlice(ctx.arena, "docker logs") catch util.die("out of memory");
    if (args.len == 0) script.appendSlice(ctx.arena, " --tail 2000") catch util.die("out of memory");
    for (args) |a| {
        script.append(ctx.arena, ' ') catch util.die("out of memory");
        script.appendSlice(ctx.arena, shellQuote(ctx.arena, a) catch util.die("out of memory")) catch util.die("out of memory");
    }
    script.append(ctx.arena, ' ') catch util.die("out of memory");
    script.appendSlice(ctx.arena, shellQuote(ctx.arena, cname) catch util.die("out of memory")) catch util.die("out of memory");
    const r = ssmRun(ctx, p, instance, script.items, 180, false);
    util.outRaw(r.stdout);
    if (r.stderr.len != 0) util.errPrint("{s}", .{r.stderr});
    return r.code;
}

/// The ec2 sessions, grouped by the account and region they live in.
pub fn ec2Ls(ctx: Ctx, full: bool) u8 {
    _ = full;
    const st = session.state(ctx);
    const Group = struct {
        p: infra.Profile,
        names: std.ArrayList([]const u8),
        ids: std.ArrayList([]const u8),
    };
    var groups: std.ArrayList(Group) = .empty;
    for (session.localSessions(ctx, "ec2")) |n| {
        const dir = util.join(ctx, &.{ st, n });
        const p = infra.Profile{
            .profile = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "profile" }), "default")),
            .region = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "region" }), "us-east-1")),
        };
        var g: ?*Group = null;
        for (groups.items) |*candidate| {
            if (mem.eql(u8, candidate.p.profile, p.profile) and mem.eql(u8, candidate.p.region, p.region)) {
                g = candidate;
                break;
            }
        }
        if (g == null) {
            groups.append(ctx.arena, .{ .p = p, .names = .empty, .ids = .empty }) catch util.die("out of memory");
            g = &groups.items[groups.items.len - 1];
        }
        g.?.names.append(ctx.arena, n) catch util.die("out of memory");
        const id = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "instance" }), ""));
        if (id.len != 0) g.?.ids.append(ctx.arena, id) catch util.die("out of memory");
    }
    for (groups.items) |g| {
        const Seen = struct { id: []const u8, state: []const u8, kind: []const u8 };
        var seen: std.ArrayList(Seen) = .empty;
        if (g.ids.items.len != 0) {
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(ctx.arena, &.{ "ec2", "describe-instances", "--instance-ids" }) catch util.die("out of memory");
            argv.appendSlice(ctx.arena, g.ids.items) catch util.die("out of memory");
            argv.appendSlice(ctx.arena, &.{
                "--query", "Reservations[].Instances[].[InstanceId,State.Name,InstanceType]", "--output", "text",
            }) catch util.die("out of memory");
            const r = infra.awsTry(ctx, g.p, argv.items) orelse util.die("the aws CLI isn't in PATH");
            if (r.term != .exited or r.code != 0) {
                util.warn("can't list ec2 sessions in {s} ({s}): {s}", .{ g.p.profile, g.p.region, util.trim(r.stderr) });
                continue;
            }
            var it = mem.splitScalar(u8, r.stdout, '\n');
            while (it.next()) |line| {
                var words = mem.tokenizeAny(u8, line, " \t\r");
                const id = words.next() orelse continue;
                const state = words.next() orelse continue;
                const kind = words.next() orelse "-";
                if (!mem.startsWith(u8, id, "i-")) continue;
                seen.append(ctx.arena, .{ .id = id, .state = state, .kind = kind }) catch util.die("out of memory");
            }
        }
        util.sayf("profile {s}, {s}", .{ g.p.profile, g.p.region });
        const header = [_][]const u8{ "NAME", "INSTANCE", "STATE", "TYPE" };
        var rows: std.ArrayList([]const []const u8) = .empty;
        rows.append(ctx.arena, &header) catch util.die("out of memory");
        for (g.names.items) |n| {
            const dir = util.join(ctx, &.{ st, n });
            const id = util.readMeta(ctx, util.join(ctx, &.{ dir, "instance" }), "");
            var found: ?Seen = null;
            for (seen.items) |s| {
                if (mem.eql(u8, s.id, id)) {
                    found = s;
                    break;
                }
            }
            // No id yet: still launching, so the recorded state is the answer.
            const row = if (id.len == 0) blk: {
                var state = util.readMeta(ctx, util.join(ctx, &.{ dir, "state" }), "");
                if (state.len == 0) state = "-";
                break :blk ctx.arena.dupe([]const u8, &.{ n, "-", state, "-" }) catch util.die("out of memory");
            } else if (found) |s|
                ctx.arena.dupe([]const u8, &.{ n, id, s.state, s.kind }) catch util.die("out of memory")
            else
                ctx.arena.dupe([]const u8, &.{ n, id, "gone", "-" }) catch util.die("out of memory");
            rows.append(ctx.arena, row) catch util.die("out of memory");
        }
        const rendered = util.renderTable(ctx.arena, rows.items) catch util.die("out of memory");
        util.outRaw(rendered);
    }
    return 0;
}

/// Terminate the instance; keep the local state when that fails, so nothing is
/// orphaned. ECR is never touched: the mirrored digest is cached for reuse.
pub fn ec2Rm(ctx: Ctx, name: []const u8) u8 {
    const dir = session.dir(ctx, name);
    if (!util.fileExists(ctx, dir)) util.dief("no local state for {s}", .{name});
    const p = infra.Profile{
        .profile = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "profile" }), "default")),
        .region = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "region" }), "us-east-1")),
    };
    const id = util.trim(util.readMeta(ctx, util.join(ctx, &.{ dir, "instance" }), ""));
    if (id.len != 0) {
        const r = infra.awsTry(ctx, p, &.{ "ec2", "terminate-instances", "--instance-ids", id }) orelse
            util.die("the aws CLI isn't in PATH");
        if (r.term != .exited or r.code != 0) {
            util.warn("couldn't terminate {s} ({s}); keeping {s}'s state (aws sso login --profile {s}?)", .{
                id, util.trim(r.stderr), name, p.profile,
            });
            return 1;
        }
    }
    util.errPrint("terminated {s}\n", .{if (id.len == 0) "-" else id});
    util.removeTree(ctx, dir);
    return 0;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "ec2: env file is the six-line header plus provider lines" {
    const a = std.testing.allocator;
    const key_names = [_][]const u8{ "ANTHROPIC_API_KEY", "OPENAI_API_KEY" };
    const lines = [_][]const u8{ "ANTHROPIC_API_KEY=sk-a", "OPENAI_API_KEY=sk-o" };
    const text = try envFile(a, .{
        .name = "x",
        .secret_hex = "ab",
        .authorized_b64 = "YXV0aA==",
        .host_key_b64 = "aG9zdA==",
        .provider_keys = &key_names,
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

test "ec2: the IO boundary is analyzed" {
    // Nothing calls these until the backend is wired into main.zig; taking
    // their addresses makes the test build compile them now.
    _ = &ec2New;
    _ = &ec2Attach;
    _ = &ec2Logs;
    _ = &ec2Ls;
    _ = &ec2Rm;
    _ = &ssmRun;
    _ = &waitForSsh;
}
