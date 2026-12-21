#!/bin/bash
# rebuild.sh - rebuild Bitkey's committed Android Rust libraries (libbdk.so, libactionproof.so, 4 ABIs each)
# with upstream's own recipe (`just vendor-libs`) and compare them with the committed files.
# Made for a GitHub arm64 macOS runner; also runs on Linux inside Bitkey's build image as a dry run.
# Works with macOS's bash 3.2. Publishes nothing: everything it makes goes to $OUT.
#
# LAYOUT=committed  folders as found in the committed files: repository at the /Users/<name>/.../wallet path
#                   read from the committed libactionproof.so, HOME=/Users/<name>, NDK at the recipe's default.
# LAYOUT=runner     the runner's own HOME and folders. Everything else is the same.
# LOCK=tag          the tag's Cargo.lock, as the recipe finds it.
# LOCK=older        older dependency versions than the tag's Cargo.lock, see lock_older(): the first Mac run and
#                   a test on Linux showed that the committed files were built before the lock file reached the
#                   tag's state. The library source stays the tag's.
# Both: Rust toolchain with the rust-src component (the committed files hold .../lib/rustlib/src/rust/library
#   paths), libactionproof.so built with Cargo's folder at <repo>/.hermit/rust and libbdk.so with
#   <repo>/app/.hermit/rust, as the committed files show (see build()).
set -uo pipefail

TAG="${TAG:-app/2026.19.0}"
LAYOUT="${LAYOUT:-committed}"
WORK="${WORK:-$PWD/work}"
OUT="${OUT:-$PWD/out}"
LOCK="${LOCK:-tag}"
OLD_COMMIT="${OLD_COMMIT:-9ffe62e8361f0a0270b9bf486c0dfc7814324a6a}"   # "Publish source 2026-11-02", the dump before the libraries changed
OLD_FROM="${OLD_FROM:-}"   # dry run only: a folder with that commit's Cargo.toml and Cargo.lock files
SRC_FROM="${SRC_FROM:-}"   # dry run only: an existing checkout (with the Git LFS files) to copy instead of cloning
REPO_URL="https://github.com/proto-at-block/bitkey.git"
CRATES="action-proof-ffi:libactionproof.so:root bdk-ffi:libbdk.so:app"   # crate:library:Cargo folder
ABIS="arm64-v8a armeabi-v7a x86 x86_64"
OS="$(uname -s)"
HERE="$(cd "$(dirname "$0")" && pwd)"
SUDO=sudo; [ "$(id -u)" != 0 ] || SUDO=""

say() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "[FAIL] $*" >&2; exit 1; }

case "$LAYOUT" in committed|runner) ;; *) die "LAYOUT must be committed or runner" ;; esac
case "$LOCK" in tag|older) ;; *) die "LOCK must be tag or older" ;; esac
mkdir -p "$WORK" "$OUT/logs" "$OUT/committed" "$OUT/rebuilt" || die "cannot create $WORK or $OUT"
WORK="$(cd "$WORK" && pwd)"; OUT="$(cd "$OUT" && pwd)"

# ---- 1. source at the tag, with the 8 committed libraries from Git LFS ----
SRC="$WORK/wallet"
[ ! -e "$SRC" ] || die "$SRC exists already"
if [ -n "$SRC_FROM" ]; then
  say "Copying the checkout from $SRC_FROM (dry run)"
  cp -a "$SRC_FROM" "$SRC" || die "copy failed"
else
  say "Cloning $REPO_URL at $TAG"
  GIT_LFS_SKIP_SMUDGE=1 git clone --quiet --depth 1 --branch "$TAG" "$REPO_URL" "$SRC" > "$OUT/logs/clone.log" 2>&1 || die "git clone failed (see logs/clone.log)"
  git -C "$SRC" lfs pull --include 'app/rust/bdk-ffi/libs/android/**,app/rust/action-proof-ffi/libs/android/**' >> "$OUT/logs/clone.log" 2>&1 || die "git lfs pull failed (see logs/clone.log)"
  git -C "$SRC" rev-parse HEAD > "$OUT/commit.txt"
fi
for cl in $CRATES; do
  c="$(echo "$cl" | cut -d: -f1)"; l="$(echo "$cl" | cut -d: -f2)"
  for a in $ABIS; do
    f="$SRC/app/rust/$c/libs/android/$a/$l"
    [ -f "$f" ] || die "committed file missing: app/rust/$c/libs/android/$a/$l"
    [ "$(wc -c < "$f" | tr -d ' ')" -gt 10000 ] || die "app/rust/$c/libs/android/$a/$l is still a Git LFS pointer"
    mkdir -p "$OUT/committed/$c/$a" && cp "$f" "$OUT/committed/$c/$a/$l" || die "cannot save the committed $l"
  done
done
say "Committed libraries saved (8 files)"

