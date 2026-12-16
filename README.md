# yolo

Run coding agents in named, isolated sessions, either locally (Podman) or
on [Datum Compute](https://datum.net). Each session runs one harness's image: `claude`.

```sh
yolo new work -v ~/src/app:/work/app       # local container (podman backend)
yolo attach work                           # zsh as your user; run your agent
yolo new far --backend datum               # same image, on Datum Compute
yolo ls
yolo rm work
```

`yolo help` lists every command. After `yolo new`, each session remembers its
backend, so the other commands just take the name.

Datum sessions follow you between machines: Datum is the source of truth, and
local state is a cache. `yolo ls` sets up every Datum session that has none
here and drops local sessions whose workload is gone; `attach`, `logs` and
`rm` set up a session they don't know yet the same way. You still need a key
the session authorizes.

## Backends

| | podman | datum |
| - | - | - |
| Runs on | this machine, container `yolo-NAME` | Datum Compute, workload `yolo-NAME`, `us-east-1`; general-purpose class |
| Attach | `podman exec` | SSH over iroh, host key pinned; no inbound ports |
| HOME | `~/.local/share/yolo/home` on the host, shared by podman sessions | a JuiceFS home shared by all Datum sessions |
| Workspaces | `-v HOST:CONTAINER` at `new` | `ws clone/open/save/close` (repos in RAM, saved to the shared home) |
| Provider keys | `~/.config/yolo/providers.env` (KEY=value, 0600) | the Datum Secret `agent-providers` |
| SSH agent | relayed while attached; or an injected key (`YOLO_SSH_PRIVATE_KEY_FILE`, needed for podman on macOS) | forwarded while attached |
| Images | `yolo/HARNESS:local`, built locally on first use on top of `yolo-base:local` | built on the EC2 build box, pinned in `image/images` |

Choose the default backend with `YOLO_BACKEND=datum` (otherwise `podman`).
Podman is the runtime, with colima or docker detected as fallbacks. An
older session's `docker` backend record is rewritten to `podman` on the next
run. `YOLO_PODMAN_HOME` overrides the shared home.

### Jump boxes (datum)

`yolo new NAME --agent jump --backend datum` makes a jump box, a session that
holds SSH keys and connections for you (see `docs/jump-host-plan.md`). Besides
the Workload, `new` creates in the session's project:

- the ServiceAccount `jump-NAME`, with the editor role on the project through
  the PolicyBinding `jump-NAME-PROJECT` in the organization's namespace;
- a ServiceAccountKey for that account. Its credentials go straight into the
  Secret `yolo-NAME-config` (key `datum-credentials.json`), and the ConfigMap
  `yolo-NAME-config` is created empty. Together they are the box's Config,
  `datum://PROJECT/yolo-NAME-config`.

The Workload gets `YOLO_CONFIG_URL`, `YOLO_BOX`, `YOLO_GENERATION=1` and the
credentials as `YOLO_DATUM_CREDENTIALS_JSON`. A jump box has no shared home
unless `--home` asks for one. The organization is the one datumctl's active
context names for the project, so run `new` from that context.

`yolo rm NAME` deletes all of these, and skips any that are already gone. If
`new` fails part way, it deletes what it had made before it exits. Names are
recorded in the session directory (`jump_sa`, `jump_binding`, `jump_org`);
the credentials are never written to disk or printed.

`yolo attach` doesn't forward your SSH agent to a jump box. `-A` in the
arguments turns it on again.

The box can also hold a connection to a host that isn't a yolo session:
`yolo jump BOX connect [--accept-new] [USER@]HOST[:PORT]`, with the host key
it finds in `~/.ssh/known_hosts` (or `--accept-new` to trust the one the host
offers). If the host is sometimes unreachable from the box (behind NAT or a
firewall), run `pigeons roost` on it and pass the endpoint id it prints:
`yolo jump BOX connect --accept-new --pigeons ID [USER@]HOST[:PORT]`. The box
then tries the direct route first and falls back to the roost
(`pigeons fly --stdio`), so sshd on it needs no public address. The jump box
holding such a connection also works for `ssh` typed by hand on the box.

## Inside a session

The same image and init run on both backends:

- You log in as **`YOLO_USER`** (default: your local user), with zsh and, if
  you set `YOLO_DOTFILES`, your dotfiles' zsh config. The image's own user is a
  placeholder that init renames to that name at boot. On podman the user takes
  your host uid, so files in the home and the workspaces stay yours.
- **`nix`** works (`nix shell nixpkgs#tool`), with nixpkgs pinned to the
  images' revision.
- claude starts with **Remote Control** on. On podman it is seeded with the
  settings in `image/claude/`: dangerous mode, the rtk hook and the Datum
  plugins. Whether Datum sessions get the same settings is still open.
- `agent-providers` and `with-provider` wire providers such as TokenRouter and
  subconscious into the harnesses (`image/providers`).
- On podman, the dotfiles' `d/bin` scripts are on PATH in the base image, and
  `perl` is wrapped with `Modern::Perl`, `Math::Random::Secure` and `JSON::XS`.
  The scripts' own deps (awscli2, keychain, scrot, …) are not baked in —
  `nix shell nixpkgs#awscli2` etc. Laptop-only ones (python2 for `took`,
  gpg-based `s3c`/`gpgg`) work there too.
- git over SSH uses your keys through the forwarded agent. Pass
  `GIT_NAME`, `GIT_EMAIL`, `GIT_SIGNING_KEY` and `GITHUB_TOKEN` (podman) to set
  identity and signing.

## Images

`image/flake.nix` builds one rootfs per harness from Nix: the harness from
llm-agents.nix plus a shared base. The pinned images in `image/images` are
GHCR packages; `yolo new` refuses an image the cluster can't pull
anonymously, so the pins are expected to be public — if yours aren't (or you
want your own), see "Private images" in docs/datum.md
(`YOLO_DATUM_PULL_SECRET`; `YOLO_IMAGE_PULL_CHECK=0` skips the check).
Only `claude` is pinned in `image/images` and rebuilt; the other harnesses'
definitions stay in the flake but are not built or pinned. With `YOLO_DOTFILES` set to a flake
reference for your dotfiles (for example `github:OWNER/dotfiles`), the
llm-agents and nixpkgs revisions follow them through the flake's `dotfiles`
input (`yolo sync-pins`, run by every Datum build), and so does the zsh config
in the images. Without it the images have no zsh config and the lock keeps its
pins. The dotfiles are baked into the image; build public images only with a
dotfiles repo you're willing to publish. `yolo build --backend datum` needs
`YOLO_REGISTRY`.

