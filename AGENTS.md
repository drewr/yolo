# Agent Instructions

yolo runs coding agents in named, isolated sessions on two backends: local
containers (podman; colima or docker as fallback) and Datum Compute. See README.md for usage.

## No hard-coded identity

No code, default, test fixture or image may hard-code information that identifies
a person: emails, login names, Datum sessions or projects, AWS account IDs or
profiles, buckets, personal registries or repositories. Identity comes from the
environment or from `~/.config/yolo/yolo.conf` (see README.md, Configuration;
`util.loadConf`), and tests use placeholders such as `example` and `someone`.
Links to where the source lives (the README's install line, `github:drewr/yolo`
comments, the `zigutils` input) are fine; the pin files `image/images*` and the
lock files are the exception for now.

## Commit Conventions

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0-beta.2/):

```
<type>[optional scope]: <description>

[optional body]

[optional footer]
```

Common types: `feat`, `fix`, `chore`, `docs`, `refactor`, `ci`

## Language: Zig

The CLI is Zig, built with `zigutils`' `zig-dev` pin (the flake's
`packages.<system>.zig-dev`), so the compiler is bumped in one place. Write new
host-side tooling in Zig, in the style of the modules in `src/` (after
drewr/zigutils):

- One module per concern under `src/` (`util`, `json`, `session`, `keys`,
  `datum`, `podman`, `infra`, `images`), with `main.zig` holding dispatch, the
  usage text and the `Backend` union. A new backend is a new arm of the union
  plus its name in `loadBackend`.
- In each file: pure `pub` functions first, then an `// IO boundary` divider,
  then the IO. Tests are `test` blocks next to the code; compatibility
  vectors (from the Haskell version this ports) are in
  `src/compat/vectors.txt`.
- Hand-rolled argument parsing where commands pass arguments through (like
  `yolo attach`). `std.process.spawn` for children, `std.Io.Dir` for files,
  `std.Io.File.stdout()` for output. Prefer `std` to a third-party package; the
  repo has no `build.zig.zon`.
- `Ctx` (`util.zig`) carries the `io`, the allocators and the environment.
  Use `util.say`/`sayf`/`errPrint` for output, `util.die` for errors, and
  `util.capture`/`quiet`/`inherit`/`replace` for children.
- Interactive commands (`attach`) inherit the terminal (`util.inherit`) or
  replace the process (`util.replace`, execve).
- `nix develop` gives the pinned `zig`; then `zig build` and
  `./zig-out/bin/yolo`, or `zig build run -- ARGS`. The flake wrapper adds
  `dumbpipe`, `socat` and `buildctl` to PATH and points `YOLO_ROOT` at its
  read-only source; a bare `zig-out/bin/yolo` lacks those tools. Commands that
  write to `image/` refuse the store copy.
- Tools that aren't in nixpkgs or must be the host's own (datumctl,
  podman (colima or docker as fallback), ssh, ssh-keygen, ssh-add, aws, nix, git) come from
  PATH; say so in the module's header comment.

Not everything moves: the scripts inside the image (`image/init.sh`, `ws`,
`agent-providers`, `nix-zsh-env`) stay POSIX sh. The image has no Zig
toolchain and init is PID 1, so the in-image scripts use absolute paths
throughout.

## Structure

- `src/`: the CLI. Sessions are directories under `$YOLO_STATE`; `main.zig`'s
  `Backend` union (`new`, `attach`, `ls`, `logs`, `rm`) has an arm per backend,
  and `loadBackend` maps a name to one. `images.zig` holds the Datum image
  builds and `yolo sync-pins`.
- `yolo infra BOX ...`: the EC2 build box and the JuiceFS metadata host;
  `yolo build --backend datum` starts the build box when BuildKit doesn't
  answer, and reads its ticket over SSM when none is saved.
- `image/Dockerfile.local` builds the local images in two layers (`yolo-base:local` for the base tools, a harness layer on top; `yolo build --backend podman` builds both). The Datum image (`image/Dockerfile`) is unchanged by this.
- `image/init.sh` is PID 1 in every image. `YOLO_MODE=datum` (the default)
  serves SSH over iroh and mounts the shared home; `YOLO_MODE=local` sets up
  the same user and environment and idles for `podman exec`.
- Paths in init are inside the sandbox. The one host path it touches is the
  top of the podman backend's bind-mounted home, and only to hand it back to
  the host user.
- Session files are an interface: sessions made by an older yolo must keep
  working (`iroh_secret`, `ticket`, `known_hosts`, `class`, ...). An older
  session's `docker` backend record is rewritten to `podman` on the next run.

## Checks

Before committing:

- `nix build` must succeed: it builds `yolo` with `ReleaseSafe` and runs the
  tests in its check phase.
- `zig build test` (unit + compatibility vectors) and
  `zig build -Doptimize=ReleaseSafe` must succeed in `nix develop`, and
  `zig fmt --check src build.zig` must be clean.
- Run what you changed for real (`yolo new`/`attach`/`rm` on each backend you
  touched).
- shellcheck the in-image scripts:
  `nix run nixpkgs#shellcheck -- -x image/init.sh image/ws image/agent-providers image/nix-zsh-env image/setup-runtime image/jump`

Image changes must evaluate for both systems
(`nix eval --raw ./image#packages.x86_64-linux.claude.drvPath`, and
`aarch64-linux`). Datum images are built on the EC2 build box, never locally.
Only the claude image is pinned in `image/images`; the other harnesses'
definitions stay in the flake but are not built. Rebuild it after changing
anything in `image/` (`yolo build claude --backend datum`), and commit the
new digest in `image/images` together with the change. The jump image is
rebuilt the same way (`yolo build jump --backend datum`); its pin goes in
`image/images` once built.

## Claude settings (podman backend)

`image/claude/settings.json` and `claude-state.json` seed a podman session's
home when it has none. If the API key is rotated, attach to a session, answer
the approval prompt, then copy the new `customApiKeyResponses.approved` value
from `~/.claude.json` into `image/claude/claude-state.json`.