# ---- 2. folder layout ----
MASK=""
if [ "$LAYOUT" = committed ]; then
  # The repository path of the machine that built the committed files, read from libactionproof.so.
  REPO="$(python3 - "$OUT/committed/action-proof-ffi/arm64-v8a/libactionproof.so" <<'EOF'
import re, sys
d = open(sys.argv[1], 'rb').read()
m = re.search(rb'(/Users/[^/\x00]+/[\x21-\x7e]*?/wallet)/\.hermit/rust/registry/', d)
print(m.group(1).decode() if m else '')
EOF
)"
  # It becomes a folder made with sudo: accept only a plain path.
  echo "$REPO" | grep -Eq '^/Users/[A-Za-z0-9_-]+(/[A-Za-z0-9_.-]+)+/wallet$' || die "no usable /Users/... repository path in the committed libactionproof.so"
  case "$REPO" in */../*|*/./*) die "unexpected repository path in the committed libactionproof.so" ;; esac
  MASK="$(echo "$REPO" | cut -d/ -f3)"
  echo "::add-mask::$MASK"
  NEWHOME="/Users/$MASK"
  [ ! -e "$NEWHOME" ] || die "the home folder named in the committed file exists on this machine already"
  $SUDO mkdir -p "$(dirname "$REPO")" && $SUDO chown -R "$(id -u):$(id -g)" "$NEWHOME" || die "cannot create the folder layout"
  mv "$SRC" "$REPO" || die "cannot move the checkout"
  export HOME="$NEWHOME"
  say "Layout: repository and HOME as in the committed files (name masked)"
else
  REPO="$SRC"
  say "Layout: the runner's own folders ($REPO, HOME=$HOME)"
fi

# ---- 3. clean build environment: nothing of the runner's own Rust or NDK settings ----
unset CARGO_HOME RUSTUP_HOME RUSTUP_TOOLCHAIN RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER RUSTFLAGS CARGO_TARGET_DIR CARGO_BUILD_JOBS
unset ANDROID_NDK ANDROID_NDK_HOME ANDROID_NDK_ROOT ANDROID_NDK_LATEST_HOME HERMIT_STATE_DIR
PATH="$(echo "$PATH" | tr ':' '\n' | grep -v -E '/\.cargo/bin$|/\.rustup/' | paste -sd: -)"
export PATH

ndk_version="$(awk -F' = ' '/^android-ndk =/ {gsub(/"/, "", $2); print $2}' "$REPO/app/gradle/libs.versions.toml")"
toolchain="$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$REPO/app/rust/rust-toolchain.toml")"
[ -n "$ndk_version" ] && [ -n "$toolchain" ] || die "could not read the NDK or Rust version from the tag"
RUNNER_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ "$OS" = Darwin ] && [ "$LAYOUT" = committed ]; then
  unset ANDROID_HOME ANDROID_SDK_ROOT          # the recipe then takes its default, $HOME/Library/Android/sdk
  SDK="$HOME/Library/Android/sdk"
else
  SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
fi
[ -n "$SDK" ] || die "no Android SDK folder"
NDK="$SDK/ndk/$ndk_version"
if [ ! -d "$NDK/toolchains/llvm/prebuilt" ]; then
  say "Installing NDK $ndk_version into $SDK"
  sm="$RUNNER_SDK/cmdline-tools/latest/bin/sdkmanager"
  [ -x "$sm" ] || die "no sdkmanager at $sm"
  mkdir -p "$SDK"
  ( set +o pipefail; yes | "$sm" --sdk_root="$SDK" "ndk;$ndk_version" > "$OUT/logs/sdkmanager.log" 2>&1 )
  [ -d "$NDK/toolchains/llvm/prebuilt" ] || die "NDK $ndk_version was not installed (see logs/sdkmanager.log)"
fi
NDK_BIN="$(ls -d "$NDK"/toolchains/llvm/prebuilt/*/bin 2>/dev/null | head -n 1)"
[ -x "$NDK_BIN/llvm-objdump" ] || die "no llvm-objdump in the NDK"
say "NDK $ndk_version at $NDK, Rust $toolchain"

# ---- 4. Rust toolchain with rust-src ----
# Installed through a second Hermit state folder, so Hermit's own state stays as on a first use (see build()).
say "Installing Rust $toolchain with rust-src"
( export HERMIT_STATE_DIR="$WORK/hermit-pre"
  cd "$REPO" && . bin/activate-hermit && cd app/rust \
    && rustup toolchain install "$toolchain" --profile default -c rust-src --no-self-update ) > "$OUT/logs/toolchain.log" 2>&1 \
  || die "rustup toolchain install failed (see logs/toolchain.log)"

