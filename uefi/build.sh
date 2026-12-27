#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="${DIR}/GpuMuxSwitch.c"
OBJ="${DIR}/GpuMuxSwitch.o"
OUT="${DIR}/GpuMuxSwitch.efi"

clang -target x86_64-unknown-windows \
  -ffreestanding -fno-stack-protector -fshort-wchar -mno-red-zone \
  -mno-sse -mno-sse2 -fno-builtin -fno-asynchronous-unwind-tables -O2 -Wall -Wextra \
  -c "${SRC}" -o "${OBJ}"

/usr/bin/python3 "${DIR}/coff2efi.py" "${OBJ}" efi_main "${OUT}"
rm -f "${OBJ}"

file "${OUT}"
shasum -a 256 "${OUT}"
