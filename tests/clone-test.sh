#!/usr/bin/env bash
# Data that source files share (reflinks: cp, uv, ...) stays shared in the
# destination, btrfs to btrfs: checks what the destination shares (btrfs
# filesystem du), that every copy is exact, and that a copy cloned from an
# earlier copy that no longer matches still comes out right. Needs real root
# and btrfs: run it in the VM (tests/vm.sh tests/clone-test.sh).
set -uo pipefail
D=$(cd "$(dirname "$0")" && pwd)
F=${F:-$D/../target/release/fansync}
T=/tmp/fansync-clone
fail=0
pid=
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
# check NAME TEST [FILES...]: on failure, shows what the files store alone.
check() {
  if eval "$2"; then ok "$1"; else
    bad "$1"
    for f in "${@:3}"; do btrfs filesystem du --raw "$f" | tail -1 | sed 's/^/     /'; done
  fi
}
modprobe btrfs 2>/dev/null
umount -R "$T"/* 2>/dev/null; rm -rf "$T"; mkdir -p "$T"/{src,dst,ext}
truncate -s 2G "$T/s.img" "$T/d.img" "$T/e.img"
mkfs.btrfs -q -f "$T/s.img"; mkfs.btrfs -q -f "$T/d.img"; mkfs.ext4 -q -F "$T/e.img"
mount -o loop "$T/s.img" "$T/src"; mount -o loop "$T/d.img" "$T/dst"; mount -o loop "$T/e.img" "$T/ext"
trap '[[ -n $pid ]] && kill $pid 2>/dev/null; umount -R "$T"/* 2>/dev/null' EXIT
S=$T/src/data
btrfs -q subvolume create "$S"
(
  cd "$S" || exit 1
  mkdir abc
  head -c 8M /dev/urandom > abc/a.bin
  cp --reflink=always abc/a.bin abc/b.bin # a whole copy
  cp --reflink=always abc/a.bin abc/c.bin # a copy changed in the middle
  dd if=/dev/urandom of=abc/c.bin bs=1M seek=3 count=1 conv=notrunc status=none
  mkdir venv1
  python3 - venv1 << 'PY'
import os, sys
for i in range(40):  # small to large, with unaligned ends (and one under 4 KiB)
    open(f"{sys.argv[1]}/m{i}.so", "wb").write(os.urandom([5000, 20000, 100001, 300000][i % 4] + i if i else 3000))
PY
  cp -r --reflink=always venv1 venv2
  truncate -s 10M s1.img # sparse
  dd if=/dev/urandom of=s1.img bs=1M seek=2 count=1 conv=notrunc status=none
  dd if=/dev/urandom of=s1.img bs=1M seek=8 count=1 conv=notrunc status=none
  cp --reflink=always s1.img s2.img
  mkdir cache && head -c 2M /dev/urandom > cache/x.bin
  cp --reflink=always cache/x.bin w.bin # shares only with an excluded file
  mkdir z && btrfs property set z compression zstd
  seq 1 400000 > z/z1.txt && cp --reflink=always z/z1.txt z/z2.txt # compressed
  head -c 1M /dev/urandom > solo.bin
)
# Sharing with snapshots doesn't count: solo.bin's data is also used by a
# reflinked copy inside a snapshot, which isn't mirrored.
btrfs -q subvolume snapshot "$S" "$T/src/snap"
cp --reflink=always "$T/src/snap/solo.bin" "$T/src/snap/copy.bin"
sync
same() { python3 "$D/treecmp.py" "$1" "$2" --skip cache > /dev/null; }
excl() { sync; btrfs filesystem du --raw "$1" 2>/dev/null | awk 'END { print $2 }'; } # bytes stored only there
total() { sync; btrfs filesystem du -s --raw "$1" | awk 'END { print $1 }'; }
# What a directory's files store, counting data they share once. (Whether
# a file's data is "exclusive" is decided per extent, so it depends on the
# order the files were copied in; this doesn't.)
stored() { sync; btrfs filesystem du -s --raw "$1" | awk 'END { print $2 + $3 }'; }

"$F" --once --exclude=/cache/ "$S/" "$T/dst/data/" > "$T/log" 2>&1
O=$T/dst/data
check "exact copy" 'same "$S" "$O"'
check "a whole reflinked copy: shares all its data with the first" '[[ $(excl "$O/abc/a.bin") == 0 && $(excl "$O/abc/b.bin") == 0 ]]' "$O/abc/a.bin" "$O/abc/b.bin"
check "a copy changed in the middle: stores only that part" '[[ $(stored "$O/abc") == 9437184 ]]' "$O/abc/a.bin" "$O/abc/b.bin" "$O/abc/c.bin"
check "a copied directory: everything from 4 KiB up is shared" '[[ $(excl "$O/venv2") == 4096 && $(total "$O/venv2") -gt 4000000 ]]' "$O/venv2"
check "sparse files: shared, with their holes" \
  '[[ $(excl "$O/s2.img") == 0 && $(stat -c %b "$O/s2.img") == $(stat -c %b "$S/s2.img") ]]'
check "compressed source data: shared" '[[ $(excl "$O/z/z2.txt") == 0 ]]'
check "data shared only with an excluded file: copied" '[[ $(excl "$O/w.bin") == 2097152 ]]'
check "data shared only within a snapshot: copied" '[[ $(excl "$O/solo.bin") == 1048576 ]]'
check "the summary says how much was cloned" 'grep -qE "written, [0-9.]+ [KMG]iB cloned" "$T/log"'
sync
echo "     source $(btrfs filesystem du -s "$S" | tail -1 | awk '{ print $3 " stored for " $1 }'), destination $(btrfs filesystem du -s "$O" | tail -1 | awk '{ print $2 " + " $3 " stored for " $1 }')"

# The copy to clone from was changed behind fansync's back, keeping its
# size and mtime: the new copy still comes out exact.
dd if=/dev/zero of="$O/abc/a.bin" bs=1M seek=5 count=1 conv=notrunc status=none
touch -r "$S/abc/a.bin" "$O/abc/a.bin"
cp --reflink=always "$S/abc/a.bin" "$S/abc/d.bin"
"$F" --once -v --exclude=/cache/ "$S/" "$O/" > "$T/log2" 2>&1
check "cloned from a copy that no longer matches: still exact" 'cmp -s "$S/abc/d.bin" "$O/abc/d.bin"'
check "  ...and the difference was found and written" 'grep -q "differed from the source" "$T/log2"'
# Put that copy right again (it keeps its size and mtime, so fansync
# wouldn't).
dd if="$S/abc/a.bin" of="$O/abc/a.bin" bs=1M skip=5 seek=5 count=1 conv=notrunc status=none
touch -r "$S/abc/a.bin" "$O/abc/a.bin"

# While watching.
"$F" --settle 0.3 --exclude=/cache/ "$S/" "$O/" > "$T/log3" 2>&1 & pid=$!
for _ in $(seq 100); do grep -q "watching for changes" "$T/log3" && break; sleep 0.1; done
cp --reflink=always "$S/abc/b.bin" "$S/e.bin"
cp -r --reflink=always "$S/venv1" "$S/venv3"
for _ in $(seq 60); do [[ -e $O/venv3/m39.so ]] && cmp -s "$S/e.bin" "$O/e.bin" && break; sleep 0.5; done
sleep 1
check "while watching: new reflinked copies are shared" \
  'same "$S" "$O" && [[ $(excl "$O/e.bin") == 0 && $(excl "$O/venv3") == 4096 ]]' "$O/e.bin" "$O/venv3"
kill $pid; wait $pid 2>/dev/null; pid=

# Where the destination can't clone, and with --no-clone: plain copies.
# (ext4 can't store z/'s btrfs.compression attribute.)
"$F" --once --exclude=/cache/ --exclude=/z/ "$S/" "$T/ext/data/" > "$T/log4" 2>&1
check "ext4 destination: exact, nothing cloned, no errors" \
  'python3 "$D/treecmp.py" "$S" "$T/ext/data" --skip cache --skip z > /dev/null && ! grep -qE "cloned|error" "$T/log4"'
"$F" --once --no-clone --exclude=/cache/ "$S/" "$T/dst/plain/" > "$T/log5" 2>&1
check "--no-clone: exact, nothing shared" \
  'same "$S" "$T/dst/plain" && [[ $(excl "$T/dst/plain/abc/b.bin") == 8388608 ]] && ! grep -q cloned "$T/log5"'
grep -h "error" "$T"/log* | head -5
[[ $fail == 0 ]] && echo "all clone tests passed"
exit $fail
