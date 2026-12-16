{
  # yolo session images: one image per harness (claude-code, gemini-cli, codex,
  # opencode, pi), each with the same login environment.
  # The datum backend runs the x86_64-linux images on Datum Compute, reached by
  # SSH over iroh; the podman backend runs the host's architecture
  # (x86_64-linux or aarch64-linux). Providers beyond each harness's native
  # ones come from ./providers via agent-providers. With YOLO_DOTFILES set,
  # llm-agents and nixpkgs follow the dotfiles' pins (`yolo sync-pins`, run by
  # `yolo build`).
  #
  # Every tool ships as its full nix closure at the original /nix/store paths:
  # no patchelf (it can corrupt Bun executables), and wrapBuddy's hardcoded
  # loader and glibc paths resolve as built. One image per harness
  # (packages.<system>.<harness>; the Dockerfile's HARNESS build arg):
  #   yolo build claude --backend datum     # on the EC2 build box
  #   yolo build claude                     # local podman image
  description = "yolo session images, one per harness";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Same rev as the dotfiles when there are any (`yolo sync-pins`), but on
    # llm-agents' own nixpkgs rather than following ours as the dotfiles do: the
    # harness versions are the same, and only these builds are in
    # cache.numtide.com.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # Your dotfiles: their zsh config goes into every image, and sync-pins reads
    # their flake.lock so llm-agents and nixpkgs match a laptop with them. The
    # default is this repository, which has no zsh config, so the images get
    # none; yolo overrides it with $YOLO_DOTFILES (--override-input dotfiles
    # github:OWNER/dotfiles). Not a relative path: Lix can't fetch those.
    dotfiles = { url = "github:drewr/yolo"; flake = false; };
    # The yolo CLI, for the jump image, which launches sandboxes itself. Pinned
    # in flake.lock; bump it (`nix flake update yolo`) when the CLI changes.
    yolo = {
      url = "github:drewr/yolo/main";
      # The yolo input's pinned zig-dev snapshot is deleted from ziglang.org
      # shortly after each master build; follow our zigutils instead so the
      # jump image builds with a living compiler.
      inputs.zigutils.follows = "zigutils";
    };
    # The compiler yolo is built with. Same repo as yolo's own zigutils input;
    # kept here so image builds don't depend on the (dead) snapshot pinned
    # transitively inside the yolo input.
    zigutils.url = "github:drewr/zigutils";
    # The credential broker (yolo-broker, yolo-broker-proxy) and the tokenizer
    # it runs beside. Not a relative path: Lix can't fetch those. Follows our
    # nixpkgs so the images carry one glibc.
    broker = {
      url = "github:drewr/yolo/main?dir=broker";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, llm-agents, dotfiles, yolo, broker, zigutils }:
  let
    # x86_64-linux for Datum Compute and Intel hosts; aarch64-linux for the
    # podman backend on Apple Silicon (podman machine / Docker Desktop VMs).
    systems = [ "x86_64-linux" "aarch64-linux" ];

    # The login user (SSH lands here, not root), whose HOME is the shared home.
    # A placeholder: init renames it at boot to $YOLO_USER (yolo passes it in).
    user = { name = "agent"; uid = 1000; };

    perSystem = system: let
      pkgs = nixpkgs.legacyPackages.${system};
      # rtk, the token-saving command proxy yolo's claude hook runs: the upstream
      # release binary. nixpkgs' rtk is unfree (Apache-2.0 / BUSL-1.1), so it
      # isn't in cache.nixos.org and compiled from source in every image build.
      # x86_64 has a static musl build (in the release's checksums.txt);
      # aarch64 only a glibc build, which autoPatchelfHook points at nix's glibc.
      rtkSrc = {
        x86_64-linux = {
          asset = "rtk-x86_64-unknown-linux-musl.tar.gz";
          hash = "sha256-W5GcO8y3mbZ6YYZtDmF0EKT83xc+JhREDlneL6IANDY=";
        };
        aarch64-linux = {
          asset = "rtk-aarch64-unknown-linux-gnu.tar.gz";
          hash = "sha256-zWJ8QJGtkLXlrKg8pa9m7kuKqFN6c2Uz+pBUT0YfHCs=";
        };
      }.${system};
      rtk = pkgs.stdenv.mkDerivation {
        pname = "rtk";
        version = "1.0.1";
        src = pkgs.fetchurl {
          url = "https://github.com/rtk-ai/rtk/releases/download/v1.0.1/${rtkSrc.asset}";
          inherit (rtkSrc) hash;
        };
        sourceRoot = ".";
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        buildInputs = [ pkgs.stdenv.cc.cc.lib ];
        installPhase = "install -Dm755 rtk $out/bin/rtk";
      };
      # datumctl, for the Datum images and the jump image: the upstream release
      # binary (a static Go executable, so no patchelf). Not in nixpkgs. In a
      # Datum session it has no system keyring, so `datumctl login --no-browser`
      # stores credentials in ~/.datumctl on the shared home: one login covers
      # every Datum session.
      datumctlSrc = {
        x86_64-linux = {
          asset = "datumctl_Linux_x86_64.tar.gz";
          hash = "sha256-0JDKNycGkwnS9ohhxx33duU/XsmesHkVHhGN0QJVJdg=";
        };
        aarch64-linux = {
          asset = "datumctl_Linux_arm64.tar.gz";
          hash = "sha256-33Ca2Phcji6LtAF3yAJgqrjM/QsoeB602b+NOR0lMsw=";
        };
      }.${system};
      datumctl = pkgs.stdenv.mkDerivation {
        pname = "datumctl";
        version = "0.25.0";
        src = pkgs.fetchurl {
          url = "https://github.com/datum-cloud/datumctl/releases/download/v0.25.0/${datumctlSrc.asset}";
          inherit (datumctlSrc) hash;
        };
        sourceRoot = ".";
        installPhase = "install -Dm755 datumctl $out/bin/datumctl";
      };
      # The compute plugin for datumctl, for `yolo logs` on the jump box (it runs
      # `datumctl compute logs`). The same kind of release binary as datumctl: a
      # static Go executable, so no patchelf. datumctl blocks a plugin it didn't
      # install until it is trusted; jump's datum_login runs `datumctl plugin trust
      # compute` after logging in.
      datumctlComputeSrc = {
        x86_64-linux = {
          asset = "datumctl-compute_Linux_x86_64.tar.gz";
          hash = "sha256-oGtD66mUyngC51t7T/6d081Elz7Of8CniRXgfei0LEA=";
        };
        aarch64-linux = {
          asset = "datumctl-compute_Linux_arm64.tar.gz";
          hash = "sha256-kYeCxNBYkAkU2mWc8oC1ChyL1PwPYDHRH3BOVo94RL4=";
        };
      }.${system};
      datumctl-compute = pkgs.stdenv.mkDerivation {
        pname = "datumctl-compute";
        version = "0.16.3";
        src = pkgs.fetchurl {
          url = "https://github.com/datum-cloud/compute/releases/download/v0.16.3/${datumctlComputeSrc.asset}";
          inherit (datumctlComputeSrc) hash;
        };
        sourceRoot = ".";
        installPhase = "install -Dm755 datumctl-compute $out/bin/datumctl-compute";
      };
      # The env plugin for datumctl (`datumctl env`), for the Datum images: the
      # same kind of static release binary. mkRootfs trusts it for every session
      # through DATUMCTL_TRUSTED_PLUGINS in env.static, so it works without a
      # `datumctl plugin trust env` that would have to be redone on each bump.
      datumctlEnvSrc = {
        x86_64-linux = {
          asset = "datumctl-env_Linux_x86_64.tar.gz";
          hash = "sha256-6K/aFrao/rb3G6PHeD7vpavDcNjK7SzAjdvI/olozmU=";
        };
        aarch64-linux = {
          asset = "datumctl-env_Linux_arm64.tar.gz";
          hash = "sha256-SqLTQvmzKCdm5rcjwudVJvy7F3S3cnCrQjE7fUcP4TI=";
        };
      }.${system};
      datumctl-env = pkgs.stdenv.mkDerivation {
        pname = "datumctl-env";
        version = "1.0.0";
        src = pkgs.fetchurl {
          url = "https://github.com/datum-cloud/env/releases/download/v1.0.0/${datumctlEnvSrc.asset}";
          inherit (datumctlEnvSrc) hash;
        };
        sourceRoot = ".";
        installPhase = "install -Dm755 datumctl-env $out/bin/datumctl-env";
      };
      agents = llm-agents.packages.${system};
      # The same harnesses the dotfiles install (d/.config/home-manager/flake.nix),
      # from the same pinned llm-agents rev; opencode2 is also exposed as opencode.
      opencode = pkgs.symlinkJoin {
        name = "opencode";
        paths = [ agents.opencode2 ];
        postBuild = "ln -s ${agents.opencode2}/bin/opencode2 $out/bin/opencode";
      };
      # Image name -> harness package.
      harnesses = {
        claude = agents.claude-code;
        gemini = agents.gemini-cli;
        codex = agents.codex;
        inherit opencode;
        pi = agents.pi;
      };
      busybox = pkgs.pkgsStatic.busybox;
      # dumbpipe with nix/dumbpipe-keep-listening.patch: a failed incoming
      # connection no longer ends listen-tcp and listen-unix (and every tunnel
      # on them). Drop it once upstream has the same.
      dumbpipe = pkgs.dumbpipe.overrideAttrs (o: {
        patches = (o.patches or []) ++ [ ./nix/dumbpipe-keep-listening.patch ];
      });
      # The broker and tokenizer for the images, built without their check
      # phases: the broker's suite (integration tests included) runs in
      # broker/'s own `nix build`, and every image build would otherwise repeat
      # it. Dropping TOKENIZER_BIN/TOKENIZER_TEST_BIN also keeps the test
      # tokenizer out of the closure.
      yoloBroker = broker.packages.${system}.yolo-broker.overrideAttrs (_: {
        doCheck = false;
        TOKENIZER_BIN = "";
        TOKENIZER_TEST_BIN = "";
      });
      tokenizer = broker.packages.${system}.tokenizer.overrideAttrs (_: { doCheck = false; });
      # Every harness image: the login tools, and yolo-broker-proxy, which
      # init starts for a sandbox with a broker (yolo-broker rides along).
      # Keep this set (and its order) stable: the pinned Datum images in
      # image/images were built from exactly these store paths.
      # The on-demand installer for t3 and tailscale (setup-runtime): post-
      # deploy install, nothing of them ships in the image beyond this script.
      setupRuntime = pkgs.runCommand "setup-runtime" { } ''
        mkdir -p $out/bin
        cp ${./setup-runtime} $out/bin/setup-runtime
        chmod 0555 $out/bin/setup-runtime
      '';
      # The nix glibc and libstdc++/libgcc_s the t3 runtime links against.
      ccLib = pkgs.stdenv.cc.cc.lib;
      base = [ rtk yoloBroker dumbpipe datumctl datumctl-env ]
        ++ (with pkgs; [ bashInteractive zsh gitMinimal openssh iputils ripgrep curl jq nix dropbear juicefs rsync tmux ])
        ++ [ setupRuntime ];
      # The local podman backend never runs the datum-only tools (init only
      # uses dropbear/dumbpipe/juicefs/the broker in datum mode, only `ws`
      # uses rsync, and tmux is for the jump boxes), so the local base is
      # just the shared tools.
      sharedBase = [ rtk ]
        ++ (with pkgs; [ bashInteractive zsh gitMinimal openssh iputils ripgrep curl jq nix ])
        ++ [ setupRuntime ];
      # The jump box: no agent harness, nix, juicefs or rtk. It holds keys in one
      # persistent ssh-agent that `jump setup` starts; a client logs in without
      # forwarding its agent, and logins, tmux and held connections all use that
      # agent. It reads its Config over HTTPS through `yolo cfg`, and runs yolo
      # and datumctl to launch Datum sandboxes. ssh-keyscan comes with openssh;
      # su, mount, tar and gzip are busybox applets, linked into /bin by mkRootfs.
      # pigeons is the client for ssh to machines behind NAT with no public IP:
      # `jump register ... pigeons=ID` writes a ProxyCommand (`pigeons fly
      # --stdio ID`), the same shape as dumbpipe for tickets. The remote side
      # runs `pigeons roost`; yolo never runs the roost.
      # The jump image's helper (`jump setup`, `jump login`), in that image only.
      jumpScript = pkgs.runCommand "jump" { } ''
        mkdir -p $out/bin
        cp ${./jump} $out/bin/jump
        chmod 0555 $out/bin/jump
      '';
      # The jump image also runs the broker and its tokenizer (on 127.0.0.1:8080).
      jumpTools = [ yolo.packages.${system}.yolo datumctl datumctl-compute datumctl-env jumpScript yoloBroker tokenizer ]
        ++ [ dumbpipe pkgs.pigeons ]
        ++ (with pkgs; [ bashInteractive zsh gitMinimal openssh iputils curl jq dropbear tmux ])
        ++ [ setupRuntime ];

      # Only the locale the dotfiles' zshenv asks for (LC_ALL=en_US.UTF-8).
      locales = pkgs.glibcLocales.override { allLocales = false; locales = [ "en_US.UTF-8/UTF-8" ]; };
      # The dotfiles' zsh config (zshrc, zshenv, zprofile, zsh.d), when there
      # are dotfiles with one.
      hasZsh = builtins.all (f: builtins.pathExists "${dotfiles}/${f}") [ "zshrc" "zshenv" "zprofile" "zsh.d" ];
      dotfilesZsh = pkgs.runCommand "dotfiles-zsh" { } ''
        mkdir -p $out
        cp ${dotfiles}/zshrc ${dotfiles}/zshenv ${dotfiles}/zprofile $out/
        cp -r ${dotfiles}/zsh.d $out/zsh.d
      '';

      # nix in the sandbox: a root nix-daemon (started by init) that the login
      # user talks to, builds as root (the image has no build users), no build
      # sandbox, flakes on, and nixpkgs pinned to the rev the images are built
      # from, so `nix shell nixpkgs#tool` mostly hits cache.nixos.org and needs
      # no global registry lookup. Store paths go to RAM (/nix is on the root
      # overlay) and last for the session.
      nixConf = pkgs.writeText "nix.conf" ''
        experimental-features = nix-command flakes
        build-users-group =
        sandbox = false
        trusted-users = root @${user.name}
        flake-registry =
        substituters = https://cache.nixos.org
        trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
      '';
      nixRegistry = pkgs.writeText "registry.json" (builtins.toJSON {
        version = 2;
        flakes = [{
          from = { type = "indirect"; id = "nixpkgs"; };
          to = { type = "github"; owner = "nixos"; repo = "nixpkgs"; rev = nixpkgs.rev; };
        }];
      });

      # The dotfiles' d/bin scripts as a store path (the image symlinks these
      # into /bin, so they must exist inside it).
      dotfilesBinPkg = pkgs.runCommand "dotfiles-bin" { } ''
        mkdir -p $out/bin
        for f in ${dotfiles}/d/bin/*; do
          [ -x "$f" ] || continue
          b=$(basename "$f")
          install -m 755 "$f" $out/bin/$b
        done
      '';
      # `tools` is linked into /bin ahead of busybox applets of the same name;
      # `name` lands in /etc/agent/harness. The datum images and the local base
      # are this builder; the local harness layers are mkLayer below.
      # `dotfilesBin` adds the dotfiles' d/bin scripts (they need zsh, bash,
      # sh and perl); it stays off for datum.
      mkRootfs = { name, tools, dotfilesBin ? false }: let
        # ccLib rides along in the closure (no bin/ of its own); setup-runtime
        # points t3 at it via SETUP_RUNTIME_CC_LIB in /etc/agent/env.static.
        closure = pkgs.closureInfo { rootPaths = tools ++ [ pkgs.cacert locales ccLib ]; };
      in pkgs.runCommand "agent-rootfs-${name}" { } ''
        R=$out
        mkdir -p $R/bin $R/etc/ssl/certs $R/root $R/tmp $R/run $R/nix/store $R/etc/agent

        for p in $(cat ${closure}/store-paths); do cp -a $p $R/nix/store/; done
        for t in ${pkgs.lib.concatStringsSep " " (map toString tools)}; do
          for b in $t/bin/*; do
            case "$(basename $b)" in .*) continue;; esac
            ln -sf $b $R/bin/$(basename $b)
          done
        done
        cp ${busybox}/bin/busybox $R/bin/busybox
        for a in $(${busybox}/bin/busybox --list); do
          [ -e $R/bin/$a ] || [ -L $R/bin/$a ] || ln -s /bin/busybox $R/bin/$a
        done${pkgs.lib.optionalString dotfilesBin ''

        # The dotfiles' d/bin scripts (shell/perl/sh); the zsh config that
        # puts them on PATH on the laptop is in /etc/agent/zsh here too.
        # Their shebangs use /usr/bin/env, which doesn't exist here.
        mkdir -p $R/usr/bin
        ln -sf /bin/env $R/usr/bin/env
        for f in ${dotfilesBinPkg}/bin/*; do
          b=$(basename "$f")
          [ -e $R/bin/$b ] || [ -L $R/bin/$b ] || ln -sf "$f" $R/bin/$b
        done
        ''}
        cp ${./init.sh} $R/init
        cp ${./ws} $R/bin/ws
        cp ${./nix-zsh-env} $R/bin/nix-zsh-env   # for the dotfiles' zsh prompt
        cp ${./agent-providers} $R/bin/agent-providers
        ln -s agent-providers $R/bin/with-provider
        cp ${./providers} $R/etc/agent/providers
        # GitHub's published SSH host keys (gh api meta), so git over SSH needs no prompt.
        mkdir -p $R/etc/ssh
        cp ${./ssh_known_hosts} $R/etc/ssh/ssh_known_hosts
        echo ${name} > $R/etc/agent/harness
        # Store paths shipped in the image, for init to register with nix.
        cp ${closure}/registration $R/etc/agent/nix-registration
        mkdir -p $R/etc/nix $R/nix/var/nix
        cp ${nixConf} $R/etc/nix/nix.conf
        cp ${nixRegistry} $R/etc/nix/registry.json
        # Static parts of the login environment; init adds the session's.
        echo 'export LOCALE_ARCHIVE=${locales}/lib/locale/locale-archive' > $R/etc/agent/env.static
        # nix glibc and libstdc++/libgcc_s for setup-runtime's t3 install:
        # the t3 wrapper puts them on LD_LIBRARY_PATH.
        echo 'export SETUP_RUNTIME_LIBC=${pkgs.glibc}' >> $R/etc/agent/env.static
        echo 'export SETUP_RUNTIME_CC_LIB=${ccLib}' >> $R/etc/agent/env.static
        # The image's datumctl plugins are trusted by name (see datumctl-env).
        echo 'export DATUMCTL_TRUSTED_PLUGINS=env' >> $R/etc/agent/env.static
        # The t3 runtime is a prebuilt ELF expecting the FHS loader.
        mkdir -p $R/lib64
        ln -sf ${pkgs.glibc}/lib/ld-linux-x86-64.so.2 $R/lib64/ld-linux-x86-64.so.2
        ${pkgs.lib.optionalString hasZsh "cp -r ${dotfilesZsh} $R/etc/agent/zsh"}
        # Claude settings that seed a local (podman backend) home; see init.sh.
        cp -r ${./claude} $R/etc/agent/claude
        # zsh and bash login shells load the session environment (/etc/agent/env).
        echo '[ -r /etc/agent/env ] && . /etc/agent/env' > $R/etc/zshenv
        cp $R/etc/zshenv $R/etc/profile

        ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $R/etc/ssl/certs/ca-certificates.crt
        printf 'root:x:0:0:root:/root:/bin/bash\n${user.name}:x:${toString user.uid}:${toString user.uid}:${user.name}:/home/agent:/bin/zsh\n' > $R/etc/passwd
        printf 'root:x:0:\n${user.name}:x:${toString user.uid}:\n' > $R/etc/group
        printf '/bin/zsh\n/bin/bash\n/bin/sh\n' > $R/etc/shells
        echo ${user.name} > $R/etc/agent/user
        echo 'hosts: files dns' > $R/etc/nsswitch.conf

        chmod -R u+w $R
        chmod 0555 $R/bin/busybox $R/init $R/bin/ws $R/bin/agent-providers $R/bin/nix-zsh-env
        chmod 0700 $R/root
        chmod 1777 $R/tmp
      '';
      # Datum (the Dockerfile's default): one complete rootfs per harness,
      # exactly as before; the pinned digests stay valid. The local images are
      # a shared base (`local-base`) plus a small harness layer per harness
      # (`local-claude`, ...), built as FROM yolo-base:local by Dockerfile.local.
      # `local-base` is never run as a session.
      datumImages = builtins.mapAttrs (name: harness: mkRootfs { inherit name; tools = [ harness ] ++ base; }) harnesses;
      # The dotfiles' perl scripts need these modules; perl.withPackages
      # wraps perl with the PERL5LIB paths set so @INC finds them.
      localPerl = pkgs.perl.withPackages (p: with p; [ ModernPerl MathRandomSecure JSONXS ]);
      localBase = mkRootfs { name = "local-base"; tools = sharedBase ++ [
        localPerl
        dotfilesBinPkg
      ]; dotfilesBin = true; };
      mkLayer = name: harness: let
        harnessClosure = pkgs.closureInfo { rootPaths = [ harness ]; };
        baseClosure = pkgs.closureInfo { rootPaths = sharedBase ++ [ pkgs.cacert locales ]; };
      in pkgs.runCommand "agent-local-${name}" { } ''
        R=$out
        mkdir -p $R/nix/store $R/bin $R/etc/agent
        for p in $(comm -23 <(sort ${harnessClosure}/store-paths) <(sort ${baseClosure}/store-paths)); do
          cp -a $p $R/nix/store/
        done
        for b in ${harness}/bin/*; do
          case "$(basename $b)" in .*) continue;; esac
          ln -sf $b $R/bin/$(basename $b)
        done
        # nix load-db wants whole records (path, narHash, narSize, blank,
        # refCount, refs...), so dedup whole records by store path, not lines.
        cat ${baseClosure}/registration ${harnessClosure}/registration | awk '
          state == 0 && /^\/nix\/store\// { path = $0; rec = $0 "\n"; state = 1; next }
          state == 1 { rec = rec $0 "\n"; state = 2; next }
          state == 2 { rec = rec $0 "\n"; state = 3; next }
          state == 3 { rec = rec $0 "\n"; state = 4; next }
          state == 4 { rec = rec $0 "\n"; refs = $0 + 0; state = 5; seen = 0; if (refs == 0) { emit(); state = 0 } next }
          state == 5 { rec = rec $0 "\n"; seen++; if (seen >= refs) { emit(); state = 0 } next }
          function emit() { if (!(path in done)) { done[path] = 1; printf "%s", rec } }
        ' > $R/etc/agent/nix-registration
        echo ${name} > $R/etc/agent/harness
      '';
      localLayers = builtins.mapAttrs (name: harness: mkLayer name harness) harnesses;
      localImages = builtins.listToAttrs (map (n: { name = "local-${n}"; value = localLayers.${n}; }) (builtins.attrNames harnesses));
    in datumImages // { local-base = localBase; } // localImages
       // { jump = mkRootfs { name = "jump"; tools = jumpTools; }; };
  in {
    packages = nixpkgs.lib.genAttrs systems perSystem;
    # For `yolo sync-pins`: the locked dotfiles source.
    lib.dotfiles = "${dotfiles}";
  };
}
