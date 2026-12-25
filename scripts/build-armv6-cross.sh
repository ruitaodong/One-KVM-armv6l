#!/usr/bin/env bash
# Cross-compile One-KVM for ARMv6 (Raspberry Pi Zero / Zero W / Pi 1,
# Raspberry Pi OS 13 "trixie") on an x86_64 Debian/Ubuntu host.
# No Docker, no QEMU: nothing built here is ever executed.
#
#   1. Sysroot: Raspbian's armhf -dev packages, downloaded with apt into a
#      private directory and unpacked (not installed).
#   2. clang + lld wrappers for the Pi Zero's CPU, linking against Raspbian's
#      ARMv6 start-up files, libgcc and libstdc++ (Debian/Ubuntu's
#      arm-linux-gnueabihf-gcc and its runtime are ARMv7).
#   3. FFmpeg (h264_v4l2m2m only), libjpeg-turbo, libyuv and libopus,
#      cross-compiled as static libraries into the sysroot, at the versions
#      in build/cross/Dockerfile.armv6.
#   4. cargo build for arm-unknown-linux-gnueabihf, then the .deb.
# Steps 1-3 are kept in $CACHE and redone only when their inputs change.
# scripts/build-armv6.sh is the native alternative for arm64 hosts.
#
# Needs: clang lld llvm libclang-dev cmake make perl pkg-config dpkg-dev
#        binutils curl git npm, and rustup (https://rustup.rs)
#
# Usage: scripts/build-armv6-cross.sh [build|sysroot|env]
#   build    (default) prepare the sysroot if needed, compile, package the .deb
#   sysroot  only prepare the sysroot and compilers
#   env      print the environment for running cargo by hand:
#            eval "$(scripts/build-armv6-cross.sh env)"
#            cargo build --release --features h264-only
#
#   CACHE=dir       sysroot and compilers (default ~/.cache/onekvm-armv6-cross)
#   OUT_DIR=dir     where the .deb goes (default ./dist)
#   RELEASE=name    release in the .deb name (default: git describe, e.g. v1.14)
#   JOBS=N          limit parallel compile jobs
#   CARGO_ARGS=...  extra arguments for cargo build
#   SYSROOT_APT_SOURCE='deb [...] url suite components'
#                   take the sysroot packages from another armhf archive.
#                   Only Raspbian's are ARMv6: anything else is for testing.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
MODE=${1:-build}

T=arm-unknown-linux-gnueabihf
TU=arm_unknown_linux_gnueabihf
WORK=${CACHE:-$HOME/.cache/onekvm-armv6-cross}
S=$WORK/sysroot
BIN_DIR=$WORK/bin
OUT_DIR=${OUT_DIR:-$ROOT/dist}
NPROC=${JOBS:-$(nproc)}
step() { printf '\n==> %s\n' "$*" >&2; }
die() { echo "error: $*" >&2; exit 1; }

# Library versions: the same ARG lines the native build environment uses
ver() { sed -n "s/^ARG $1=//p" build/cross/Dockerfile.armv6; }
FFMPEG_VERSION=$(ver FFMPEG_VERSION)
LIBJPEG_TURBO_VERSION=$(ver LIBJPEG_TURBO_VERSION)
LIBYUV_REV=$(ver LIBYUV_REV)
OPUS_VERSION=$(ver OPUS_VERSION)

RASPBIAN_KEY_URL=https://archive.raspbian.org/raspbian.public.key
if [ -n "${SYSROOT_APT_SOURCE:-}" ]; then
    APT_SOURCE=$SYSROOT_APT_SOURCE
    CUSTOM_SYSROOT=1
else
    APT_SOURCE="deb [arch=armhf signed-by=$WORK/apt/raspbian.asc] http://raspbian.raspberrypi.com/raspbian trixie main"
    CUSTOM_SYSROOT=
fi
# Everything the sysroot is made from; a change rebuilds it
FFMPEG_PATCH=build/cross/patches/0001-v4l2-m2m-reject-undersized-encoder-format.patch
STAMP="2|$S|$APT_SOURCE|$FFMPEG_VERSION|$(cksum < $FFMPEG_PATCH)|$LIBJPEG_TURBO_VERSION|$LIBYUV_REV|$OPUS_VERSION"

