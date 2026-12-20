#!/bin/bash
# build-qcad-deb.sh - build a self-contained QCAD .deb from upstream sources.
#
# The package runs on Ubuntu 22.04 and newer (also Ubuntu 24.04, Debian 13).
# To get there it:
#   * compiles with clang against an Ubuntu 22.04 system root downloaded
#     from the Ubuntu archive (glibc 2.35, libstdc++ 12), so the binaries
#     don't need a newer system than 22.04;
#   * uses the official Qt 6.8 LTS binaries from qt.io (built for glibc 2.28,
#     fetched with aqtinstall) and bundles them in /opt/qcad;
#   * builds qcad plus its JavaScript engine (qtjsapi, qcadjsapi) from
#     github.com/qcad at the same release tag.
#
# Build host: any reasonably recent Debian or Ubuntu (Ubuntu 22.04 works
# too), with network access. Run as root, or with --no-deps after
# installing the packages listed in install_deps() yourself.
#
# Usage: build-qcad-deb.sh [--tag vX.Y.Z.W] [--workdir DIR] [--out DIR]
#                          [--jobs N] [--qt 6.8.3] [--no-deps]
#   --tag      release tag to build (default: latest vNN.* tag on qcad/qcad)
#   --workdir  where sources, Qt, sysroot and builds go (default: ./qcad-build)
#   --out      where the .deb is written (default: current directory)
#   --jobs     parallel compile jobs (default: half the CPUs; the generated
#              JS bindings need ~2 GB RAM per job)
#   --qt       Qt version to bundle (default 6.8.3, the last open-source 6.8 LTS)
#   --no-deps  do not apt-get install the build host's dependencies
# Re-running with the same workdir reuses downloads and builds incrementally.
set -euo pipefail

TAG=""; WORKDIR="$PWD/qcad-build"; OUT="$PWD"; JOBS=$(( ($(nproc) + 1) / 2 ))
QT_VERSION=6.8.3; DEPS_INSTALL=1
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="$2"; shift 2;;
        --workdir) WORKDIR="$2"; shift 2;;
        --out) OUT="$2"; shift 2;;
        --jobs) JOBS="$2"; shift 2;;
        --qt) QT_VERSION="$2"; shift 2;;
        --no-deps) DEPS_INSTALL=0; shift;;
        -h|--help) sed -n '2,28p' "$0"; exit 0;;
        *) echo "unknown option: $1" >&2; exit 1;;
    esac
done
mkdir -p "$WORKDIR" "$OUT"
WORKDIR=$(realpath "$WORKDIR"); OUT=$(realpath "$OUT")
log() { printf '\n==> %s\n' "$*"; }

install_deps() {
    log "Installing build host dependencies"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq git cmake ninja-build clang lld python3-venv dpkg-dev \
        binutils ubuntu-keyring ca-certificates
}
[ $DEPS_INSTALL = 1 ] && install_deps

# --- Ubuntu 22.04 system root -------------------------------------------------
# Packages needed to compile/link (-dev) and the runtime libraries that get
# bundled (xcb helpers, cups, ...). Downloaded with apt into a private apt
# state, so the build host's own apt setup is not touched.
SYSROOT="$WORKDIR/sysroot-jammy"
SYSROOT_PKGS="libc6-dev libstdc++-12-dev libgcc-12-dev linux-libc-dev libgl-dev
    libglx-dev libegl-dev libopengl-dev libgles-dev libglu1-mesa-dev
    libxkbcommon-dev libxkbcommon-x11-dev libfontconfig-dev libfreetype-dev
    libx11-dev libx11-xcb-dev libxcb1-dev libdbus-1-dev libcups2-dev
    libvulkan-dev zlib1g-dev libxcb-cursor0 libxcb-icccm4 libxcb-image0
    libxcb-keysyms1 libxcb-render-util0 libxcb-util1 libxcb-xinerama0
    libxcb-xinput0 libxcb-randr0 libxcb-shape0 libxcb-sync1 libxcb-xfixes0
    libxcb-xkb1 libxcb-shm0 libxcb-glx0 libwayland-client0 libwayland-cursor0
    libwayland-egl1 libssl3 libgssapi-krb5-2 libglib2.0-0"
