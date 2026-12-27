#!/usr/bin/env bash
# Rebuilds gmaunmount for both branches (needs: mingw-w64  ->  apt install gcc-mingw-w64-i686 gcc-mingw-w64-x86-64)
set -e
cd "$(dirname "$0")"
mkdir -p out
for a in i686:win32 x86_64:win64; do
  cc=${a%%:*}; s=${a##*:}
  $cc-w64-mingw32-gcc -O2 -Wall -Wextra -fno-strict-aliasing -shared -s -static-libgcc \
      -o out/gmaunmount_$s.dll gmaunmount.c -Wl,--no-insert-timestamp
  cp out/gmaunmount_$s.dll out/gmsv_gmaunmount_$s.dll
  cp out/gmaunmount_$s.dll out/gmcl_gmaunmount_$s.dll
done
echo "built: out/gm{sv,cl}_gmaunmount_{win32,win64}.dll"
# Offline self-test against your real filesystem_stdio.dll files (Linux, needs gcc + gcc-multilib):
#   gcc -m32 -o t32 test_core.c && ./t32 /path/to/bin/filesystem_stdio.dll
#   gcc      -o t64 test_core.c && ./t64 /path/to/bin/win64/filesystem_stdio.dll
