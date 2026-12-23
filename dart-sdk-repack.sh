#!/bin/bash
# Repack the Dart SDK source tree for AOSC packaging.
#
# The Dart SDK is not published as a single source tarball: the sdk.git tree
# describes its third_party/ dependencies in DEPS, so a gclient checkout is
# needed to obtain a complete, pinned tree.  This script checks out a release
# tag, drops the prebuilt and non-source paths listed in EXCLUDED_PATHS as well
# as every remaining ELF binary, and writes a reproducible tarball.
#
# Usage:
#     DART_VERSION=3.9.0 ./dart-sdk-repack.sh [WORKDIR]
#
# DART_VERSION is a tag from https://dart.googlesource.com/sdk/+/refs/heads/stable.
# WORKDIR defaults to ./dart-sdk-repack-work and holds the checkout; it is
# removed after a successful run unless KEEP_WORKDIR=1 is set.  A failed run
# keeps it so that gclient can resume.
#
# The tarball is written to the current directory as
# dart-sdk-<version>.tar.zst, together with a .sha256sum file.
#
# Requires network access, git, rsync, python3, tar and zstd.  depot_tools is
# cloned into WORKDIR automatically.

set -euo pipefail
umask 022

# Google depot_tools repository.
DEPOT_TOOLS_REPO="https://chromium.googlesource.com/chromium/tools/depot_tools.git"
# Dart SDK source repository.
DART_REPO="https://dart.googlesource.com/sdk.git"

die() {
    echo "$0: $*" >&2
    exit 1
}

DART_VERSION=${DART_VERSION:-}
if [[ -z $DART_VERSION ]]; then
    die "DART_VERSION not set. Go to https://dart.googlesource.com/sdk/+/refs/heads/stable to figure it out."
fi
[[ $DART_VERSION =~ ^[A-Za-z0-9._+~-]+$ ]] || die "invalid DART_VERSION: $DART_VERSION"

for tool in git rsync python3 tar zstd; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done

SOURCE_DIR=$(pwd -P)
WORKDIR=${1:-$SOURCE_DIR/dart-sdk-repack-work}
mkdir -p -- "$WORKDIR"
WORKDIR=$(cd -- "$WORKDIR" && pwd -P)
[[ $WORKDIR != / ]] || die "refusing to use / as WORKDIR"

# Paths excluded from the repacked tree.  These follow the prebuilt/binary
# entries of the Files-Excluded field of the dart-sdk Debian copyright file:
# prebuilt toolchains and CIPD bundles, de-vendored libraries, generated test
# fixtures and prebuilt Java.  Entries there that are only dropped for
# licensing/source-availability reasons are deliberately kept
# (third_party/pkg/web, third_party/WebCore, third_party/mdn and dartdoc's
# highlight.pack.js), and so is third_party/devtools, including its prebuilt
# web/ application.  third_party/fuchsia/sdk/linux/arch was excluded by the
# previous AOSC repack as well.  Each entry is relative to sdk/.
EXCLUDED_PATHS=(
    buildtools
    out
    tools/sdks
    third_party/zlib
    third_party/double-conversion
    third_party/gsutil
    third_party/gcloud
    third_party/d8
    third_party/jsc
    third_party/firefox_jsshell
    third_party/binaryen/src/test
    benchmarks/FfiBoringssl/native/out
    benchmarks/FfiCall/native/out
    benchmarks/NativeCall/native/out
    third_party/pkg/native/pkgs/jni/java/gradle/wrapper/gradle-wrapper.jar
    third_party/pkg/native/pkgs/jnigen/java/gradle/wrapper/gradle-wrapper.jar
    third_party/pkg/native/pkgs/jnigen/example/maven_libs_groovy/example/android/gradle/wrapper/gradle-wrapper.jar
    third_party/fuchsia/sdk/linux/arch
)

# Prebuilt tools and de-vendored headers that are replaced by system symlinks
# below.  They live in excluded directories, so those directories are recreated
# after the sync.
SYMLINK_PATHS=(
    tools/sdks/dart-sdk
    buildtools/gn
    buildtools/ninja/ninja
    third_party/zlib/zlib.h
    third_party/zlib/zconf.h
)
SYMLINK_TARGETS=(
    /usr/lib/dart-sdk
    /usr/bin/gn
    /usr/bin/ninja
    /usr/include/zlib.h
    /usr/include/zconf.h
)

# The set of installed double-conversion headers depends on the version on the
# system, so mirror whatever /usr/include/double-conversion provides.
shopt -s nullglob
DOUBLE_CONVERSION_HEADERS=(/usr/include/double-conversion/*.h)
shopt -u nullglob
if ((${#DOUBLE_CONVERSION_HEADERS[@]} == 0)); then
    die "no headers found in /usr/include/double-conversion (needed for third_party/double-conversion)"
fi
for header in "${DOUBLE_CONVERSION_HEADERS[@]}"; do
    SYMLINK_PATHS+=("third_party/double-conversion/src/${header##*/}")
    SYMLINK_TARGETS+=("$header")