need() {
    local missing=() c
    for c in "$@"; do command -v "$c" >/dev/null || missing+=("$c"); done
    [ ${#missing[@]} -eq 0 ] || die "missing: ${missing[*]}
  sudo apt-get install clang lld llvm libclang-dev cmake make perl pkg-config dpkg-dev binutils curl git npm
  and rustup from https://rustup.rs"
}

# ---------------------------------------------------------------- sysroot --
fetch_packages() {
    local a=$WORK/apt gccv opts
    mkdir -p "$a/lists/partial" "$a/archives/partial" "$a/parts"
    : > "$a/status"
    if [ -z "$CUSTOM_SYSROOT" ]; then
        curl -fsSL "$RASPBIAN_KEY_URL" -o "$a/raspbian.asc" \
            || die "could not download the Raspbian archive key from $RASPBIAN_KEY_URL"
    fi
    echo "$APT_SOURCE" > "$a/sources.list"
    opts=(-o "Dir::Etc::sourcelist=$a/sources.list" -o "Dir::Etc::sourceparts=$a/parts"
          -o "Dir::State::lists=$a/lists" -o "Dir::State::status=$a/status"
          -o "Dir::Cache=$a" -o "Dir::Cache::archives=$a/archives"
          -o APT::Architecture=armhf -o APT::Architectures=armhf
          -o APT::Install-Recommends=false -o Debug::NoLocking=1 -o APT::Sandbox::User=root)
    apt-get "${opts[@]}" update >&2
    # libstdc++ of the distribution's default g++
    gccv=$(apt-cache "${opts[@]}" depends g++ | sed -n 's/^ *Depends: g++-\([0-9][0-9]*\)$/\1/p' | head -n1)
    [ -n "$gccv" ] || gccv=$(apt-cache "${opts[@]}" pkgnames libstdc++- \
        | sed -n 's/^libstdc++-\([0-9][0-9]*\)-dev$/\1/p' | sort -n | tail -n1)
    [ -n "$gccv" ] || die "could not find the archive's default g++ version"
    apt-get "${opts[@]}" install -y --download-only \
        libc6-dev "libstdc++-$gccv-dev" libasound2-dev libudev-dev libdrm-dev zlib1g-dev >&2
}

unpack_packages() {
    local deb pkg h
    mkdir -p "$S/usr/lib" "$S/usr/bin" "$S/usr/sbin"
    # merged /usr, as on the Pi
    ln -s usr/lib "$S/lib"; ln -s usr/bin "$S/bin"; ln -s usr/sbin "$S/sbin"
    : > "$S/.files"
    for deb in "$WORK"/apt/archives/*.deb; do
        pkg=$(dpkg-deb -f "$deb" Package)
        dpkg-deb --fsys-tarfile "$deb" | tar -x --keep-directory-symlink --no-same-owner -C "$S"
        # which package ships which file, for the .deb's Depends
        dpkg-deb --fsys-tarfile "$deb" | tar -t | sed -e 's|^\./|/|' -e "s|^|$pkg |" >> "$S/.files"
    done
    # Absolute symlinks (libfoo.so -> /lib/..., asm -> /usr/lib/linux/uapi/...)
    # would point into the host: re-root them.
    find "$S" -type l -lname '/*' -exec sh -c 'ln -sfn "$0$(readlink "$1")" "$1"' "$S" {} \;
    for h in arm-linux-gnueabihf/asm/errno.h arm-linux-gnueabihf/bits/errno.h linux/errno.h; do
        [ -e "$S/usr/include/$h" ] || die "sysroot is missing usr/include/$h"
    done
}

# ------------------------------------------------------------- compilers --
write_wrappers() {
    local t
    mkdir -p "$BIN_DIR"
    cat > "$BIN_DIR/armv6-cc" <<EOF
#!/bin/sh
# clang for ARMv6 (ARM1176JZF-S, hard-float VFP, ARM mode) against the sysroot.
# Our flags come after "\$@": build scripts (the cc crate, configure) add
# --target=arm-unknown-linux-gnueabihf, and the last --target wins; with that
# spelling clang would not find an ARM linker and fall back to the host's ld.
# -fuse-ld=lld only when linking (it is an unused-argument warning otherwise,
# an error under -Werror).
case "\${0##*/}" in *++) cc=clang++ ;; *) cc=clang ;; esac
link=-fuse-ld=lld
for a in "\$@"; do
    case "\$a" in -c|-S|-E|-M|-MM|-fsyntax-only) link= ;; esac
done
exec "\$cc" "\$@" --target=arm-linux-gnueabihf --sysroot="$S" \\
    -mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard -marm \$link
EOF
    chmod 755 "$BIN_DIR/armv6-cc"
    ln -sfn armv6-cc "$BIN_DIR/armv6-c++"
    # What a configure script run with --host=<Rust target> looks for
    for t in ar ranlib strip nm objdump objcopy readelf; do
        ln -sfn "$(command -v "llvm-$t")" "$BIN_DIR/$T-$t"
    done
}

