#!/bin/bash
# build-qcad-deb.sh - build a self-contained QCAD .deb from upstream sources.
#
# Fetches qcad, qtjsapi and qcadjsapi (github.com/qcad) at the same release
# tag, builds them with Qt 6 and packages the result with its own copy of Qt
# under /opt/qcad, so the .deb also runs on systems whose Qt is too old
# (e.g. Ubuntu 24.04 with Qt 6.4).
#
# Build host: needs Qt >= 6.5 from the distribution, e.g. Debian 13 (trixie)
# or Ubuntu 25.04+. Ubuntu 24.04 itself cannot BUILD it (Qt 6.4), but can
# INSTALL the result. Run as root, or with --no-deps after installing the
# packages listed in install_deps() yourself.
#
# Usage: build-qcad-deb.sh [--tag vX.Y.Z.W] [--workdir DIR] [--out DIR]
#                          [--jobs N] [--no-deps]
#   --tag      release tag to build (default: latest vNN.* tag on qcad/qcad)
#   --workdir  where sources and build trees go (default: ./qcad-build)
#   --out      where the .deb is written (default: current directory)
#   --jobs     parallel compile jobs (default: half the CPUs; the generated
#              JS bindings need ~2 GB RAM per job)
#   --no-deps  do not apt-get install build dependencies
# Re-running with the same workdir reuses the clones and builds incrementally.
set -euo pipefail

TAG=""; WORKDIR="$PWD/qcad-build"; OUT="$PWD"; JOBS=$(( ($(nproc) + 1) / 2 )); DEPS_INSTALL=1
while [ $# -gt 0 ]; do
    case "$1" in
        --tag) TAG="$2"; shift 2;;
        --workdir) WORKDIR="$2"; shift 2;;
        --out) OUT="$2"; shift 2;;
        --jobs) JOBS="$2"; shift 2;;
        --no-deps) DEPS_INSTALL=0; shift;;
        -h|--help) sed -n '2,24p' "$0"; exit 0;;
        *) echo "unknown option: $1" >&2; exit 1;;
    esac
done
mkdir -p "$WORKDIR" "$OUT"
WORKDIR=$(realpath "$WORKDIR"); OUT=$(realpath "$OUT")
log() { printf '\n==> %s\n' "$*"; }

install_deps() {
    log "Installing build dependencies"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq git build-essential cmake ninja-build pkg-config dpkg-dev \
        qt6-base-dev qt6-base-private-dev qt6-declarative-dev qt6-declarative-private-dev \
        qt6-svg-dev qt6-tools-dev qt6-tools-dev-tools qt6-l10n-tools qt6-5compat-dev \
        qt6-positioning-dev qt6-wayland qt6-svg-plugins qt6-image-formats-plugins \
        libqt6opengl6-dev libgl-dev libglu1-mesa-dev libcups2-dev
}
[ $DEPS_INSTALL = 1 ] && install_deps

QTVER=$(dpkg-query -W -f='${Version}' qt6-base-dev 2>/dev/null | sed 's/[+~-].*//')
if dpkg --compare-versions "${QTVER:-0}" lt 6.5; then
    echo "Qt ${QTVER:-not found} is too old: building needs Qt >= 6.5 (e.g. Debian 13)." >&2
    exit 1
fi

if [ -z "$TAG" ]; then
    TAG=$(git ls-remote --tags --refs https://github.com/qcad/qcad.git 'v[0-9][0-9].*' |
          awk -F/ '{print $3}' | sort -V | tail -1)
fi
VERSION=${TAG#v}
log "Building QCAD $TAG with Qt $QTVER in $WORKDIR ($JOBS jobs)"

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

log "Building qcad"
cmake -S "$WORKDIR/qcad" -B "$WORKDIR/qcad/build" -G Ninja -DBUILD_QT6=ON -DCMAKE_BUILD_TYPE=Release >/dev/null
ninja -C "$WORKDIR/qcad/build" -j"$JOBS"
# QCAD's Qt 6 build has no script engine of its own: it comes from these two
# (output lands in qcad/release and qcad/plugins).
log "Building qtjsapi"
cmake -S "$WORKDIR/qtjsapi" -B "$WORKDIR/qtjsapi/build" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null
ninja -C "$WORKDIR/qtjsapi/build" -j"$JOBS"
log "Building qcadjsapi"
cmake -S "$WORKDIR/qcadjsapi" -B "$WORKDIR/qcadjsapi/build" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null
ninja -C "$WORKDIR/qcadjsapi/build" -j"$JOBS"
for f in release/qcad-bin release/libqtjsapi.so plugins/libqcadjsapi.so plugins/designer/libqcadcustomwidgets.so; do
    [ -f "$WORKDIR/qcad/$f" ] || { echo "build output missing: $f" >&2; exit 1; }
done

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
QTPLUG=/usr/lib/$MULTIARCH/qt6/plugins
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
LIBDIRS="$APP:$APP/lib:$APP/plugins"
changed=1
while [ $changed = 1 ]; do
    changed=0
    while read -r f; do
        LD_LIBRARY_PATH="$LIBDIRS" ldd "$f" 2>/dev/null | awk '/=> \//{print $1" "$3}'
    done < <(find "$APP" -type f \( -name '*.so*' -o -name qcad-bin \)) | sort -u |
    while read -r name path; do
        [[ "$name" =~ $EXCLUDE ]] && continue
        [[ "$path" == "$APP"* ]] && continue
        [ -e "$APP/lib/$name" ] && continue
        cp -L "$path" "$APP/lib/$name"; echo "bundled $name" >&2
        touch "$STAGE/.changed"
    done
    [ -e "$STAGE/.changed" ] && { rm "$STAGE/.changed"; changed=1; }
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
# names are valid on both Debian 13 and Ubuntu 24.04 (t64 variants).
DEPS="libc6 (>= 2.38), libstdc++6 (>= 13), libgcc-s1, libgl1, libegl1, libopengl0, libx11-6, libx11-xcb1, libxcb1, libfontconfig1, libfreetype6, libexpat1, zlib1g, libdbus-1-3, libwayland-client0, libwayland-cursor0, libwayland-egl1, libgssapi-krb5-2, libgnutls30t64 | libgnutls30, libavahi-client3, libssl3t64 | libssl3, libffi8, libselinux1, libpcre2-8-0, libudev1, libsystemd0, libasound2t64 | libasound2, libdrm2, libgbm1, libxau6, libxdmcp6, libuuid1, libidn2-0, libunistring5 | libunistring2, libp11-kit0, libtasn1-6, libnettle8t64 | libnettle8, libhogweed6t64 | libhogweed6, libgmp10, libcap2, libkeyutils1, libcom-err2, libkrb5-3, libk5crypto3"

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
log "Done: $OUT/${PKG}_${VERSION}_${ARCH}.deb"