done

export DEPOT_TOOLS_UPDATE=0
export PATH="$WORKDIR/depot_tools:$PATH"
if [[ ! -d "$WORKDIR/depot_tools/.git" ]]; then
    echo "[+] Cloning depot_tools ..."
    rm -rf -- "$WORKDIR/depot_tools"
    git clone --depth=1 "$DEPOT_TOOLS_REPO" "$WORKDIR/depot_tools"
fi
command -v gclient >/dev/null 2>&1 || die "gclient not found after cloning depot_tools"

echo "[+] Generating .gclient config file ..."
cat > "$WORKDIR/.gclient" <<EOF
solutions = [
  {
    "name": "sdk",
    "url": "${DART_REPO}@${DART_VERSION}",
    "deps_file": "DEPS",
    "managed": False,
    "custom_deps": {
      "sdk/buildtools/clang_format/script": None,
      "sdk/third_party/zlib": None
    },
    "custom_vars": {
      "download_android_deps": False,
      "download_reclient": False,
    },
  },
]
target_cpu = ["x64", "arm64", "arm", "riscv64"]
target_cpu_only = True
EOF

# gclient merges these bookkeeping files with the current configuration.  A
# sync done before the current configuration existed leaves entries that make
# gclient refuse to parse its own file ("duplicate key in dictionary"), so
# drop them and let gclient rewrite them.
rm -f -- "$WORKDIR/.gclient_entries" \
    "$WORKDIR/.gclient_previous_sync_commits" \
    "$WORKDIR/.gclient_previous_custom_vars"

echo "[+] Fetching Dart SDK ${DART_VERSION} ..."
(cd -- "$WORKDIR" && gclient sync --no-history --nohooks --shallow --verbose)
[[ -d "$WORKDIR/sdk" ]] || die "gclient sync did not create the sdk checkout"