# ---- 5. the builds ----
hermit_state() { if [ "$OS" = Darwin ]; then echo "$HOME/Library/Caches/hermit"; else echo "${XDG_CACHE_HOME:-$HOME/.cache}/hermit"; fi; }
fresh() { # crate lib: all 4 Android files written since the stamp
  local a
  for a in $ABIS; do [ "$REPO/app/rust/$1/libs/android/$a/$2" -nt "$WORK/stamp-$1" ] || return 1; done
}
# lock_older CRATE: called before the recipe when LOCK=older. Writes what changed to $OUT/lock-CRATE.diff.
#   action-proof-ffi: every Cargo.toml and Cargo.lock under app/rust and core as in OLD_COMMIT (the manifests of
#     action-proof and action-proof-ffi are the same in both commits). Uses git only, so Hermit's state stays
#     as on a first use.
#   bdk-ffi: the tag's files again, then rustix 1.1.3 and bitflags 2.6.0, the versions of OLD_COMMIT's lock file.
#     The tag's rustix 1.1.6 does not allow bitflags 2.6.0, and bitflags is a dependency of rusqlite.
lock_older() {
  local c="$1" f
  if [ "$c" = action-proof-ffi ]; then
    if [ -n "$OLD_FROM" ]; then
      ( cd "$OLD_FROM" && find app/rust core -type f \( -name Cargo.toml -o -name Cargo.lock \) | sort ) > "$WORK/old.list"
    else
      git -C "$REPO" fetch --quiet --depth 1 origin "$OLD_COMMIT" > "$OUT/logs/lock-fetch.log" 2>&1 || die "cannot fetch $OLD_COMMIT (see logs/lock-fetch.log)"
      git -C "$REPO" ls-tree -r --name-only "$OLD_COMMIT" -- app/rust core | grep -E '(^|/)Cargo\.(toml|lock)$' \
        | grep -v '^app/rust/bdk-ffi/Cargo\.lock$' > "$WORK/old.list"
    fi
    [ "$(wc -l < "$WORK/old.list" | tr -d ' ')" -ge 20 ] || die "too few manifest files found for $OLD_COMMIT"
    while IFS= read -r f; do
      [ -f "$REPO/$f" ] || die "$f is not in the tag"
      mkdir -p "$WORK/tag-manifests/$(dirname "$f")" && cp "$REPO/$f" "$WORK/tag-manifests/$f" || die "cannot save the tag's $f"
      if [ -n "$OLD_FROM" ]; then cp "$OLD_FROM/$f" "$REPO/$f"; else git -C "$REPO" show "$OLD_COMMIT:$f" > "$REPO/$f"; fi || die "cannot write the older $f"
    done < "$WORK/old.list"
    say "Lock file and manifests of ${OLD_COMMIT:0:9} in place ($(wc -l < "$WORK/old.list" | tr -d ' ') files)"
  else
    [ -s "$WORK/old.list" ] || die "lock_older: action-proof-ffi must come first"
    while IFS= read -r f; do cp "$WORK/tag-manifests/$f" "$REPO/$f" || die "cannot restore the tag's $f"; done < "$WORK/old.list"
    ( cd "$REPO" && . bin/activate-hermit && cd app/rust \
        && cargo update -p rustix@1.1.6 --precise 1.1.3 && cargo update -p bitflags@2.9.4 --precise 2.6.0 ) > "$OUT/logs/lock-$c.log" 2>&1 \
      || { tail -n 15 "$OUT/logs/lock-$c.log"; die "cargo update failed (see logs/lock-$c.log)"; }
    say "Tag's lock file with rustix 1.1.3 and bitflags 2.6.0 in place"
  fi
  diff "$WORK/tag-manifests/app/rust/Cargo.lock" "$REPO/app/rust/Cargo.lock" > "$OUT/lock-$c.diff"
  [ -s "$OUT/lock-$c.diff" ] || die "the lock file did not change for $c"
}
# build CRATE LIB FOLDER
# Which folder Cargo uses is decided by Hermit, not by the recipe. app/bin is a link to ../bin, and the recipe
# activates the environment "app". While Hermit's Rust package is not unpacked yet, `cargo` is Hermit's stub,
# which resolves the link and runs Cargo with <repo>/.hermit/rust ("root"). Once the package is unpacked,
# `cargo` is found directly and uses <repo>/app/.hermit/rust ("app"). Tested on Linux in Bitkey's image.
build() {
  local c="$1" l="$2" folder="$3" rc t0
  if [ "$folder" = root ]; then
    rm -rf "$(hermit_state)"
  else
    ( cd "$REPO" && . bin/activate-hermit && cd app/rust && cargo --version ) > "$OUT/logs/prime-$c.log" 2>&1 \
      || say "note: priming Hermit's Rust package returned an error (see logs/prime-$c.log)"
  fi
  [ "$LOCK" != older ] || lock_older "$c"
  touch "$WORK/stamp-$c"; sleep 1; t0="$(date +%s)"
  say "just vendor-libs in app/rust/$c (Cargo folder wanted: $folder)"
  ( cd "$REPO" && . bin/activate-hermit && cd "app/rust/$c" && just vendor-libs ) > "$OUT/logs/vendor-$c.log" 2>&1; rc=$?
  echo "recipe: upstream's vendor-libs, exit $rc" > "$OUT/recipe-$c.txt"
  if ! fresh "$c" "$l"; then
    # The recipe also builds Apple and Linux libraries before and after the Android ones. If one of those
    # stops it early, run the same recipe with those two parts switched off.
    say "The recipe ended (exit $rc) without the 4 Android files; running it again with only the Android part"
    tail -n 15 "$OUT/logs/vendor-$c.log"
    sed 's/^  host_os="\$(uname -s)"$/  host_os="android-only"/' "$REPO/app/rust/$c/justfile" > "$REPO/app/rust/$c/justfile.android"
    ! cmp -s "$REPO/app/rust/$c/justfile" "$REPO/app/rust/$c/justfile.android" || die "could not switch off the Apple and Linux parts of the recipe"
    [ "$folder" != root ] || rm -rf "$(hermit_state)"
    touch "$WORK/stamp-$c"; sleep 1
    ( cd "$REPO" && . bin/activate-hermit && cd "app/rust/$c" && just -f justfile.android -d . vendor-libs ) > "$OUT/logs/vendor-$c-android.log" 2>&1; rc=$?
    echo "recipe: vendor-libs with the Apple and Linux parts switched off, exit $rc" > "$OUT/recipe-$c.txt"
    fresh "$c" "$l" || { tail -n 30 "$OUT/logs/vendor-$c-android.log"; die "no Android libraries from app/rust/$c"; }
  fi
  echo "seconds: $(( $(date +%s) - t0 ))" >> "$OUT/recipe-$c.txt"
  local a
  for a in $ABIS; do
    mkdir -p "$OUT/rebuilt/$c/$a" && cp "$REPO/app/rust/$c/libs/android/$a/$l" "$OUT/rebuilt/$c/$a/$l" || die "cannot save the rebuilt $l"
  done
  say "$c done: $(cat "$OUT/recipe-$c.txt" | tr '\n' ' ')"
}
T0="$(date +%s)"
for cl in $CRATES; do
  build "$(echo "$cl" | cut -d: -f1)" "$(echo "$cl" | cut -d: -f2)" "$(echo "$cl" | cut -d: -f3)"
