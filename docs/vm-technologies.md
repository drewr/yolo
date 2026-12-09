# VM technologies for local sessions

Why this exists: yolo sessions run either in a local container (podman) or on
Datum Compute. We looked at what it would take to run a session inside a **local
microVM** instead — a stronger boundary for agent-generated code — and how the
options compare. Short version: podman locally plus datum's
unikernel/general-purpose classes remotely covers the need; nothing here is
worth building until one of the "when it makes sense" notes applies.

## The axes that matter

- **Boundary.** Shared host kernel (OCI container) vs separate guest kernel
  (microVM). Containers escape through the kernel; microVMs escape through the
  VMM.
- **Session semantics.** Persistent VM you can `exec` into, detach from and
  re-attach to, vs one-shot: the VM *is* the session process and dies when your
  terminal closes. yolo's model (`new`, `attach`, detach, `logs`, `rm`) needs
  the former.
- **Image input.** OCI image directly vs a bootable kernel+rootfs you must
  assemble vs a different image format (Incus, Tart).
- **Orchestration.** Nothing extra vs containerd + CRI vs a whole management
  stack.
- **Host platform.** Linux/KVM vs macOS (Hypervisor.framework / Apple
  Virtualization.framework).

## Chart

| Technology (nixpkgs) | Boundary | Session model | Image input | Platforms | Overhead | Fit for yolo |
| - | - | - | - | - | - | - |
| **podman** (the local backend) | shared kernel (rootless + userns) | persistent; `exec`/`logs`/`rm` | OCI | Linux any arch; macOS via podman machine (a Linux VM) | none beyond podman | current local backend |
| **krunvm 0.2.7** (`libkrun` 1.19.8) | separate kernel (libkrun VMM) | **one-shot**: foreground console only; no exec, no detach, no logs | OCI, via buildah (same store as podman) | Linux KVM x86_64/aarch64/riscv64; macOS arm64 via Hypervisor.framework (`brew tap slp/krun`; not packaged in nixpkgs for darwin) | one static-ish binary + KVM | full OS per boot, dies on exit; poor match |
| **Kata Containers 3.32.0** (`kata-runtime`; `kata-qemu` not in nixpkgs) | guest OS + container inside VM | persistent; full CRI lifecycle (`exec`, logs, detach) | OCI via containerd + runtime class | Linux (KVM); Windows/macOS hosts via Kata 3.x | containerd + shim + kata-agent + rootfs image | hosted multi-tenant agents on k8s; overkill on one box |
| **Firecracker 1.18.0** | microVM (KVM) | persistent if you put sshd inside; direct kernel boot | kernel+rootfs you assemble (nix rootfs isn't bootable) | Linux KVM x86_64/aarch64 | small static VMM, minimal devices | the shape of a "local datum" hardening; medium effort |
| **Cloud Hypervisor 55.0** | microVM (KVM) | same as Firecracker | kernel+rootfs; richer devices (virtio-fs/blk) | Linux KVM x86_64/aarch64 | one binary, more devices | same tier as Firecracker; more drivers to lean on |
| **QEMU/KVM 11.1.2** | full VM | persistent; most flexible (and TCG emulation without KVM) | kernel+rootfs; or any disk image | Linux everywhere | large, slow, most compatible | fallback for odd platforms; rarely the right fit |
| **Incus 7.7.0** (LXD fork) | VM (qemu/kvm) or container | persistent; `incus exec`, logs, exec | Incus VM images — **not** OCI | Linux | a whole daemon + client + storage | separate image pipeline; wrong image format for yolo |
| **Tart 2.42.0** | VM (Apple Virtualization.framework) | persistent | Tart images (OCI-registry layout) | macOS arm64 only | macOS-only VMs | viable macOS local VM; separate ecosystem, unneeded on Linux |
| **datum unikernel / general-purpose** | VM on Datum infra | persistent; SSH over iroh | the pinned Datum images | Datum (remote) | none locally | the remote answer; general-purpose = standard Linux container with the FUSE capabilities, unikernel = RAM-only |

## Per-technology notes

- **krunvm.** Boots the OCI image *as* the guest rootfs over virtio-fs — your
  image is the whole OS (no separate guest layer, no agent). CLI: `krunvm
  create/start/changevm/delete/list/config`; `start` attaches stdio to the
  virtio-console and the VM is the session process. No `exec`, no detach, no
  logs, no readiness probe. Networking is TSI (transparent socket
  impersonation) — outbound TCP without tap devices; host mounts are
  virtio-fs, which cannot relay AF_UNIX sockets (SSH agent relay doesn't
  work; key injection like the macOS podman path would be needed). It does
  give a genuinely full OS userland (nix, zsh, git) per boot, but each attach
  is a fresh boot and the VM dies on shell exit — the agent can't keep
  running detached, which defeats the main loop of a yolo session. Useful
  only as an ephemeral "run this in a fresh VM" runner.
- **Kata.** The "container with a VM wall" made for orchestrators: CRI plugin
  → shim → guest agent → your container, inside a tuned guest kernel. You keep
  OCI builds, registry pulls, `exec`, logs, detach, GPU assignment, and the
  TDX/SEV-SNP path to confidential computing. The price is the substrate:
  containerd, a runtime class, shim binaries, a guest kernel/rootfs per pod.
  It makes sense for a hosted multi-tenant agent service on Kubernetes —
  untrusted code per customer with VM isolation and k8s-native ops. It makes
  no sense on one box (use podman or krunvm), and Datum doesn't need it (Datum
  is its own control plane).
- **Firecracker / Cloud Hypervisor.** Same class: strip everything a VM
  doesn't need, boot in ~100 ms with direct kernel boot. Either would be the
  tool for a **local datum-general-purpose equivalent**: assemble
  kernel+initrd+rootfs from the nix rootfs (the tools to do this already
  exist — `image/flake.nix` builds the rootfs; what's missing is the
  kernel/initrd packaging and a VM launcher), run dropbear/sshd inside,
  attach over a TSI or mapped port. That is real work, and it duplicates what
  the datum general-purpose class already provides remotely — which is why
  it's not being built.
- **QEMU** is the everything VM. Use it only when you need TCG emulation or
  exotic devices.
- **Incus.** A capable VM manager whose image format is Incus's own; adopting
  it means abandoning the OCI image pipeline for yolo sessions. `incus exec`
  gives the persistent model, but the image duplication is a poor trade.
- **Tart.** The macOS arm64 answer to local VMs (Linux or macOS guests). On
  Linux hosts it's irrelevant; note it exists for the Apple-silicon case,
  where `podman machine` already gives VM-backed isolation anyway.
- **datum unikernel vs general-purpose.** unikernel (default): image runs
  entirely in RAM, minimal devices. general-purpose: a standard Linux
  container with the extra capabilities the shared home's FUSE mount needs,
  store on disk, 2 GiB cap on `d1-standard-2`. Both attach via SSH over iroh
  with a pinned host key.

## When each makes sense

- **Today (chosen):** podman locally, datum remotely. OCI everywhere, no VM
  boundary locally (shared host kernel), VM boundary remotely.
- **krunvm** if you want an ephemeral per-task VM locally and don't need
  detach/reattach — a runner, not a session.
- **Kata** if yolo ever becomes a hosted, multi-tenant agent platform on
  Kubernetes.
- **Firecracker or Cloud Hypervisor** if you want datum-general-purpose
  semantics locally — the honest implementation is a VM image assembly +
  sshd inside, not krunvm.
- **Tart** for the macOS-only local-VM case.
- Nothing else justifies its cost here.
