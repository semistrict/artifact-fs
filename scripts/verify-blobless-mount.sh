#!/usr/bin/env bash
#
# End-to-end verification for issue #16: a fresh blobless-clone mount must
# expose real file sizes and content, so `git status` is clean and reads return
# the true bytes (not an empty 0-byte file).
#
# Requires FUSE (/dev/fuse) and network access to the remote. Builds the binary
# with `go` if available; otherwise set ARTIFACT_FS_BIN to a prebuilt binary
# (e.g. a cross-compiled one when running inside a VM without a Go toolchain).
#
# Overridable via env:
#   REPO_NAME, REPO_URL, REPO_BRANCH  -- repo to mount (default: a tiny repo)
#   ARTIFACT_FS_BIN                   -- prebuilt artifact-fs binary
set -euo pipefail

REPO_NAME="${REPO_NAME:-spoon-knife}"
REPO_URL="${REPO_URL:-https://github.com/octocat/Spoon-Knife.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
MOUNT_ROOT="$WORK/mnt"
MOUNT="$MOUNT_ROOT/$REPO_NAME"
export ARTIFACT_FS_ROOT="$WORK/state"
mkdir -p "$MOUNT_ROOT"

DAEMON_PID=""
cleanup() {
  [ -n "$DAEMON_PID" ] && kill "$DAEMON_PID" 2>/dev/null || true
  fusermount3 -u "$MOUNT" 2>/dev/null || fusermount -u "$MOUNT" 2>/dev/null || true
  [ -n "$DAEMON_PID" ] && wait "$DAEMON_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

if [ -n "${ARTIFACT_FS_BIN:-}" ]; then
  BIN="$ARTIFACT_FS_BIN"
elif command -v go >/dev/null 2>&1; then
  BIN="$WORK/artifact-fs"
  echo "building artifact-fs..."
  ( cd "$ROOT_DIR" && go build -o "$BIN" ./cmd/artifact-fs )
else
  echo "FAIL: no go toolchain and ARTIFACT_FS_BIN unset" >&2
  exit 1
fi

echo "==> add-repo $REPO_NAME ($REPO_URL @ $REPO_BRANCH)"
"$BIN" add-repo --name "$REPO_NAME" --remote "$REPO_URL" \
  --branch "$REPO_BRANCH" --mount-root "$MOUNT_ROOT"

echo "==> starting daemon"
"$BIN" daemon --root "$MOUNT_ROOT" &
DAEMON_PID=$!

echo "==> waiting for mount"
for _ in $(seq 1 60); do
  if [ -e "$MOUNT/.git" ]; then break; fi
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    echo "FAIL: daemon exited before mount appeared" >&2
    exit 1
  fi
  sleep 0.5
done
if [ ! -e "$MOUNT/.git" ]; then
  echo "FAIL: mount did not appear" >&2
  exit 1
fi

fail=0

# 1. git status must be clean. The bug made every blobless file show size 0,
#    which git read as an empty blob -> "modified" against HEAD.
echo "==> git status"
modified="$(git -C "$MOUNT" status --porcelain | wc -l | tr -d ' ')"
echo "    modified entries: $modified"
if [ "$modified" != "0" ]; then
  echo "FAIL: expected a clean tree, got $modified changed entries:" >&2
  git -C "$MOUNT" status --porcelain | head -20 >&2
  fail=1
fi

# 2. Every regular file's content must hash to the blob OID recorded in HEAD.
#    Catches empty/short reads that a size-0 stat would otherwise hide.
echo "==> content integrity (git hash-object vs HEAD tree)"
checked=0
while IFS= read -r f; do
  [ -z "$f" ] && continue
  [ -L "$MOUNT/$f" ] && continue
  [ -f "$MOUNT/$f" ] || continue
  want="$(git -C "$MOUNT" rev-parse "HEAD:$f")"
  got="$(git -C "$MOUNT" hash-object "$f")"
  if [ "$want" != "$got" ]; then
    echo "FAIL: content mismatch for $f (want $want got $got)" >&2
    fail=1
  fi
  checked=$((checked + 1))
done < <(git -C "$MOUNT" ls-files)
echo "    verified $checked files"
if [ "$checked" = "0" ]; then
  echo "FAIL: no files verified" >&2
  fail=1
fi

# 3. A known non-empty file must stat with a non-zero size.
echo "==> stat sizes are non-zero"
nonzero=0
while IFS= read -r f; do
  [ -z "$f" ] && continue
  [ -f "$MOUNT/$f" ] || continue
  sz="$(stat -c %s "$MOUNT/$f" 2>/dev/null || stat -f %z "$MOUNT/$f")"
  if [ "$sz" -gt 0 ]; then nonzero=$((nonzero + 1)); fi
done < <(git -C "$MOUNT" ls-files)
echo "    files with size > 0: $nonzero"
if [ "$nonzero" = "0" ]; then
  echo "FAIL: every file stat'd as 0 bytes" >&2
  fail=1
fi

if [ "$fail" = "0" ]; then
  echo "PASS: clean tree, $checked files content-verified, $nonzero non-empty"
else
  echo "RESULT: FAILED" >&2
fi
exit "$fail"