done

# ---- 6. what ran ----
{
  echo "lock: $LOCK$([ "$LOCK" != older ] || echo " (action-proof-ffi: manifests and lock file of $OLD_COMMIT; bdk-ffi: tag's lock file with rustix 1.1.3 and bitflags 2.6.0)")"
  echo "layout: $LAYOUT; tag: $TAG; commit: $(cat "$OUT/commit.txt" 2>/dev/null || echo 'copied checkout')"
  echo "runner image: ${ImageOS:-not set} ${ImageVersion:-not set}; runner: ${RUNNER_NAME:-not set} ${RUNNER_ARCH:-}"
  echo "build seconds, both crates: $(( $(date +%s) - T0 ))"
  uname -a
  if [ "$OS" = Darwin ]; then sw_vers; xcodebuild -version; clang --version; sysctl -n machdep.cpu.brand_string hw.ncpu hw.memsize; fi
  ( cd "$REPO" && . bin/activate-hermit > /dev/null 2>&1 && cd app/rust && rustc -vV && cargo -V && rustup --version \
      && rustup component list --installed && just --version && hermit version )
  echo "NDK: $(grep -i Revision "$NDK/source.properties")"
  for cl in $CRATES; do c="$(echo "$cl" | cut -d: -f1)"; echo "$c: $(cat "$OUT/recipe-$c.txt" | tr '\n' ' ')"; done
} > "$OUT/env.txt" 2>&1

# ---- 7. compare, then take the folder name out of every text file ----
say "Comparing the rebuilt files with the committed ones"
python3 "$HERE/compare.py" "$OUT" "$NDK_BIN" "$REPO" || die "compare.py failed"
if [ -n "$MASK" ]; then
  python3 - "$OUT" "$MASK" <<'EOF'
import os, sys
out, name = sys.argv[1], sys.argv[2].encode()
for d, _, fs in os.walk(out):
    for f in fs:
        if f.endswith(('.log', '.txt', '.md', '.json', '.sha256')):
            p = os.path.join(d, f)
            b = open(p, 'rb').read()
            if name in b:
                open(p, 'wb').write(b.replace(name, b'NAME'))
EOF
fi
cat "$OUT/results.md"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || { echo "## $LAYOUT layout, lock: $LOCK"; cat "$OUT/results.md"; echo; echo '```'; cat "$OUT/env.txt"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
say "Done"
exit 0
