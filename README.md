# yolo

Run coding agents in named, isolated sessions, either locally (Podman) or
on [Datum Compute](https://datum.net). Each session runs one
harness's image: `claude` (default), `gemini`, `codex`, `opencode` or `pi`.

```sh
yolo new work -v ~/src/app:/work/app       # local container (podman backend)
yolo attach work                           # zsh as drewr; run your agent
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
| Runs on | this machine, container `yolo-NAME` | Datum Compute, workload `yolo-NAME`, `us-east-1`; unikernel class, or `--class general-purpose` |
| Attach | `podman exec` | SSH over iroh, host key pinned; no inbound ports |
| HOME | `~/.local/share/yolo/home` on the host, shared by podman sessions | a JuiceFS home shared by all Datum sessions |
| Workspaces | `-v HOST:CONTAINER` at `new` | `ws clone/open/save/close` (repos in RAM, saved to the shared home) |
| Provider keys | `~/.config/yolo/providers.env` (KEY=value, 0600) | the Datum Secret `agent-providers` |
| SSH agent | relayed while attached; or an injected key (`SSH_PRIVATE_KEY_FILE`, needed for podman on macOS) | forwarded while attached |
| Images | `yolo/HARNESS:local`, built locally on first use on top of `yolo-base:local` | built on the EC2 build box, pinned in `image/images` (`image/images-general-purpose` for general-purpose) |

Choose the default backend with `YOLO_BACKEND=datum` (otherwise `podman`).
Podman is the runtime, with colima or docker detected as fallbacks. An
older session's `docker` backend record is rewritten to `podman` on the next
run. `YOLO_PODMAN_HOME` overrides the shared home.

## Inside a session

The same image and init run on both backends:

- You log in as **`drewr`**, with zsh and the dotfiles' zsh config. On podman
  the user takes your host uid, so files in the home and the workspaces stay
  yours.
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
llm-agents.nix plus a shared base. The llm-agents and nixpkgs revisions follow
the [dotfiles](https://github.com/drewr/dotfiles) through the flake's
`dotfiles` input (`yolo sync-pins`, run by every Datum build), and so does the
zsh config.

```sh
yolo build claude                         # podman: yolo/claude:local
yolo build claude codex --backend datum   # on the EC2 build box; updates image/images
yolo build claude --backend datum --class general-purpose   # updates image/images-general-purpose
nix flake update dotfiles --flake image   # follow newer dotfiles, then build
```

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
  unit and golden tests. A bare `zig-out/bin/yolo` has no
  `dumbpipe`/`socat`/`buildctl` on PATH, so use `./result/bin/yolo` or
  `nix develop` for Datum sessions and builds.
- **podman backend:** Podman, on x86_64 or aarch64 (Apple Silicon); colima or
  docker work as fallbacks.
- **datum backend:** `datumctl` signed in to Datum (production), `ssh`,
  `ssh-keygen` and `ssh-add`. Building Datum images needs the EC2 build box
  (`infra/buildbox/ec2`) and the `aws` CLI to manage it.