```sh
yolo build claude                         # podman: yolo/claude:local
yolo build claude --backend datum   # on the EC2 build box; updates image/images
nix flake update dotfiles --flake image   # follow newer dotfiles, then build
```

Every image also ships `setup-runtime`, which installs t3 and tailscale into
the session's `$HOME/.local` on demand — nothing of them ships in the image.
Run `ssh BOX setup-runtime all` (or `t3` / `tailscale` separately); t3's
runtime is downloaded from its GitHub release and checksum-verified, and
`t3 serve` starts supervised, exposed over the tailnet with `--tailscale-serve`.
The tailscale auth key comes from the argument, stdin, or — on a jump box —
`tailscale-authkey` in the box's Config
(`yolo cfg put --secret tailscale-authkey < KEY`); `t3 pair --tailscale`
prints the pairing details for your T3 Code client.

## Configuration

Nothing about you is built in: your login name, Datum session, registry, AWS
profile and the like come from the environment or from
`$XDG_CONFIG_HOME/yolo/yolo.conf` (`~/.config/yolo/yolo.conf`). The order is:
an environment variable, then `yolo.conf`, then the built-in default. A
variable set to the empty string still counts as set.

`yolo.conf` has one `KEY=VALUE` per line. Blank lines and lines starting with
`#` are ignored; a `#` after whitespace starts a comment at the end of a line;
whitespace around the key and the value is trimmed; a value may be in single or
double quotes (nothing inside them is a comment); a leading `~/` is your home
directory. A line that isn't `KEY=VALUE` is reported and skipped. A missing
file is fine.