if [ ! -e "$SYSROOT/.complete" ]; then
    log "Creating Ubuntu 22.04 system root"
    A="$WORKDIR/apt-jammy"
    mkdir -p "$A"/etc/apt/{apt.conf.d,preferences.d,sources.list.d} \
             "$A"/var/lib/apt/lists/partial "$A"/var/cache/apt/archives/partial \
             "$A"/var/lib/dpkg "$SYSROOT"
    touch "$A/var/lib/dpkg/status"
    cat > "$A/etc/apt/sources.list" <<EOF
deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://archive.ubuntu.com/ubuntu jammy main universe
deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://archive.ubuntu.com/ubuntu jammy-updates main universe
EOF
    cat > "$A/apt.conf" <<EOF
Dir "$A/";
Dir::State "$A/var/lib/apt";
Dir::State::status "$A/var/lib/dpkg/status";
Dir::Cache "$A/var/cache/apt";
Dir::Etc "$A/etc/apt";
APT::Architecture "amd64";
APT::Architectures { "amd64"; };
EOF
    APT_CONFIG="$A/apt.conf" apt-get update -qq
    # shellcheck disable=SC2086
    APT_CONFIG="$A/apt.conf" DEBIAN_FRONTEND=noninteractive \
        apt-get install -y -qq --download-only $SYSROOT_PKGS
    for d in "$A"/var/cache/apt/archives/*.deb; do dpkg-deb -x "$d" "$SYSROOT"; done
    # absolute symlinks (e.g. libfoo.so -> /lib/...) must point into the root
    find "$SYSROOT" -type l -lname '/*' | while read -r l; do
        ln -sfn "$SYSROOT$(readlink "$l")" "$l"
    done
    touch "$SYSROOT/.complete"
fi

# --- Official Qt ----------------------------------------------------------------
QTDIR="$WORKDIR/qt/$QT_VERSION/gcc_64"
if [ ! -x "$QTDIR/bin/qmake" ] && [ ! -x "$QTDIR/bin/qtpaths" ]; then
    log "Downloading Qt $QT_VERSION (official binaries)"
    [ -x "$WORKDIR/aqt-venv/bin/aqt" ] || {
        python3 -m venv "$WORKDIR/aqt-venv"
        "$WORKDIR/aqt-venv/bin/pip" install -q aqtinstall
    }
    # Some download.qt.io mirrors serve stale archives that fail aqt's checksum
    # check (checksums always come from qt.io itself): try other mirrors then.
    ok=0
    for base in https://download.qt.io https://qt.mirror.constant.com https://mirrors.ocf.berkeley.edu/qt; do
        if "$WORKDIR/aqt-venv/bin/aqt" install-qt linux desktop "$QT_VERSION" linux_gcc_64 \
               -m qt5compat qtpositioning qtimageformats -O "$WORKDIR/qt" -b "$base"; then
            ok=1; break
        fi
        echo "Qt download from $base failed, trying the next mirror" >&2
        rm -rf "${WORKDIR:?}/qt/$QT_VERSION"
    done
    [ $ok = 1 ] || { echo "could not download Qt $QT_VERSION" >&2; exit 1; }
fi

# --- Sources --------------------------------------------------------------------
if [ -z "$TAG" ]; then
    TAG=$(git ls-remote --tags --refs https://github.com/qcad/qcad.git 'v[0-9][0-9].*' |
          awk -F/ '{print $3}' | sort -V | tail -1)
fi
VERSION=${TAG#v}
log "Building QCAD $TAG with Qt $QT_VERSION in $WORKDIR ($JOBS jobs)"

# All three repos must sit side by side: the jsapi CMake files use ../qcad.
for repo in qcad qtjsapi qcadjsapi; do
    dir="$WORKDIR/$repo"
    if [ ! -d "$dir/.git" ]; then
        log "Cloning $repo $TAG"
        git clone -q --depth 1 --branch "$TAG" "https://github.com/qcad/$repo.git" "$dir"
    else
        log "Updating $repo to $TAG"
        git -C "$dir" fetch -q --depth 1 origin tag "$TAG"
        git -C "$dir" checkout -q "$TAG"
    fi
done

# --- Build ----------------------------------------------------------------------
TOOLCHAIN="$WORKDIR/jammy-toolchain.cmake"
cat > "$TOOLCHAIN" <<EOF
# Compile with clang against the Ubuntu 22.04 system root
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR x86_64)
set(CMAKE_SYSROOT "$SYSROOT")
set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_C_COMPILER_TARGET x86_64-linux-gnu)
set(CMAKE_CXX_COMPILER_TARGET x86_64-linux-gnu)
set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld")
# QCAD core calls Xlib without linking it; make the dependency explicit
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld -Wl,--push-state,--no-as-needed -lX11 -Wl,--pop-state")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "-fuse-ld=lld")
# libraries/headers only from the sysroot; packages (Qt) live outside it
set(CMAKE_FIND_ROOT_PATH "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
EOF
build() {  # build <repo> [extra cmake args]
    local repo=$1; shift
    log "Building $repo"
    cmake -S "$WORKDIR/$repo" -B "$WORKDIR/$repo/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DCMAKE_PREFIX_PATH="$QTDIR" "$@" >/dev/null
    ninja -C "$WORKDIR/$repo/build" -j"$JOBS"
}
build qcad -DBUILD_QT6=ON
# QCAD's Qt 6 build has no script engine of its own: it comes from these two
# (their output lands in qcad/release and qcad/plugins).
build qtjsapi
build qcadjsapi
for f in release/qcad-bin release/libqtjsapi.so plugins/libqcadjsapi.so plugins/designer/libqcadcustomwidgets.so; do
    [ -f "$WORKDIR/qcad/$f" ] || { echo "build output missing: $f" >&2; exit 1; }
done

# --- Package --------------------------------------------------------------------
log "Packaging"
SRC="$WORKDIR/qcad"
ARCH=$(dpkg --print-architecture)
MULTIARCH=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
PKG=qcad
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
ROOT="$STAGE/${PKG}_${VERSION}_${ARCH}"
APP="$ROOT/opt/qcad"

mkdir -p "$APP" "$ROOT/usr/bin" "$ROOT/usr/share/applications" \
         "$ROOT/usr/share/icons/hicolor/256x256/apps" \
         "$ROOT/usr/share/icons/hicolor/scalable/apps" \
         "$ROOT/usr/share/man/man1" "$ROOT/usr/share/doc/$PKG" "$ROOT/DEBIAN"

# Binaries and shared libraries produced by the build (release/)
cp -a "$SRC/release/." "$APP/"
rm -f "$APP"/*.a
mkdir -p "$APP/plugins"
cp -a "$SRC/plugins/." "$APP/plugins/"
# Executable is named qcad-bin upstream-style; keep it beside its libs
if [ -f "$APP/qcad" ] && [ ! -f "$APP/qcad-bin" ]; then mv "$APP/qcad" "$APP/qcad-bin"; fi

# Runtime data looked up relative to the executable
for d in scripts fonts patterns linetypes themes ts libraries examples; do
    [ -d "$SRC/$d" ] && cp -a "$SRC/$d" "$APP/"
done
cp "$SRC/qt.conf" "$APP/"
# Drop test fixtures and build leftovers from the scripts tree
find "$APP/scripts" -type d \( -name Tests -o -name tests \) -prune -exec rm -rf {} +
find "$APP" -name '*.pro' -delete -o -name '*.pri' -delete -o -name '*.ts' -delete

# Bundle Qt: copy the Qt plugins QCAD needs into <app>/plugins (QCAD
# replaces Qt's library path with that folder, and qt.conf points there).
QTPREFIX=$QTDIR
QTPLUG=$QTPREFIX/plugins
QTLIB=$QTPREFIX/lib; [ -d "$QTLIB" ] || QTLIB=/usr/lib/$MULTIARCH
for cat in imageformats iconengines printsupport sqldrivers platforms \
           platformthemes xcbglintegrations wayland-shell-integration \
           wayland-graphics-integration-client wayland-decoration-client \
           platforminputcontexts tls networkinformation egldeviceintegrations; do
    [ -d "$QTPLUG/$cat" ] && cp -a "$QTPLUG/$cat" "$APP/plugins/"
done
# Drop plugins that would pull in large or host-specific stacks
rm -f "$APP"/plugins/platformthemes/libqgtk3.so \
      "$APP"/plugins/sqldrivers/libqsql{mysql,psql,odbc,ibase}.so \
      "$APP"/plugins/platforms/lib{qeglfs,qlinuxfb,qminimalegl,qvkkhrdisplay,qvnc}.so
rm -rf "$APP/plugins/egldeviceintegrations"

# Copy every shared library the ELF files need into <app>/lib, except the
# core system libraries that must come from the host (glibc, C++ runtime,
# graphics drivers, X11/Wayland client core, fontconfig, dbus, ...).
EXCLUDE='^(linux-vdso|ld-linux|libc|libm|libdl|libpthread|librt|libresolv|libutil|libstdc\+\+|libgcc_s|libGL|libGLX|libGLdispatch|libOpenGL|libEGL|libGLESv2|libgbm|libdrm|libvulkan|libX11|libX11-xcb|libXau|libXdmcp|libxcb|libfontconfig|libfreetype|libexpat|libz|libdbus-1|libsystemd|libudev|libwayland-client|libwayland-cursor|libwayland-egl|libasound|libuuid|libgssapi_krb5|libkrb5|libk5crypto|libkrb5support|libcom_err|libkeyutils|libgnutls|libnettle|libhogweed|libgmp|libp11-kit|libtasn1|libidn2|libunistring|libffi|libselinux|libpcre2-8|libcap|libssl|libcrypto|libavahi-common|libavahi-client)\.so'
mkdir -p "$APP/lib"
LIBDIRS="$APP:$APP/lib:$APP/plugins:$QTLIB"
if [ "$SYSROOT" != / ]; then
    LIBDIRS="$LIBDIRS:$SYSROOT/usr/lib/$MULTIARCH:$SYSROOT/lib/$MULTIARCH"
    for LOADER in "$SYSROOT"/lib64/ld-linux-x86-64.so.2 "$SYSROOT"/usr/lib64/ld-linux-x86-64.so.2; do
        [ -e "$LOADER" ] && break
    done
    listdeps() { "$LOADER" --list --library-path "$LIBDIRS" "$1"; }
else
    listdeps() { LD_LIBRARY_PATH="$LIBDIRS" ldd "$1"; }
fi
changed=1
while [ $changed = 1 ]; do
    changed=0
    while read -r f; do
        { listdeps "$f" 2>/dev/null || true; } | awk '/=> \//{print $1" "$3}'
    done < <(find "$APP" -type f \( -name '*.so*' -o -name qcad-bin \)) | sort -u |
    while read -r name path; do
        [[ "$name" == */* ]] && continue   # the loader itself, e.g. /lib64/ld-linux...
        [[ "$name" =~ $EXCLUDE ]] && continue
        [[ "$path" == "$APP"* ]] && continue
        [ -e "$APP/lib/$name" ] && continue
        if [ "$SYSROOT" != / ] && [[ "$path" != "$SYSROOT"/* && "$path" != "$QTLIB"/* ]]; then
            # the target loader fell back to a build-host library: the
            # sysroot lacks it, and bundling the host's copy would break
            echo "ERROR: $name resolves outside the sysroot ($path)" >&2
            exit 1
        fi
        cp -L "$path" "$APP/lib/$name"; echo "bundled $name" >&2
        touch "$STAGE/.changed"
    done
    if [ -e "$STAGE/.changed" ]; then rm "$STAGE/.changed"; changed=1; fi
done
cat > "$APP/qt.conf" <<'EOF'
[Paths]
Prefix = .
Plugins = plugins
Translations = ts
EOF

# Strip
find "$APP" -type f \( -name '*.so*' -o -name 'qcad-bin' \) -exec strip --strip-unneeded {} + 2>/dev/null || true

# Launcher
cat > "$ROOT/usr/bin/qcad" <<'EOF'
#!/bin/sh
export LD_LIBRARY_PATH="/opt/qcad:/opt/qcad/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
unset QT_PLUGIN_PATH QML2_IMPORT_PATH
exec /opt/qcad/qcad-bin "$@"
EOF
chmod 755 "$ROOT/usr/bin/qcad"

# Desktop integration
sed -e 's/^Exec=.*/Exec=qcad %F/' "$SRC/qcad.desktop" > "$ROOT/usr/share/applications/org.qcad.QCAD.desktop"
cp "$SRC/scripts/org.qcad.QCAD.png" "$ROOT/usr/share/icons/hicolor/256x256/apps/org.qcad.QCAD.png"
cp "$SRC/scripts/qcad_icon.svg" "$ROOT/usr/share/icons/hicolor/scalable/apps/org.qcad.QCAD.svg"
gzip -9n -c "$SRC/qcad.1" > "$ROOT/usr/share/man/man1/qcad.1.gz"
cp "$SRC/LICENSE.txt" "$SRC/gpl-3.0.txt" "$SRC/gpl-3.0-exceptions.txt" "$SRC/cc-by-3.0.txt" "$ROOT/usr/share/doc/$PKG/"

# Qt is bundled; depend only on the host libraries left out above. Package
# names exist on Ubuntu 22.04 and 24.04 and Debian 13 (t64 alternatives).
DEPS="libc6 (>= 2.35), libstdc++6 (>= 12), libgcc-s1, libgl1, libegl1, libopengl0, libx11-6, libx11-xcb1, libxcb1, libfontconfig1, libfreetype6, libexpat1, zlib1g, libdbus-1-3, libwayland-client0, libwayland-cursor0, libwayland-egl1, libgssapi-krb5-2, libgnutls30t64 | libgnutls30, libavahi-client3, libssl3t64 | libssl3, libffi8, libselinux1, libpcre2-8-0, libudev1, libsystemd0, libasound2t64 | libasound2, libdrm2, libgbm1, libxau6, libxdmcp6, libuuid1, libidn2-0, libunistring5 | libunistring2, libp11-kit0, libtasn1-6, libnettle8t64 | libnettle8, libhogweed6t64 | libhogweed6, libgmp10, libcap2, libkeyutils1, libcom-err2, libkrb5-3, libk5crypto3"

SIZE=$(du -sk --exclude=DEBIAN "$ROOT" | cut -f1)
cat > "$ROOT/DEBIAN/control" <<EOF
Package: $PKG
Version: $VERSION
Section: graphics
Priority: optional
Architecture: $ARCH
Installed-Size: $SIZE
Depends: $DEPS
Maintainer: Local build <root@localhost>
Homepage: https://qcad.org
Description: Professional 2D CAD system (community edition)
 QCAD is a free, open source application for computer aided drafting (CAD)
 in two dimensions (2D). It supports DXF files and is extensible with
 ECMAScript. Built from the upstream sources at github.com/qcad/qcad.
EOF

cat > "$ROOT/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    command -v update-desktop-database >/dev/null && update-desktop-database -q /usr/share/applications || true
    command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -f /usr/share/icons/hicolor || true
fi
EOF
cp "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/postrm"
sed -i 's/= configure/= remove/' "$ROOT/DEBIAN/postrm"
chmod 755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/postrm"

chmod -R u+rwX,go+rX,go-w "$ROOT"
mkdir -p "$OUT"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$OUT/${PKG}_${VERSION}_${ARCH}.deb"
DEB="$OUT/${PKG}_${VERSION}_${ARCH}.deb"

# --- Self-check -----------------------------------------------------------------
# Resolve every ELF file in the package with the Ubuntu 22.04 loader and
# libraries: anything missing, too new, or found only on the build host fails.
log "Checking the package against Ubuntu 22.04 libraries"
CHECK=$(mktemp -d); trap 'rm -rf "$STAGE" "$CHECK"' EXIT
dpkg-deb -x "$DEB" "$CHECK"
CA=$CHECK/opt/qcad
CLP=$CA:$CA/lib:$SYSROOT/usr/lib/$MULTIARCH:$SYSROOT/lib/$MULTIARCH
PROBLEMS=$(find "$CA" -type f \( -name '*.so*' -o -name qcad-bin \) | while read -r f; do
    { "$LOADER" --list --library-path "$CLP" "$f" 2>&1 || true; } |
        grep -E "not found|=> /" | grep -vE "=> ($CHECK|$SYSROOT)/" | sed "s|^|${f#"$CA"/}: |" || true
done | sort -u)
if [ -n "$PROBLEMS" ]; then
    echo "$PROBLEMS" | head -20 >&2
    echo "ERROR: the package would not run on Ubuntu 22.04 (see above); removing $DEB" >&2
    rm -f "$DEB"; exit 1
fi
log "Done: $DEB"
