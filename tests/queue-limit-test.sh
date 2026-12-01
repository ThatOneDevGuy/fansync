#!/usr/bin/env bash
# Bursts of changes beyond the limit on queued paths (set low here with
# FANSYNC_MAX_QUEUED): the busy pair's paths are merged into their
# directories, so nothing needs a full pass, and the other pair's queue is
# left alone. Covers changes piling up while a long pass runs, and a burst
# arriving while fansync waits for things to settle.
# Run as: unshare -Urm tests/queue-limit-test.sh (or as root)
set -uo pipefail
D=$(cd "$(dirname "$0")" && pwd)
F=${F:-$D/../target/release/fansync}
T=/tmp/fansync-queue
LIMIT=1000
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
umount -R "$T"/* 2>/dev/null; rm -rf "$T"; mkdir -p "$T"/{a,b,dst}
mount -t tmpfs -o size=3g a "$T/a"; mount -t tmpfs b "$T/b"; mount -t tmpfs -o size=3g d "$T/dst"
python3 - "$T/a" <<'PY'
import os, sys
for d in range(6):
    os.makedirs(f"{sys.argv[1]}/d{d}/deep/er")
    for i in range(300):
        open(f"{sys.argv[1]}/d{d}/f{i}", "w").write(str(i))
open(f"{sys.argv[1]}/d5/deep/er/x", "w").write("x")
PY
echo b > "$T/b/f"
cat > "$T/cfg.toml" <<EOF
delete = true
settle = 1
max_delay = 4
[[pair]]
name = "a"
src = "$T/a/"
dst = "$T/dst/a/"
[[pair]]
name = "b"
src = "$T/b/"
dst = "$T/dst/b/"
EOF
FANSYNC_MAX_QUEUED=$LIMIT "$F" --config "$T/cfg.toml" > "$T/log" 2>&1 & pid=$!
trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; umount -R "$T"/* 2>/dev/null' EXIT
for _ in $(seq 100); do grep -q "watching for changes" "$T/log" && break; sleep 0.1; done
start=$(wc -l < "$T/log")
synced() { # waits up to 60 s for both pairs to match
  for _ in $(seq 120); do
    python3 "$D/treecmp.py" "$T/a" "$T/dst/a" > /dev/null 2>&1 && python3 "$D/treecmp.py" "$T/b" "$T/dst/b" > /dev/null 2>&1 && return 0
    sleep 0.5
  done
  python3 "$D/treecmp.py" "$T/a" "$T/dst/a" | tail -3; return 1
}
# Creates, deletes and changes files in existing directories, a whole new
# tree, and one file deep down: about 12000 changed paths, at a pace the
# kernel's limited queue (in a user namespace) keeps up with.
burst() {
  python3 - "$T/a" "$1" "$T/b" <<'PY'
import os, sys, time
a, n, b = sys.argv[1:]
for d in range(4):
    for i in range(2000):
        open(f"{a}/d{d}/new{n}-{i}", "w").write(n)
        if i % 500 == 0:
            time.sleep(0.02)
    if d == 1:
        open(f"{b}/f", "w").write(n)  # the other pair: one change, mid-burst
for i in range(150):
    os.remove(f"{a}/d4/f{i}") if os.path.exists(f"{a}/d4/f{i}") else None
for i in range(150, 300):
    open(f"{a}/d4/f{i}", "a").write("more")
os.makedirs(f"{a}/tree{n}/x/y")
for i in range(2000):
    open(f"{a}/tree{n}/x/y/t{i}", "w").write("t")
os.chmod(f"{a}/d5/deep/er/x", 0o600 if n == "1" else 0o640)
PY
}
# 1. While a pass copies a big file, so the main thread isn't taking events.
head -c 2G /dev/zero > "$T/a/big"
sleep 1.2
burst 1
synced && ok "burst while a long pass runs: synced" || bad "burst while a long pass runs: not synced"
# 2. All at once, with the main thread waiting for things to settle.
burst 2
synced && ok "burst while waiting to settle: synced" || bad "burst while waiting to settle: not synced"
tail -n +$((start + 1)) "$T/log" > "$T/after"
if grep -q "full pass" "$T/after"; then bad "no full pass needed"; grep -E "full pass|warning" "$T/after" | head -4; else ok "no full pass needed"; fi
n=$(grep -c "merged" "$T/after")
[[ $n -gt 0 ]] && ok "paths were merged into directories ($n times)" || bad "paths were never merged into directories"
[[ $(grep -c "^[0-9:]* b: synced 1 changed paths" "$T/after") == 2 ]] && ok "the other pair's changes synced on their own" ||
  bad "the other pair's changes weren't synced on their own"
[[ $fail == 0 ]] && echo "all queue limit tests passed"
exit $fail
