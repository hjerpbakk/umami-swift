#!/bin/sh
# Turns the crash_frames of an error_app_crashed event into function names,
# files and lines.
#
#   scripts/symbolicate.sh <crash_image> "<crash_frames>"
#   scripts/symbolicate.sh path/to/App.app.dSYM "0x2963 0x26f7"
#
# With a UUID it finds the dSYM through Spotlight, which indexes the dSYMs in
# Xcode's archives. Set ARCH=x86_64 for a crash on an Intel Mac and
# ARCH=arm64_32 for an Apple Watch.
set -eu
[ $# -eq 2 ] || { echo "usage: $0 <crash_image UUID or dSYM path> \"<crash_frames>\"" >&2; exit 64; }

target=$1
if [ ! -e "$target" ]; then
    found=$(mdfind "com_apple_xcode_dsym_uuids == $target" | head -1)
    [ -n "$found" ] || { echo "No dSYM with UUID $target. Is the release archived on this Mac?" >&2; exit 1; }
    target=$found
fi

# Offsets are from the start of the binary. 64-bit apps link __TEXT at
# 0x100000000, 32-bit watch apps at 0x4000.
arch=${ARCH:-arm64}
load=0x100000000
[ "$arch" = arm64_32 ] && load=0x4000
addresses=""
for frame in $2; do
    addresses="$addresses $(printf '0x%x' $((load + frame)))"
done
exec atos -o "$target" -arch "$arch" -l $load $addresses