check_wrappers() {
    local d
    d=$(mktemp -d)
    printf 'int main(void){return 0;}\n' > "$d/t.c"
    printf '#include <string>\nint main(){std::string s("a");return (int)s.size()-1;}\n' > "$d/t.cpp"
    armv6-cc -Werror -Wall -c "$d/t.c" -o "$d/t.o"
    armv6-cc -O3 -fPIC --target=$T -o "$d/t" "$d/t.c"
    armv6-cc "$d/t.o" -Wl,--as-needed -Wl,--gc-sections -pie -Wl,--strip-all -o "$d/t"
    armv6-c++ -o "$d/tpp" "$d/t.cpp"
    if ! readelf -A "$d/t" | grep -q 'Tag_CPU_arch: v6'; then
        if [ -n "$CUSTOM_SYSROOT" ]; then
            echo "WARNING: this sysroot's start-up files are not ARMv6; the result will not run on a Pi Zero" >&2
        else
            readelf -A "$d/t" | grep Tag_CPU_arch >&2 || true
            die "a test program linked against the sysroot is not ARMv6"
        fi
    fi
    rm -r "$d"
}

# ----------------------------------------------------------- C libraries --
build_libs() {
    local b=$WORK/libs-build cm
    rm -rf "${b:?}"; mkdir -p "$b"
    cm=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=arm
        -DCMAKE_C_COMPILER=armv6-cc -DCMAKE_CXX_COMPILER=armv6-c++
        "-DCMAKE_AR=$(command -v llvm-ar)" "-DCMAKE_RANLIB=$(command -v llvm-ranlib)"
        "-DCMAKE_FIND_ROOT_PATH=$S" -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_INSTALL_LIBDIR=lib
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON)

    # Minimal static FFmpeg: libavcodec + libavutil with only the V4L2 M2M
    # H.264 encoder (the Pi's bcm2835-codec); no NEON (ARMv6 has none). With
    # upstream One-KVM's patch that rejects an encoder format smaller than
    # the frame.
    step "FFmpeg $FFMPEG_VERSION"
    git clone -q --depth 1 -c advice.detachedHead=false -b "$FFMPEG_VERSION" \
        https://github.com/FFmpeg/FFmpeg.git "$b/ffmpeg"
    git -C "$b/ffmpeg" apply "$ROOT/$FFMPEG_PATCH"
    (cd "$b/ffmpeg"
     ./configure --prefix=/opt/ffmpeg --enable-cross-compile --target-os=linux \
        --cc=armv6-cc --cxx=armv6-c++ --ld=armv6-cc \
        --ar=llvm-ar --ranlib=llvm-ranlib --nm=llvm-nm --strip=llvm-strip \
        --arch=arm --cpu=arm1176jzf-s --disable-neon --disable-vfpv3 --disable-armv6t2 \
        --enable-static --disable-shared --enable-pic \
        --disable-programs --disable-doc --disable-debug --disable-network \
        --disable-autodetect --disable-everything \
        --disable-avformat --disable-avdevice --disable-avfilter \
        --disable-swscale --disable-swresample \
        --enable-v4l2-m2m --enable-encoder=h264_v4l2m2m >/dev/null
     grep -q 'CONFIG_H264_V4L2M2M_ENCODER 1' config_components.h
     make -j"$NPROC" >/dev/null
     make install DESTDIR="$S" >/dev/null)

    # libjpeg-turbo 3 (TurboJPEG 3 API); no SIMD: its 32-bit ARM SIMD is NEON
    step "libjpeg-turbo $LIBJPEG_TURBO_VERSION"
    git clone -q --depth 1 -c advice.detachedHead=false -b "$LIBJPEG_TURBO_VERSION" \
        https://github.com/libjpeg-turbo/libjpeg-turbo.git "$b/jpeg"
    cmake -S "$b/jpeg" -B "$b/jpeg/build" "${cm[@]}" \
        -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DWITH_SIMD=OFF >/dev/null
    make -C "$b/jpeg/build" -j"$NPROC" >/dev/null
    make -C "$b/jpeg/build" install DESTDIR="$S" >/dev/null

    # libopus; no intrinsics (its ARM ones are NEON)
    step "libopus $OPUS_VERSION"
    git clone -q --depth 1 -c advice.detachedHead=false -b "v$OPUS_VERSION" \
        https://github.com/xiph/opus.git "$b/opus"
    echo "PACKAGE_VERSION=\"$OPUS_VERSION\"" > "$b/opus/package_version"
    cmake -S "$b/opus" -B "$b/opus/build" "${cm[@]}" -DBUILD_SHARED_LIBS=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_DISABLE_INTRINSICS=ON >/dev/null
    make -C "$b/opus/build" -j"$NPROC" >/dev/null
    make -C "$b/opus/build" install DESTDIR="$S" >/dev/null

    # libyuv at the revision upstream One-KVM uses, NEON paths compiled out.
    # Only the static library is built and installed, with the pkg-config
    # file One-KVM's build looks it up by (libyuv installs none).
    step "libyuv ${LIBYUV_REV:0:12}"
    git init -q "$b/yuv"
    git -C "$b/yuv" fetch -q --depth 1 https://github.com/lemenkov/libyuv.git "$LIBYUV_REV"
    git -C "$b/yuv" -c advice.detachedHead=false checkout -q FETCH_HEAD
    cmake -S "$b/yuv" -B "$b/yuv/build" "${cm[@]}" \
        "-DJPEG_INCLUDE_DIR=$S/usr/local/include" "-DJPEG_LIBRARY=$S/usr/local/lib/libjpeg.a" \
        -DCMAKE_C_FLAGS="-DHAVE_JPEG -DLIBYUV_DISABLE_NEON" \
        -DCMAKE_CXX_FLAGS="-DHAVE_JPEG -DLIBYUV_DISABLE_NEON" >/dev/null
    make -C "$b/yuv/build" -j"$NPROC" yuv >/dev/null
    install -m 644 "$b/yuv/build/libyuv.a" "$S/usr/local/lib/libyuv.a"
    cp -r "$b/yuv/include/." "$S/usr/local/include/"
    cat > "$S/usr/local/lib/pkgconfig/libyuv.pc" <<'EOF'
