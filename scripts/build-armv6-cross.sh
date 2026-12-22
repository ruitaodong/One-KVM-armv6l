#!/usr/bin/env bash
# Cross-compile One-KVM for ARMv6 (Raspberry Pi Zero / Zero W / Pi 1,
# Raspberry Pi OS 13 "trixie") on an x86_64 Linux host. No QEMU.
#
# The build environment is build/cross/Dockerfile.x86-armv6: clang/lld and
# Rust's arm-unknown-linux-gnueabihf target, with a sysroot copied from the
# ARMv6 dev image (FFmpeg, libjpeg-turbo, libyuv and Raspbian's libraries,
# all ARMv6). That image is pulled, not run. scripts/build-armv6.sh is the
# native alternative on arm64 hosts; both produce the same kind of .deb.
#
# Usage: scripts/build-armv6-cross.sh [build|image|shell]
#   build  (default) build the image if needed, compile, package the .deb
#   image  only build/update the cross-build image
#   shell  interactive shell in the build container, repo mounted at /src
#
#   DEV_IMAGE=ref   ARMv6 dev image to take the sysroot from
#                   (default ghcr.io/ruitaodong/one-kvm-armv6-dev:latest;
#                   run `docker login ghcr.io` first if the package is private)
#   JOBS=N          limit parallel compile jobs
#   CACHE=dir       Cargo downloads + build cache (default ~/.cache/onekvm-armv6-cross)
#   OUT_DIR=dir     where the .deb goes (default ./dist)
#   RELEASE=name    release in the .deb name (default: git describe, e.g. v1.14)
#   IMAGE=name:tag  cross-build image name (default onekvm-armv6-cross:latest)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
MODE=${1:-build}

DEV_IMAGE=${DEV_IMAGE:-ghcr.io/ruitaodong/one-kvm-armv6-dev:latest}
IMAGE=${IMAGE:-onekvm-armv6-cross:latest}
T=arm-unknown-linux-gnueabihf
OUT_DIR=${OUT_DIR:-$ROOT/dist}
CACHE=${CACHE:-$HOME/.cache/onekvm-armv6-cross}
OWNER="$(id -u):$(id -g)"
# Release name in the .deb file name (one-kvm_<version>_armv6-<release>.deb):
# the git tag (v1.14), or tag-commits-gHASH between tags
RELEASE=${RELEASE:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}
RELEASE=$(printf '%s' "$RELEASE" | tr -c 'A-Za-z0-9_.+~-' '-')
mkdir -p "$OUT_DIR" "$CACHE/registry" "$CACHE/git" "$CACHE/target"
step() { printf '\n==> %s\n' "$*"; }

toolchain_image() {
    step "Building cross-build environment $IMAGE (sysroot from $DEV_IMAGE)"
    docker build --platform linux/amd64 -f build/cross/Dockerfile.x86-armv6 \
        --build-arg DEV_IMAGE="$DEV_IMAGE" -t "$IMAGE" build/cross
}

# Frontend (embedded into the binary from web/dist)
web() {
    step "Building web frontend"
    docker run --rm -v "$ROOT/web":/web -w /web node:24-slim sh -euc "
        npm ci --no-audit --no-fund && npm run build
        chown -R $OWNER /web/dist /web/node_modules"
}

in_container() {
    docker run --rm --platform linux/amd64 "$@" \
        -v "$ROOT":/src \
        -v "$CACHE/target":/src/target \
        -v "$CACHE/registry":/root/.cargo/registry \
        -v "$CACHE/git":/root/.cargo/git \
        -v "$OUT_DIR":/out \
        -e OWNER="$OWNER" -e RELEASE="$RELEASE" ${JOBS:+-e CARGO_BUILD_JOBS="$JOBS"} \
        "$IMAGE" bash -euo pipefail -c "$CMD"
}
FIX_OWNER='chown -R "$OWNER" /out /src/target /root/.cargo/registry /root/.cargo/git 2>/dev/null || true'

case "$MODE" in
image)
    toolchain_image
    docker image ls "${IMAGE%%:*}"
    ;;
shell)
    toolchain_image
    [ -f web/dist/index.html ] || web
    step "Shell in $IMAGE (repo at /src). Build with: cargo build --release --features h264-only"
    CMD="bash || true; $FIX_OWNER" in_container -it
    ;;
build)
    toolchain_image
    web
    step "Cross-compiling and packaging"
    CMD='
        cargo build --release --features h264-only    # target: CARGO_BUILD_TARGET
        BIN=target/'"$T"'/release/one-kvm
        file "$BIN"
        readelf -A "$BIN" | grep -E "Tag_CPU_arch:|Tag_FP_arch:"

        # Depends: the Raspbian packages providing the linked libraries,
        # looked up in the sysroot dpkg database
        echo "Linked shared libraries:"; readelf -d "$BIN" | grep NEEDED
        DEPENDS=
        for lib in $(readelf -d "$BIN" | sed -n "s/.*Shared library: \[\(.*\)\]/\1/p"); do
            pkg=
            for p in /usr/lib/arm-linux-gnueabihf/$lib /lib/arm-linux-gnueabihf/$lib /usr/lib/$lib /lib/$lib; do
                pkg=$(dpkg-query --admindir=/sysroot/var/lib/dpkg -S "$p" 2>/dev/null \
                      | grep -v "^diversion" | head -n1 | cut -d: -f1) && [ -n "$pkg" ] && break
            done
            [ -n "$pkg" ] || { echo "no package provides $lib" >&2; exit 1; }
            case ", $DEPENDS, " in *", $pkg, "*) ;; *) DEPENDS="${DEPENDS:+$DEPENDS, }$pkg" ;; esac
        done
        echo "Depends: $DEPENDS"

        # TC358743 EDIDs, loaded by one-kvm.service; v4l-utils provides v4l2-ctl
        OV=$(mktemp -d)
        for f in etc/tc358743-edid-*.hex; do
            install -D -m 644 "$f" "$OV/etc/one-kvm/${f##*/}"
        done

        OUTPUT_DIR=/out DEPENDS="$DEPENDS, v4l-utils" DEB_NAME_ARCH=armv6 DEB_NAME_SUFFIX="-$RELEASE" PKG_OVERLAY="$OV" \
            bash build/package-deb.sh '"$T"'
        cp "$BIN" /out/one-kvm-armv6
        '"$FIX_OWNER" in_container
    step "Done"
    ls -la "$OUT_DIR"
    ;;
*)
    echo "usage: $0 [build|image|shell]" >&2; exit 1 ;;
esac
