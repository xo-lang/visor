#!/bin/sh
# Builds stand-ins for libvisorhv.dylib and libvisorui.dylib on Linux, so that the packages
# that link them compile there and their unit tests run. Every function ends the program
# with a message: a test that needs the Mac fails and does not pass by accident.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
[ "$(uname -s)" = Linux ] || { echo "linux-stubs.sh: only for Linux; use build.sh on a Mac" >&2; exit 1; }

stub() { # header, library
  src=$(mktemp -d)
  {
    printf '#include <stdio.h>\n#include <stdlib.h>\n'
    printf 'void visor_stub(void) { fputs("%s: only on a Mac\\n", stderr); abort(); }\n' "$(basename "$2")"
    sed -e 's|//.*||' "$1" | tr '\n' ' ' | tr ';{}' '\n\n\n' |
      sed -n 's/^[^(]*[ *]\([A-Za-z_][A-Za-z0-9_]*\) *(.*) *$/\1/p' | sort -u |
      sed 's/.*/void &(void) __attribute__((alias("visor_stub")));/'
  } > "$src/stub.c"
  n=$(grep -c alias "$src/stub.c")
  cc -shared -fPIC -w -Wl,-soname,"$2" -o "$2" "$src/stub.c"
  rm -rf "$src"
  echo "built $2 ($n stubs)"
}

stub "$root/hv/visor_hv.h" "$root/hv/libvisorhv.dylib"
stub "$root/ui/visor_ui.h" "$root/ui/libvisorui.dylib"