prefix=/usr/local
libdir=${prefix}/lib
includedir=${prefix}/include
Name: libyuv
Description: YUV conversion library
Version: 0.0.0
Libs: -L${libdir} -lyuv
Libs.private: -ljpeg -lstdc++ -lm
Cflags: -I${includedir}
EOF

    rm -rf "${b:?}"
}

prepare() {
    need clang clang++ ld.lld llvm-ar llvm-ranlib llvm-strip llvm-nm readelf \
         cmake make perl pkg-config dpkg-deb apt-get curl git
    export PATH="$BIN_DIR:$PATH"
    if [ -f "$S/.stamp" ] && [ "$(cat "$S/.stamp")" = "$STAMP" ]; then
        return
    fi
    step "Preparing the ARMv6 sysroot in $S"
    rm -rf "${S:?}" "${WORK:?}/apt"
    mkdir -p "$WORK"
    fetch_packages
    unpack_packages
    write_wrappers
    check_wrappers
    build_libs
    echo "$STAMP" > "$S/.stamp"
}

# The cc crate, bindgen, pkg-config and the -sys crates all look in the
# sysroot: One-KVM's build scripts find FFmpeg and libyuv through pkg-config
# and link them statically (FFMPEG_STATIC, LIBYUV_STATIC); turbojpeg and
# audiopus_sys link the prebuilt static libraries instead of building their
# own.
# cargo links with armv6-cc: rustc takes a linker named *-ld for a bare ld
# and passes it raw options the clang driver rejects.
# --allow-multiple-definition: libjpeg.a (for libyuv) and libturbojpeg.a both
# contain the libjpeg functions, as in upstream's builds.
build_env() {
    cat <<EOF
export PATH="$BIN_DIR:\$PATH"
export CARGO_BUILD_TARGET=$T
export CC_$TU=armv6-cc
export CXX_$TU=armv6-c++
export AR_$TU=llvm-ar
export CARGO_TARGET_ARM_UNKNOWN_LINUX_GNUEABIHF_LINKER=armv6-cc
export CARGO_TARGET_ARM_UNKNOWN_LINUX_GNUEABIHF_RUSTFLAGS="-C link-arg=-Wl,--allow-multiple-definition"
export BINDGEN_EXTRA_CLANG_ARGS_$TU="--sysroot=$S"
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_SYSROOT_DIR="$S"
export PKG_CONFIG_LIBDIR="$S/opt/ffmpeg/lib/pkgconfig:$S/usr/local/lib/pkgconfig:$S/usr/lib/arm-linux-gnueabihf/pkgconfig:$S/usr/share/pkgconfig"
export FFMPEG_STATIC=1
export LIBYUV_STATIC=1
export TURBOJPEG_SOURCE=explicit
export TURBOJPEG_STATIC=1
export TURBOJPEG_LIB_DIR="$S/usr/local/lib"
export TURBOJPEG_INCLUDE_DIR="$S/usr/local/include"
export LIBOPUS_STATIC=1
export LIBOPUS_NO_PKG=1
export LIBOPUS_LIB_DIR="$S/usr/local/lib"
EOF
}

