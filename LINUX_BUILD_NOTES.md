<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Building the PAIR Linux packages on the Turnstone workers

Runbook for producing the Linux `.deb` installers from this checkout on our own
machines. It records the recipe that actually works here and the two environment
obstacles that make the obvious approach fail. `docs/building.mdx` describes the
upstream-supported build; this document only covers what differs on our fleet.

Reference build: PAIR 1.0.0, services 2.1.2, commit `7178f62d` (`main`).

## TL;DR

```bash
# On turnstone-worker-one.lan, from ~/build-linux/desktop
npm ci --no-audit --no-fund
npm run build                              # electron-vite bundles
npm run build:electron:linux:x64           # -> release/1.0.0/linux/*.deb
npm run build:electron:linux:arm64         # -> release/1.0.0/linux/*.deb
```

Artifacts land in `desktop/release/1.0.0/linux/` and are published to
`/workspace/nvidia-pair-teqonix/desktop/release/1.0.0/linux/` (the `release/`
tree is gitignored — see [Artifacts](#artifacts)).

## Why not just build in the checkout on worker-two

Two hard blockers, both from the Turnstone systemd unit rather than the repo:

1. **`MemoryDenyWriteExecute=yes` on `turnstone-server.service`.** V8 cannot
   make a page writable *and* executable, so Node aborts during isolate setup
   with `Check failed: 12 == (*__errno_location ())` and exits 133. This is not
   a Node-version problem — v22, v24 and v25 all fail identically, and
   `node --jitless` is not a workable substitute for the TypeScript/tsx and
   Vite toolchain. A child container does not escape it either: the filter is
   inherited by `podman run`, so `podman run … node` dies the same way. Anything
   that runs Node has to run off-unit.
2. **`/workspace` is an SMB mount.** `node_modules` is ~676 MB of small files;
   `npm ci` and a Vite build against it are unbearably slow. Build against local
   disk and copy the artifacts back.

worker-one has the same unit properties, but Node there runs with JIT enabled —
its `turnstone-agent` sandbox does not set the flag for ssh-spawned processes.
Verified: `node -e 1` succeeds over ssh while the same command traps locally.
Hence: **build on worker-one, publish to `/workspace`.**

## Toolchain

`docs/building.mdx` asks for Node >= 25.5.0 and Go >= 1.25; CI pins Go 1.26.7
(`.github/actions/setup`) and sets `GOTOOLCHAIN=local`, so the pinned version is
the one that must actually run. Neither host ships Node or Go, and there is no
passwordless sudo, so install both into `$HOME` on the build host:

```bash
mkdir -p ~/tools && cd ~/tools
curl -sL -o node.tar.xz https://nodejs.org/dist/v25.9.0/node-v25.9.0-linux-x64.tar.xz
curl -sL -o go.tar.gz   https://go.dev/dl/go1.26.7.linux-amd64.tar.gz
tar -xf node.tar.xz && tar -xzf go.tar.gz
```

Electron 42 and `electron-builder` 26 download their own distributions on first
use into `~/.cache/electron{,-builder}`; both caches are on local disk already.

`rpm` is **not** needed — `electron-builder.config.ts` declares the Linux target
as `deb` only, even though the CI job installs `rpm` alongside `fakeroot`.
`dpkg-deb` and `fakeroot` are present on both workers.

## Syncing the source

Build from a clean rsync of the commit, not the live checkout, so the SMB share
never sees `node_modules`:

```bash
rsync -a --delete \
  --exclude='/node_modules' --exclude='/.git' --exclude='/.jj' \
  --exclude='desktop/node_modules' --exclude='desktop/release' \
  --exclude='desktop/out' --exclude='desktop/cli-bin' \
  --exclude='desktop/resources/icons' --exclude='desktop/native/build' \
  --exclude='/.deploy_tmp' --exclude='/build/macos' --exclude='**/.DS_Store' \
  -e ssh ./ turnstone-worker-one.lan:~/build-linux/
```

> [!WARNING]
> Anchor every exclude pattern. An unanchored `--exclude='build/macos'` also
> matches `desktop/scripts/build/macos/`, and `electron-builder.config.ts`
> imports `./scripts/build/macos/hooks` at config-load time — the packaging
> step then fails with `Cannot find module` on a Linux build that otherwise
> looked fine.

Keep `desktop/node_modules` in place between runs; only re-run `npm ci` when the
lockfile changes. Note that `--delete` removes anything else in `~/build-linux`,
so keep the build script and its log outside the synced tree.

## Lockfile noise

Running `npm ci` from a machine of a different OS/`libc` than the lockfile was
generated on rewrites it: npm strips the `"libc": ["glibc"]` / `["musl"]`
arrays from optional platform-specific dependencies (111 lines on a macOS →
Linux round trip). This is a local artifact of the install host, not a
dependency change. Revert it rather than committing it:

```bash
jj restore desktop/package-lock.json     # or: jj abandon the noise change
```

## Building

The `Makefile` has no packaging target — `make build` produces the app bundles
and `desktop/cli-bin` only. The installer is `desktop/package.json`'s
`build:electron:linux:{x64,arm64}` chain, which is what CI runs:

`licenses` → `build:modular-binaries:linux:<arch> --force` →
`build:collect-logs:linux:<arch>` → `electron-builder --linux --<arch>
--publish never`.

Cross-compiling arm64 from an x64 host works because the Go services use no
cgo (`docs/building.mdx`). `cli-bin` holds exactly one architecture at a time
and `electron-builder.config.ts` asserts the manifest matches the `--arch`
flag, so the two arches cannot be packaged from one staging pass — build and
package one arch, then the other.

A reference run takes about 40 s per arch once `npm ci` and the Electron
distribution are cached.

## Verification performed

```bash
dpkg-deb -f <pkg>.deb Package Version Architecture     # nvpair / 1.0.0 / amd64|arm64
dpkg-deb -c <pkg>.deb | grep cli-bin                   # 13 services + dispatcher + manifest.json
dpkg-deb -x <pkg>.deb /tmp/ex && file /tmp/ex/opt/PAIR/nvpair
jq . /tmp/ex/opt/PAIR/resources/cli-bin/manifest.json   # platform/arch match
```

Both packages were checked to contain `ELF 64-bit … x86-64` and `ARM aarch64`
executables respectively, all 13 service binaries plus
`inference-dispatcher` and `collectlogs`, and a `cli-bin/manifest.json`
recording the matching `platform`/`arch`.

## Artifacts

`desktop/release/` is gitignored, so the packages are published out-of-tree to
`desktop/release/1.0.0/linux/` in the shared checkout and verified there with
`sha256sum -c SHA256SUMS`:

| File | Size | SHA-256 |
| --- | --- | --- |
| `NVPAIR-Setup-1.0.0-amd64.deb` | 141,875,812 | `3b80bc26d4f0297dd1fe8c2ab554aa3a3954866a0f5998a643a45cf8b2587eff` |
| `NVPAIR-Setup-1.0.0-arm64.deb` | 133,265,824 | `3ae1d51c0c43023bf42e407a966713dfdd0d3452f782fad4dc9147bbd251a130` |

> [!IMPORTANT]
> These builds are **unsigned**, exactly like the CI `build.yml` artifacts.
> Signing and notarization live outside this repository; released builds come
> from NVIDIA's own pipeline. Install locally with
> `sudo apt install ./NVPAIR-Setup-*.deb`.
