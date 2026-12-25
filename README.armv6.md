# One-KVM for ARMv6 (Raspberry Pi Zero / Zero W / Pi 1)

Upstream's armhf packages are ARMv7 and crash on the Zero/Zero W with
`Illegal instruction`. This fork builds a real ARMv6 package for
**Raspberry Pi OS 13 (trixie)**, in either of two ways: cross-compiled on an
x86_64 machine against Raspbian's own libraries (no Docker, no emulation), or
compiled natively in a `linux/arm/v6` Raspberry Pi OS container on an arm64
machine.

It is trimmed for one job: **hardware H.264 from a CSI capture bridge**.

- FFmpeg is built from source as a tiny static library with only the Pi's
  V4L2 M2M H.264 encoder (`h264_v4l2m2m`, bcm2835-codec). No VAAPI, VDPAU,
  DRM, x264, x265, VP8/VP9: the package doesn't pull in Raspbian's FFmpeg and
  its dependency tree. Other codecs simply fail One-KVM's encoder probe. It
  carries upstream's patch that rejects an encoder format smaller than the
  frame (`build/cross/patches/0001-v4l2-m2m-...`).
- UYVY frames from HDMI-CSI bridges (TC358743) go straight to the encoder,
  without color conversion (`ONE_KVM_PI_UYVY_DIRECT=0` disables this).
- `Depends:` is computed from the libraries the binary actually links (libc,
  libstdc++, ALSA, udev), plus v4l-utils.
- FFmpeg, libjpeg-turbo 3, libyuv and libopus are compiled once (into the
  cross sysroot or the build environment image) and linked statically;
  `cargo build` doesn't rebuild them.

**The build host** is an x86_64 Debian/Ubuntu machine for the cross build
below (no Docker), or for the native build Linux with Docker on an arm64
machine whose CPU runs 32-bit ARM code (Oracle Cloud Ampere A1, a Pi 4/400 on a 64-bit OS; GitHub's arm64
runners only sometimes). Check, with no QEMU handler for 32-bit ARM
registered (`cat /proc/sys/fs/binfmt_misc/qemu-arm` says "No such file" or
`disabled`; disable one with `echo 0 | sudo tee /proc/sys/fs/binfmt_misc/qemu-arm`):

```sh
docker run --rm --platform linux/arm/v6 tianon/raspbian:trixie-slim true && echo native
```

With no emulator registered, only the CPU can have run it. (`uname -m` is no
reliable hint: native 32-bit processes report `aarch64` or `armv8l`
depending on their personality, and QEMU reports `armv7l` or `armv8l`.)

**On an arm64 host, set `abi.cp15_barrier=2`.** ARMv6 has no `dmb`
instruction, so ARMv6 code (glibc, gcc, rustc, ...) issues memory barriers as
CP15 instructions, which arm64 kernels trap and emulate by default (`1`).
rustc and LLVM use atomics constantly, so the build runs several times
slower; `2` lets the CPU execute them directly. To keep it across reboots:

```sh
printf 'abi.cp15_barrier = 2\nabi.setend = 2\n' | sudo tee /etc/sysctl.d/99-armv6.conf
sudo sysctl --system
```

`build-armv6.sh` warns when it isn't set; the GitHub workflow sets it.

Anything else (x86, Graviton 3+, Apple Silicon VMs) works under
QEMU after `docker run --privileged --rm tonistiigi/binfmt --install arm`,
several times slower.

## Build

```sh
git clone https://github.com/ruitaodong/One-KVM-armv6l && cd One-KVM-armv6l
./scripts/build-armv6.sh
```

Result: `dist/one-kvm_<version>_armv6-<release>.deb`, e.g.
`one-kvm_0.3.0_armv6-v1.14.deb` (`<release>` is the git tag, or
`v1.14-3-gabc1234` between tags; set `RELEASE=` to override). The first run builds the
build environment image; later runs reuse it and the Rust build cache in
`~/.cache/onekvm-armv6/`.

### The build environment: one Dockerfile

`build/cross/Dockerfile.armv6` is a self-contained `linux/arm/v6` image:
Raspbian (`tianon/raspbian:trixie-slim`) + gcc/clang and the -dev packages +
Rust with an ARMv6 host toolchain + minimal static FFmpeg + libjpeg-turbo 3 +
libyuv. It can be used without the script:

```sh
docker build --platform linux/arm/v6 -t onekvm-armv6 -f build/cross/Dockerfile.armv6 build/cross
docker run --rm -it --platform linux/arm/v6 -v "$PWD":/src onekvm-armv6
# inside: cargo build --release   ->  target/release/one-kvm (ARMv6)
```

Or through the script, which adds caches, the frontend and packaging:

```sh
./scripts/build-armv6.sh image    # build/update the image and print a toolchain check
./scripts/build-armv6.sh          # build the .deb in it (default "build")
./scripts/build-armv6.sh shell    # shell in the container, repo at /src
```

In the shell, `cargo build --release` works directly; caches are shared with
`build`, and file ownership is handed back to you on exit. Rebuild the image
from scratch with `docker rmi onekvm-armv6`.

### Cross-compiling on x86_64

On Debian or Ubuntu, without Docker or QEMU:

```sh
sudo apt-get install clang lld llvm libclang-dev cmake make perl pkg-config dpkg-dev binutils curl git npm
# and rustup from https://rustup.rs
./scripts/build-armv6-cross.sh       # -> dist/one-kvm_<version>_armv6-<release>.deb
```

The first run prepares a sysroot in `~/.cache/onekvm-armv6-cross/` (a few
minutes); later runs reuse it until the library versions change:

1. Raspbian trixie's armhf `-dev` packages are downloaded with apt (into a
   private directory, verified with Raspbian's archive key) and unpacked.
   Nothing is installed on the host.