```sh
# ~/.config/yolo/yolo.conf
YOLO_BACKEND=datum
YOLO_REGISTRY=ghcr.io/OWNER              # required by yolo build
YOLO_DOTFILES=github:OWNER/dotfiles/REV  # optional; pin a rev, or builds follow the latest commit
YOLO_AWS_PROFILE=my-profile
```

Each `YOLO_NAME` also reads the older `AGENT_SANDBOX_NAME`. A name marked
(was X) still reads X too.

**General**

| Variable | Default |
| - | - |
| `YOLO_ROOT` | the source built into yolo; a checkout for `image/` |
| `YOLO_STATE` | `~/.local/state/yolo/sessions` |
| `YOLO_BACKEND` | `podman` |
| `YOLO_AGENT` | `claude` (the only harness pinned in `image/images`) |
| `YOLO_USER` | your local user (`$USER`); the login user in sessions |
| `YOLO_FORWARD_AGENT` | `1`; `0` stops forwarding the SSH agent |

**Datum**

| Variable | Default |
| - | - |
| `YOLO_DATUM_SESSION` | datumctl's active session (`USER@ENDPOINT`); new sessions record the one they were made in |
| `YOLO_DATUM_PROJECT` | datumctl's active project (passed as `--project`); new sessions record the one they were made in |
| `YOLO_DATUM_CREDENTIALS` | none; a service account's credentials JSON (mode 0600 or stricter) for `yolo cfg` on `datum://` Configs. Without it, `yolo cfg` uses `datumctl auth get-token` |
| `YOLO_DATUM_API` | `https://api.datum.net`; the Datum API that `yolo cfg` talks to |
| `YOLO_DATUM_AUTH` | `https://auth.datum.net`; the auth server whose token endpoint exchanges a service account's JWT |
| `YOLO_DATUM_PULL_SECRET` (was `YOLO_PULL_SECRET`) | none: no `imagePullSecrets`, so the images must be public |
| `YOLO_IMAGE_PULL_CHECK` | `1`; `0` skips the image pullability preflight in `yolo new` |
| `YOLO_LOCATION` | `us-east-1` |
| `YOLO_NETWORK` | `default` |
| `YOLO_INSTANCE_TYPE` | `datumcloud/d1-standard-2` |
| `YOLO_CLASS` | `general-purpose` (the only class) |
| `YOLO_RELAY` | `https://use1-1.relay.n0.iroh.link./` |
| `YOLO_HOME_SECRET` | `agent-home` |
| `YOLO_PROVIDERS_SECRET` | `agent-providers` |
| `YOLO_JFS_OPTS` | none; extra `juicefs mount` options |
| `YOLO_IMAGE` | none; run this image instead of the pinned one |
| `YOLO_IMAGES` (was `YOLO_GP_IMAGES`) | `$YOLO_ROOT/image/images` |

**Podman**

| Variable | Default |
| - | - |
| `YOLO_PODMAN_HOME` | `~/.local/share/yolo/home` |
| `YOLO_PROVIDERS_ENV` | `~/.config/yolo/providers.env` |
| `YOLO_RUNTIME` | the first of podman, colima and docker that is up |
| `YOLO_SSH_PRIVATE_KEY` (was `SSH_PRIVATE_KEY`) | none; base64 private key for runtimes that can't relay the agent |
| `YOLO_SSH_PRIVATE_KEY_FILE` (was `SSH_PRIVATE_KEY_FILE`) | none; path of such a key |

