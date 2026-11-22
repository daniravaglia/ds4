#!/bin/sh
# Rewrite a model file sequentially on the drive (same bytes, new layout).
#
# With --ssd-streaming the engine reads experts from scattered offsets. A file
# written by a parallel downloader can be laid out so that each of those reads
# is several times slower than the drive allows; a plain sequential rewrite of
# the same bytes fixed that on the machine this was written on (~6 ms -> ~2 ms
# per expert read). The source is never modified or deleted.
#
# Usage: gguf-tools/seqcopy.sh [--no-verify] MODEL.gguf [COPY.gguf]
#        COPY defaults to MODEL with ".seqcopy.gguf" as extension, and must be
#        on the drive the model will be served from.

set -eu

verify=1
if [ "${1:-}" = "--no-verify" ]; then verify=0; shift; fi
if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi

src=$1
dst=${2:-${src%.gguf}.seqcopy.gguf}

[ -f "$src" ] || { echo "seqcopy: $src: not a file" >&2; exit 1; }
[ -e "$dst" ] && { echo "seqcopy: $dst already exists; not overwriting" >&2; exit 1; }

size=$(stat -c %s "$src")
avail=$(df --output=avail -B1 "$(dirname "$dst")" | tail -1 | tr -d ' ')
if [ "$avail" -lt "$size" ]; then
    echo "seqcopy: need $size bytes for the copy, only $avail free in $(dirname "$dst")" >&2
    exit 1
fi

extents() {
    command -v filefrag >/dev/null 2>&1 || return 0
    filefrag "$1" 2>/dev/null | sed 's/^/seqcopy: /' || true
}

extents "$src"
echo "seqcopy: copying $size bytes to $dst"

# Direct I/O in large blocks: the writes reach the filesystem in file order and
# the page cache is not filled with a second copy of the model.
trap 'echo "seqcopy: interrupted, removing partial $dst" >&2; rm -f "$dst"; exit 1' INT TERM
# On a filesystem with transparent compression (btrfs compress=...), compressed
# data is stored in 128 KiB extents, which defeats the purpose: switch it off
# for this file where the filesystem supports that (no root needed).
: > "$dst"
chattr +m "$dst" 2>/dev/null || true
if ! dd if="$src" of="$dst" bs=64M iflag=direct oflag=direct conv=fsync status=progress; then
    echo "seqcopy: copy failed, removing partial $dst" >&2
    rm -f "$dst"
    exit 1
fi
trap - INT TERM

if [ "$verify" = 1 ]; then
    echo "seqcopy: verifying (reads both files once)"
    if ! cmp "$src" "$dst"; then
        echo "seqcopy: copy differs from the source, removing $dst" >&2
        rm -f "$dst"
        exit 1
    fi
    echo "seqcopy: identical"
fi

extents "$dst"
echo "seqcopy: done. Pass this file to -m:"
echo "  $dst"