# Depends: the Raspbian packages that ship the libraries the binary links
depends_of() {
    local lib pkg deps=
    for lib in $(readelf -d "$1" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'); do
        pkg=$(awk -v l="/$lib" 'substr($2, length($2) - length(l) + 1) == l { print $1; exit }' "$S/.files")
        [ -n "$pkg" ] || die "no package in the sysroot ships $lib"
        case ", $deps, " in *", $pkg, "*) ;; *) deps="${deps:+$deps, }$pkg" ;; esac
    done
    echo "$deps"
}

case "$MODE" in
sysroot)
    prepare
    step "Sysroot ready: $S"
    ;;
env)
    prepare
    build_env
    ;;
build)
    need cargo rustup npm
    prepare
    eval "$(build_env)"
    # Release name in the .deb file name (one-kvm_<version>_armv6-<release>.deb):
    # the git tag (v1.14), or tag-commits-gHASH between tags
    RELEASE=${RELEASE:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}
    RELEASE=$(printf '%s' "$RELEASE" | tr -c 'A-Za-z0-9_.+~-' '-')

    step "Building web frontend"
    (cd web && npm ci --no-audit --no-fund && npm run build)

    step "Cross-compiling"
    case " ${CARGO_ARGS:-} " in
        *build-std*) ;;   # std is built from source
        *) rustup target list --installed | grep -qx "$T" || rustup target add "$T" ;;
    esac
    # shellcheck disable=SC2086  # CARGO_ARGS is a list of arguments
    cargo build --release --features h264-only ${JOBS:+-j "$JOBS"} ${CARGO_ARGS:-}
    BIN=target/$T/release/one-kvm
    readelf -h "$BIN" | grep -E 'Class:|Machine:'
    readelf -A "$BIN" | grep -E 'Tag_CPU_arch:|Tag_FP_arch:'
    echo "Linked shared libraries:"; readelf -d "$BIN" | grep NEEDED
    DEPENDS=$(depends_of "$BIN")
    echo "Depends: $DEPENDS"

    step "Packaging"
    # TC358743 EDIDs, loaded by one-kvm.service; v4l-utils provides v4l2-ctl
    OV=$(mktemp -d)
    for f in etc/tc358743-edid-*.hex; do
        install -D -m 644 "$f" "$OV/etc/one-kvm/${f##*/}"
    done
    mkdir -p "$OUT_DIR"
    OUTPUT_DIR=$OUT_DIR DEPENDS="$DEPENDS, v4l-utils" DEB_NAME_ARCH=armv6 DEB_NAME_SUFFIX="-$RELEASE" \
        PKG_OVERLAY="$OV" bash build/package-deb.sh $T
    rm -r "$OV"
    cp "$BIN" "$OUT_DIR/one-kvm-armv6"
    step "Done"
    ls -la "$OUT_DIR"
    ;;
*)
    echo "usage: $0 [build|sysroot|env]" >&2; exit 1 ;;
esac
