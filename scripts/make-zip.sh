#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Keep every built .ko as inert ZIP payload, outside AnyKernel3's modules/ namespace.
set -euo pipefail
BOOT=${1:?usage: make-zip.sh <boot.img> <out.zip>}
OUT=${2:?}
HERE=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$BOOT" ] || { echo "no such boot.img: $BOOT" >&2; exit 1; }
BOOT=$(readlink -f "$BOOT")
outdir=$(dirname "$OUT")
[ -d "$outdir" ] || { echo "no such output directory: $outdir" >&2; exit 1; }
OUT=$(cd "$outdir" && pwd)/$(basename "$OUT")
AK3_URL=https://github.com/osm0sis/AnyKernel3/archive/refs/heads/master.tar.gz
MAGISK_URL=https://github.com/topjohnwu/Magisk/releases/download/v31.0/Magisk-v31.0.apk
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
stage="$work/ak3"; mkdir -p "$stage"
curl -sfL "$AK3_URL" | tar -xz -C "$stage" --strip-components=1
rm -rf "$stage/.github" "$stage/README.md" "$stage/patch" "$stage/ramdisk"

# Do not use AK3's special modules/ directory: its module handler may install/prune it.
MODULES_SRC=${MODULES_SRC:-gki/bazel-bin}
[ -d "$MODULES_SRC" ] || { echo "ERROR: Module source directory not found: $MODULES_SRC" >&2; exit 1; }
MODULES_SRC=$(cd "$MODULES_SRC" && pwd)
mkdir -p "$stage/payload/modules"
: > "$stage/payload/modules.sha256"
module_count=0
while IFS= read -r -d '' module; do
    rel=${module#"$MODULES_SRC"/}
    install -D -m 0644 "$module" "$stage/payload/modules/$rel"
    (cd "$stage/payload/modules" && sha256sum "$rel") >> "$stage/payload/modules.sha256"
    module_count=$((module_count + 1))
done < <(find -L "$MODULES_SRC" -type f -name '*.ko' -print0)
[ "$module_count" -gt 0 ] || { echo "ERROR: No kernel modules found!" >&2; exit 1; }
for required in ath9k.ko ath9k_htc.ko ath9k_hw.ko ath9k_common.ko; do
    found=$(find "$stage/payload/modules" -type f -name "$required" -print -quit)
    [ -n "$found" ] || { echo "ERROR: required module $required was not built; refusing incomplete ZIP" >&2; exit 1; }
done
echo "Included $module_count modules; required ath9k modules verified."
cat > "$stage/payload/README.txt" <<'EOF'
All .ko files from the Kleaf build are preserved under payload/modules,
with relative build-output paths. This is deliberately outside AnyKernel3's
special modules/ directory, so AK3 will not install or prune these files.
This ZIP repacks only the kernel Image; it does NOT load the .ko files.
Check vermagic and dependencies against the running kernel before loading.
See modules.sha256 for integrity checks.
EOF

apk=${MAGISK_APK:-$work/magisk.apk}
[ -f "$apk" ] || curl -sfL "$MAGISK_URL" -o "$apk"
unzip -o -q "$apk" 'lib/arm64-v8a/libbusybox.so' 'lib/arm64-v8a/libmagiskboot.so' 'lib/x86_64/libmagiskboot.so' -d "$work/mg"
mv "$work/mg/lib/arm64-v8a/libbusybox.so" "$stage/tools/busybox"
mv "$work/mg/lib/arm64-v8a/libmagiskboot.so" "$stage/tools/magiskboot"
mbhost="$work/mg/lib/x86_64/libmagiskboot.so"
chmod 755 "$stage/tools/busybox" "$stage/tools/magiskboot" "$mbhost"
for pair in "busybox|$stage/tools/busybox" "magiskboot|$stage/tools/magiskboot"; do
    n=${pair%%|*}; f=${pair#*|}
    case "$(file -b "$f")" in *"ELF 64-bit"*aarch64*) ;; *) echo "$n is not arm64" >&2; exit 1;; esac
done
( cd "$work" && "$mbhost" unpack "$BOOT" >/dev/null 2>&1 ) || true
[ -f "$work/kernel" ] || { echo "no kernel extracted from $BOOT" >&2; exit 1; }
case "$(file -b "$work/kernel")" in *"ARM64 boot executable Image"*) ;; *) echo "extracted kernel is not arm64 Image" >&2; exit 1;; esac
cp "$work/kernel" "$stage/Image"
cp "$HERE/anykernel/anykernel.sh" "$stage/anykernel.sh"
isha=$(sha256sum "$stage/Image" | cut -d' ' -f1)
sed -i "s/^IMAGESHA=.*/IMAGESHA=$isha;/" "$stage/anykernel.sh"
grep -q "^IMAGESHA=$isha;" "$stage/anykernel.sh" || { echo "failed to stamp Image checksum" >&2; exit 1; }
python3 - "$stage" "$OUT" <<'PY'
import os, sys, zipfile
root, out = sys.argv[1], sys.argv[2]
files=[]
for dp,_,fns in os.walk(root):
    for fn in fns: files.append(os.path.relpath(os.path.join(dp,fn), root))
with zipfile.ZipFile(out,"w",zipfile.ZIP_DEFLATED,compresslevel=9) as z:
    for rel in sorted(files):
        full=os.path.join(root,rel)
        zi=zipfile.ZipInfo(rel, date_time=(2026,1,1,0,0,0))
        zi.external_attr=(os.stat(full).st_mode & 0xFFFF) << 16
        zi.compress_type=zipfile.ZIP_DEFLATED
        with open(full,'rb') as f: z.writestr(zi, f.read())
print(f"wrote {out} ({os.path.getsize(out):,} bytes)")
PY