**Image builds**

| Variable | Default |
| - | - |
| `YOLO_REGISTRY` (was `AGENT_IMAGE_REGISTRY`) | none; required by `yolo build --backend datum` (for example `ghcr.io/OWNER`) |
| `YOLO_DOTFILES` | none; a flake reference such as `github:OWNER/dotfiles` for the zsh config and pins |
| `YOLO_BUILDBOX_PORT` (was `BUILDBOX_PORT`) | `12340` |
| `YOLO_BUILDBOX_TICKET` (was `BUILDBOX_TICKET`) | none; read from the box over SSM |

**yolo infra**

| Variable | Default |
| - | - |
| `YOLO_AWS_PROFILE` | none: no `--profile`, so the AWS CLI's own lookup (it honors `AWS_PROFILE`) |
| `YOLO_INFRA_SOURCE` | `github:OWNER/REPO` from this checkout's `origin` remote; the flake the boxes fetch their config from |
| `YOLO_META_BUCKET` | none; required by `yolo infra meta launch` (the S3 bucket of the metadata backups) |
| `YOLO_INFRA_TYPE` (was `TYPE`) | per box |
| `YOLO_INFRA_DISK_GB` (was `DISK_GB`) | per box |
| `YOLO_INFRA_IPV6` (was `IPV6`) | per box (build box `0`, meta `1`) |

The meta box reads its bucket at run time from `/var/lib/agent-meta/bucket`,
which `yolo infra meta launch` writes from `YOLO_META_BUCKET`. A meta box
launched before that needs the file written once (over SSM), or its nightly
backup fails with a message saying so.

## Layout

| Path | What |
| - | - |
| `src/` | the Zig CLI: `main.zig` dispatch, one module per backend and concern |
| `build.zig`, `flake.nix` | the build; the flake pins `zigutils`' Zig and wraps the binary |
| `image/` | image flake, Dockerfiles (`Dockerfile` for Datum, `Dockerfile.local` for two-layer local images: `yolo-base:local` + a harness layer, rootfs built on the host; `Dockerfile.local-nix` builds it in-container on macOS), in-image scripts (init, `ws`, `agent-providers`), pinned Datum images |
| `infra/buildbox/ec2`, `infra/meta/ec2` | EC2 build box and JuiceFS metadata host (NixOS configs; `yolo infra`) |
| `docs/` | Datum details and the shared-home benchmarks |

## Requirements

- **Nix.** `yolo` is built by the flake, with Zig pinned through `zigutils`:

  ```sh
  nix build                              # ./result/bin/yolo
  nix profile install github:drewr/yolo  # on PATH
  ```

  The wrapper adds `dumbpipe`, `socat` and `buildctl` to PATH and points
  `YOLO_ROOT` at the source it was built from. `yolo version` says which build
  you're running: the commit and date it was compiled from (`-dirty` if from
  uncommitted changes). `YOLO_ROOT=<checkout>` points it at a checkout instead;
  `yolo build --backend datum` and `yolo sync-pins` need one, since they rewrite
  `image/`.
- **Development:** `nix develop` gives the pinned `zig`, then `zig build` and
  `./zig-out/bin/yolo` (or `zig build run -- ARGS`); `zig build test` runs the
  unit and compatibility-vector tests. A bare `zig-out/bin/yolo` has no
  `dumbpipe`/`socat`/`buildctl` on PATH, so use `./result/bin/yolo` or
  `nix develop` for Datum sessions and builds.
- **podman backend:** Podman, on x86_64 or aarch64 (Apple Silicon); colima or
  docker work as fallbacks.
- **datum backend:** `datumctl` signed in to Datum (production), `ssh`,
  `ssh-keygen` and `ssh-add`. Building Datum images needs the EC2 build box
  (`infra/buildbox/ec2`) and the `aws` CLI to manage it.
