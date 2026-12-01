#!/bin/bash
# Builds the synthetic guest module (out/main.nso) and runs nxnative's rewriter over it (out/rewritten/), on Windows (Git Bash + LLVM), Linux or macOS.
# Needs clang and ld.lld (LLVM 17+), Python 3 with capstone 5 and lz4, and nxnative fetched by scripts/fetch_nxnative.sh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
LLVM_BIN=${LLVM_BIN:-}; [ -z "$LLVM_BIN" ] && [ -d "/c/Program Files/LLVM/bin" ] && LLVM_BIN="/c/Program Files/LLVM/bin"
cc=${LLVM_BIN:+$LLVM_BIN/}clang; ld=${LLVM_BIN:+$LLVM_BIN/}ld.lld; objdump=${LLVM_BIN:+$LLVM_BIN/}llvm-objdump
PY=${PYTHON:-python3}
out=$here/out; rm -rf "$out"; mkdir -p "$out/rewritten"
cflags=(--target=aarch64-none-elf -march=armv8.2-a -O2 -fPIC -ffreestanding -fno-builtin -nostdlib -fno-stack-protector -fno-asynchronous-unwind-tables -Wall -Werror)
"$cc" "${cflags[@]}" -c "$here/crt0.S" -o "$out/crt0.o"
"$cc" "${cflags[@]}" -c "$here/guest.c" -o "$out/guest.o"
"$ld" -shared -T "$here/guest.ld" --hash-style=sysv -z now -z noexecstack --build-id=none -o "$out/main.elf" "$out/crt0.o" "$out/guest.o"
"$PY" "$here/elf2nso.py" "$out/main.elf" "$out/main.nso"
# Exports the host requires (dm/host/main.c req(...)) must be in .dynsym
dynsyms=$("$objdump" -T "$out/main.elf")
for s in _init_libc0 nnosInitialize _init_libc1 nninitInitializeSdkModule _ZN2nn2os11SetHostArgcEi _ZN2nn2os11SetHostArgvEPPc nninitStartup _init_libc2 nnMain; do
  grep -q " $s\$" <<< "$dynsyms" || { echo "export missing: $s"; exit 1; }
done
echo "all 9 boot exports present"
(cd "$root/nxnative/dm/tools" && "$PY" patch_nso.py "$out/main.nso" "$out/rewritten" main)
ls "$out/rewritten"