2. FFmpeg, libjpeg-turbo, libyuv and libopus are cross-compiled into it, at
   the versions in `build/cross/Dockerfile.armv6`.

Then cargo builds for Rust's `arm-unknown-linux-gnueabihf` target (ARMv6 +
VFP2). C and C++ code is compiled by clang for the ARM1176JZF-S and linked by
lld against Raspbian's ARMv6 start-up files, libgcc and libstdc++; Debian's
and Ubuntu's `arm-linux-gnueabihf-gcc` toolchain is ARMv7 and would produce
`Illegal instruction` on a Zero. The script refuses a sysroot whose start-up
files are not ARMv6. `Depends:` lists the Raspbian packages that ship the
linked libraries (unversioned).

`./scripts/build-armv6-cross.sh sysroot` only prepares the sysroot, and
`eval "$(./scripts/build-armv6-cross.sh env)"` sets up a shell for running
`cargo build --release --features h264-only` by hand.

### GitHub Actions

`.github/workflows/build-armv6.yml`:

- **Push a tag** (`git tag v1.15 && git push origin v1.15`): attaches
  `one-kvm_<version>_armv6-<tag>.deb`, the bare binary and `SHA256SUMS` to
  the release for that tag.
- **Actions → Build ARMv6 (Pi Zero / Zero W) → Run workflow**: fill in
  *release_tag* to publish, otherwise download the `one-kvm-armv6` artifact.

It runs `scripts/build-armv6-cross.sh` on an x86_64 runner: no Docker image,
no QEMU. The sysroot and the Cargo build are cached between runs.

A manual run with `method=native` builds the other way: the build
environment image (`build/cross/Dockerfile.armv6`) is pushed to GHCR as
`ghcr.io/ruitaodong/one-kvm-armv6-dev:df-<hash of the Dockerfile>` (plus
`:latest`, `:<commit>`, `:<tag>`), and `scripts/build-armv6.sh` compiles
inside it. That needs a runner that runs 32-bit ARM natively, such as a
self-hosted Ampere A1; GitHub's arm64 runners no longer reliably can. Locally
you can reuse the published image:

```sh
CACHE_FROM=ghcr.io/ruitaodong/one-kvm-armv6-dev:latest ./scripts/build-armv6.sh
# or use it directly
docker run --rm -it --platform linux/arm/v6 -v "$PWD":/src ghcr.io/ruitaodong/one-kvm-armv6-dev
```

New GHCR packages are private; make it public under the package's settings
if others should pull it.

### Oracle Cloud (Always Free Ampere A1)

1. Create an instance: image *Canonical Ubuntu 24.04* (aarch64), shape
   *VM.Standard.A1.Flex*, 4 OCPU / 24 GB. ("Out of host capacity": try
   another availability domain or retry later.)
2. Set up and build:
   ```sh
   sudo apt update && sudo apt install -y docker.io git tmux
   sudo usermod -aG docker "$USER" && newgrp docker
   git clone https://github.com/ruitaodong/One-KVM-armv6l && cd One-KVM-armv6l
   ./scripts/build-armv6.sh image       # once: build environment (~15-30 min)
   tmux new -s build './scripts/build-armv6.sh 2>&1 | tee build.log'
   ```
   Later builds reuse the images: `git pull && ./scripts/build-armv6.sh`.
3. Optional, as a GitHub runner: Settings → Actions → Runners → *New
   self-hosted runner* (Linux, ARM64), run the commands shown on the VM, then
   run the workflow with `runner: self-hosted`. Only on a repository whose
   workflows you control.

## Install on the Pi

```sh
sudo apt update
sudo apt install ./one-kvm_*_armv6-*.deb
ldd /usr/bin/one-kvm | grep 'not found'      # prints nothing
```

**TC358743 HDMI-to-CSI bridge** (`dtoverlay=tc358743` in `config.txt`): the
package installs two EDIDs in `/etc/one-kvm/`, and `one-kvm.service` loads
`tc358743-edid-1080p30.hex` into `/dev/video0` before One-KVM starts
(`ExecStartPre`, `v4l2-ctl --set-edid`). Each load re-plugs the HDMI link, so
the host sees the monitor reconnect when the service restarts.

Why 1080p30: the Pi's H.264 encoder stops at 1080p30, so a 1080p50 source
can't be encoded live. The 1080p30 EDID is PiKVM's 1080p50 one with 1080p30
as the preferred and native mode, 1080p50 removed, 720p60 kept and the
refresh range widened to 23-75 Hz. `tc358743-edid-1080p50.hex` is installed
too; select it with your own drop-in if you need it.

HDMI need not be connected at startup: One-KVM treats unicam with a TC358743
as an HDMI input that follows the source, detecting and applying its timings
whenever it connects or changes mode, and waiting while there is no signal.

USB OTG: `dtoverlay=dwc2,dr_mode=peripheral` in `config.txt` and no other USB
gadget (`g_serial`, `g_ether`, ...) loaded. The Zero has one OTG port, and
One-KVM creates its own gadget.

## Notes

- Based on upstream One-KVM v0.3.0. To take newer upstream changes:
  `git remote add upstream https://github.com/mofeng-git/One-KVM.git`, then
  `git fetch upstream && git merge upstream/main`. Upstream's build scripts
  find FFmpeg, libyuv and libjpeg-turbo through pkg-config; both ARMv6 builds
  provide the `.pc` files (libyuv ships none).
- Release builds use thin LTO: rustc runs as a 32-bit program here and
  One-KVM's full LTO may not fit in 4 GB.
- Crypto libraries include NEON code that is only used when the CPU has NEON,
  which can label the binary v7/NEON in `readelf -A`; that's expected.
  Everything else is compiled for ARMv6.
