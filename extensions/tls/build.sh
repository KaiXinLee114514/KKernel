#!/bin/bash
# 构建 KKernel C 模块 TLS.BIN（内核加载到 0x00800000 执行）
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BEARSSL="${BEARSSL:-$HERE/bearssl}"
OUT="${OUT:-$ROOT/build}"
GCCINC="$(gcc -print-file-name=include)"
CFLAGS="-m32 -O2 -ffreestanding -fno-pic -fno-stack-protector -fno-asynchronous-unwind-tables -mno-sse -mno-sse2 -mno-mmx -mno-3dnow -march=i686 -nostdinc -isystem $GCCINC -isystem $HERE/kkinc -I$BEARSSL/inc -I$BEARSSL/src -DBR_AES_X86NI=0 -DBR_SSE2=0 -DBR_RDRAND=0 -DBR_USE_UNIX_TIME=0 -DBR_USE_WIN32_TIME=0 -DBR_USE_URANDOM=0 -DBR_USE_WIN32_RAND=0"
mkdir -p "$OUT"
echo "== 编译 crt0 / libc / tls_main / ca_anchors"
gcc -m32 -c "$HERE/crt0.S" -o "$OUT/tls_crt0.o"
gcc $CFLAGS -c "$HERE/kk_libc.c" -o "$OUT/tls_kk_libc.o"
gcc $CFLAGS -c "$HERE/tls_main.c" -o "$OUT/tls_main.o"
gcc $CFLAGS -c "$HERE/ca_anchors.c" -o "$OUT/tls_ca_anchors.o"
echo "== 编译 BearSSL ($(find "$BEARSSL/src" -name '*.c' | wc -l) 个 .c)"
mkdir -p "$OUT/bs"
find "$BEARSSL/src" -name '*.c' | while read -r f; do
  o="$OUT/bs/$(echo "${f#$BEARSSL/src/}" | tr '/' '_' | sed 's/\.c$/.o/')"
  [ -f "$o" ] && [ "$o" -nt "$f" ] && continue
  gcc $CFLAGS -c "$f" -o "$o" &
  [ "$(jobs -rp | wc -l)" -ge 8 ] && wait -n
done
wait
echo "== 链接"
ld -m elf_i386 -T "$HERE/link.ld" --gc-sections -e _start \
   "$OUT/tls_crt0.o" "$OUT/tls_kk_libc.o" "$OUT/tls_main.o" \
   "$OUT/tls_ca_anchors.o" "$OUT"/bs/*.o \
   -o "$OUT/tls.elf"
objcopy -O binary "$OUT/tls.elf" "$OUT/TLS.BIN"
printf '   TLS.BIN: %s 字节\n' "$(stat -c %s "$OUT/TLS.BIN")"