REVISION=$(git -C "$WORKDIR/sdk" rev-parse HEAD)
# Upstream's own commit date, so the tarball is reproducible.
SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$WORKDIR/sdk" log -1 --format=%ct)}
[[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || die "invalid SOURCE_DATE_EPOCH: $SOURCE_DATE_EPOCH"

DIST="dart-sdk-${DART_VERSION}"
DIST_PATH="$WORKDIR/$DIST"
rm -rf -- "$DIST_PATH"

echo "[+] Creating pristine source tree ..."
# VCS metadata is intentionally kept: Dart's cross-compilation support needs
# it, so unlike a Debian orig tarball it must not be excluded here.
RSYNC_ARGS=(
    -a
    --exclude=.gclient_entries
    --exclude=.gclient_previous_sync_commits
    --exclude=.gclient_previous_custom_vars
    --exclude=__pycache__
    --exclude='*.pyc'
    --exclude=ChangeLog*
    --exclude=.build-id
    --exclude='*~'
    --exclude='.#*'
    --exclude='#*#'
)
for path in "${EXCLUDED_PATHS[@]}"; do
    RSYNC_ARGS+=("--exclude=/$path")
done
rsync "${RSYNC_ARGS[@]}" "$WORKDIR/sdk/" "$DIST_PATH/"

for path in "${SYMLINK_PATHS[@]}"; do
    rm -rf -- "$DIST_PATH/$path"
done

echo "[+] Removing ELF binaries (executables and shared libraries) ..."
python3 - "$DIST_PATH" <<'PY'
import os
import sys

root = sys.argv[1]
removed = []
for dirpath, _dirnames, filenames in os.walk(root):
    for name in filenames:
        path = os.path.join(dirpath, name)
        if os.path.islink(path):
            continue
        try:
            with open(path, 'rb') as stream:
                magic = stream.read(4)
        except OSError:
            continue
        if magic == b'\x7fELF':
            os.unlink(path)
            removed.append(os.path.relpath(path, root))

for path in removed:
    print('removed ELF: %s' % path)
print('removed %d ELF file(s)' % len(removed))

leftovers = []
for dirpath, _dirnames, filenames in os.walk(root):
    for name in filenames:
        path = os.path.join(dirpath, name)
        if os.path.islink(path):
            continue
        try:
            with open(path, 'rb') as stream:
                magic = stream.read(4)
        except OSError:
            continue
        if magic == b'\x7fELF':
            leftovers.append(os.path.relpath(path, root))
if leftovers:
    for path in leftovers:
        print('ELF binary survived: %s' % path, file=sys.stderr)
    sys.exit(1)
print('ELF check: no ELF files remain')
PY

echo "[+] Linking system tools ..."
for i in "${!SYMLINK_PATHS[@]}"; do
    link="$DIST_PATH/${SYMLINK_PATHS[$i]}"
    target="${SYMLINK_TARGETS[$i]}"
    mkdir -p -- "$(dirname -- "$link")"
    ln -sfn -- "$target" "$link"
    echo "linked ${SYMLINK_PATHS[$i]} -> $target"
done

echo "[+] Verifying repacked tree ..."

for path in "${EXCLUDED_PATHS[@]}"; do
    full="$DIST_PATH/$path"
    if [[ -L "$full" ]]; then
        die "excluded path is a symlink: $path"
    elif [[ -e "$full" && ! -d "$full" ]]; then
        die "excluded path survived: $path"
    elif [[ -d "$full" ]]; then
        # The only entries allowed under an excluded directory are the
        # system-tool symlinks recreated above (and their parent directories).
        while IFS= read -r -d '' entry; do
            rel=${entry#"$DIST_PATH"/}
            allowed=0
            for symlink in "${SYMLINK_PATHS[@]}"; do
                if [[ $rel == "$symlink" || $symlink == "$rel"/* ]]; then
                    allowed=1
                    break
                fi
            done
            [[ $allowed == 1 ]] || die "excluded content survived: $rel"
        done < <(find "$full" -mindepth 1 -print0)
    fi
done

for i in "${!SYMLINK_PATHS[@]}"; do
    link="$DIST_PATH/${SYMLINK_PATHS[$i]}"
    target="${SYMLINK_TARGETS[$i]}"
    [[ -L "$link" ]] || die "expected symlink missing: ${SYMLINK_PATHS[$i]}"
    [[ $(readlink -- "$link") == "$target" ]] \
        || die "wrong symlink target: ${SYMLINK_PATHS[$i]}"
done

if find "$DIST_PATH" \
    \( -name '*.pyc' -o -name __pycache__ -o -name 'ChangeLog*' \
       -o -name .build-id -o -name '*~' -o -name '.#*' -o -name '#*#' \) \
    -print -quit | grep -q .; then
    find "$DIST_PATH" \
        \( -name '*.pyc' -o -name __pycache__ -o -name 'ChangeLog*' \
           -o -name .build-id -o -name '*~' -o -name '.#*' -o -name '#*#' \) \
        -print >&2
    die "excluded content survived in the repacked tree"
fi

# A directory removed above may be the root of a package listed in the
# generated package config.  Prune entries that pointed into a removed
# directory; any other missing package would mean the tarball cannot build
# the SDK and is an error.
python3 - "$DIST_PATH" "${EXCLUDED_PATHS[@]}" <<'PY'
import json
import os
import sys

dist = sys.argv[1]
removed = [os.path.normpath(os.path.join(dist, path)) for path in sys.argv[2:]]
config = os.path.join(dist, '.dart_tool', 'package_config.json')
if not os.path.exists(config):
    sys.exit(0)

with open(config) as stream:
    data = json.load(stream)

def was_removed(path):
    for base in removed:
        if path == base or path.startswith(base + os.sep):
            return True
    return False

kept, pruned, missing = [], [], []
for package in data.get('packages', []):
    root = os.path.normpath(
        os.path.join(dist, '.dart_tool', package['rootUri']))
    if os.path.isdir(root) or os.path.islink(root):
        kept.append(package)
    elif was_removed(root):
        pruned.append(package)
    else:
        missing.append(package)

if missing:
    for package in missing:
        print('excluded a Dart package the build needs: %s (%s)'
              % (package['name'], package['rootUri']), file=sys.stderr)
    sys.exit(1)

if pruned:
    data['packages'] = kept
    with open(config, 'w') as stream:
        json.dump(data, stream, indent=2)
        stream.write('\n')
    for package in pruned:
        print('package config: pruned %s (%s)'
              % (package['name'], package['rootUri']))

print('package config: %d packages, all present' % len(kept))
PY

echo "[+] Creating reproducible tarball ..."
TARBALL="$SOURCE_DIR/dart-sdk-${DART_VERSION}.tar.zst"
rm -f -- "$TARBALL" "$TARBALL.sha256sum"
tar --create \
    --directory="$WORKDIR" \
    --sort=name \
    --owner=root:0 --group=root:0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" \
    --format=gnu \
    -- "$DIST" \
    | zstd --auto-threads=logical --ultra --long -22 -T0 -q -o "$TARBALL"

(cd -- "$SOURCE_DIR" \
    && sha256sum "dart-sdk-${DART_VERSION}.tar.zst" \
        > "dart-sdk-${DART_VERSION}.tar.zst.sha256sum")
SHA256=$(cut -d' ' -f1 "$TARBALL.sha256sum")

if [[ ${KEEP_WORKDIR:-0} != 1 ]]; then
    echo "[+] Cleaning up ..."
    rm -rf -- "$WORKDIR/depot_tools" \
        "$WORKDIR/sdk" \
        "$DIST_PATH" \
        "$WORKDIR/.cipd" \
        "$WORKDIR/_bad_scm"
    rm -f -- "$WORKDIR/.gclient" \
        "$WORKDIR/.gclient_entries" \
        "$WORKDIR/.gclient_previous_sync_commits" \
        "$WORKDIR/.gclient_previous_custom_vars"
    rmdir -- "$WORKDIR" 2>/dev/null || true
fi

cat <<EOF

Upstream tag : $DART_VERSION
Revision     : $REVISION
Tarball      : $TARBALL
sha256       : $SHA256

Done!
EOF
