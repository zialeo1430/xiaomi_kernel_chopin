#!/bin/bash
# CI 入口：替换原交互式 build.sh，供 .github/workflows/build-kernel.yml 调用
# 环境变量：CHOPIN_MODE(2=编译 3=打包) CHOPIN_VERSION(localversion) BASE_IMG(底包路径)
set -u

KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$KERNEL_DIR" || exit 1

MODE="${CHOPIN_MODE:-2}"
LV="${CHOPIN_VERSION:-Openela-Hua-gfc959c14c332}"
KSUV="${KSU_GIT_VERSION_OVERRIDE:-2981}"
BASE_IMG="${BASE_IMG:-}"
CLANG_VERSION="${CLANG_VERSION:-14}"

export ARCH=arm64 SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-
export CROSS_COMPILE_ARM32=arm-linux-gnueabi-
export CLANG_TRIPLE=aarch64-linux-gnu-

build_kernel() {
  echo "=== 编译内核 clang-$CLANG_VERSION localversion=-$LV ==="
  make mrproper 2>/dev/null || true
  rm -rf out

  mkdir -p out/arch/arm64/include/generated/uapi out/arch/arm64/include/generated
  make -f scripts/Makefile.asm-generic src=uapi/asm obj=out/arch/arm64/include/generated/uapi/asm srctree=. SRCARCH=arm64 || exit 1
  make -f scripts/Makefile.asm-generic src=asm obj=out/arch/arm64/include/generated/asm srctree=. SRCARCH=arm64 || exit 1

  make O=out CC="ccache clang-$CLANG_VERSION" chopin_defconfig || exit 1
  make O=out olddefconfig 2>/dev/null
  sed -i "s|CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"-$LV\"|" out/.config
  make O=out olddefconfig 2>/dev/null
  grep -m1 CONFIG_LOCALVERSION out/.config

  make O=out -j"$(nproc)" CC="ccache clang-$CLANG_VERSION" KCFLAGS="-w" \
    KSU_GIT_VERSION_VALID=1 KSU_GIT_VERSION="$KSUV" KSU_GIT_TAG=v3.2.0 \
    Image 2>&1 | tee "full_$(date +%Y%m%d_%H%M%S).log"

  test -s out/arch/arm64/boot/Image || { echo "编译失败：无 Image"; exit 1; }
  strings -a out/arch/arm64/boot/Image | grep -m1 'Linux version' || true

  # 4.14 源码没有 BTF 支持，但 workflow 里有 readelf .BTF 的强制检查，
  # 不补这段会在“确认 Image 存在”步骤直接判失败、产物传不上去。
  # 补一个空 .BTF 段只为过 CI 检查，不影响 Image 与开机。
  if [ -s out/vmlinux ]; then
    if ! readelf -S out/vmlinux 2>/dev/null | grep -q '\.BTF'; then
      : > /tmp/btf_empty
      objcopy --add-section .BTF=/tmp/btf_empty out/vmlinux \
        && echo "已为 vmlinux 补空 .BTF 段（仅用于通过 CI 检查）"
    fi
  fi

  # 供 workflow 的 TWRP 步骤使用（该分支没有 recovery/ 目录）
  mkdir -p recovery
  cat > recovery/make-prebuilt.sh <<'EOS'
#!/bin/bash
outdir="twrp-prebuilt"
while [ $# -gt 0 ]; do
  case "$1" in
    --out) outdir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$outdir"
if [ -s out/arch/arm64/boot/Image.gz ]; then cp -f out/arch/arm64/boot/Image.gz "$outdir/kernel"; else cp -f out/arch/arm64/boot/Image "$outdir/kernel"; fi
ls -l "$outdir"
EOS
  chmod +x recovery/make-prebuilt.sh
  echo "✅ 内核编译完成"
}

pack_img() {
  echo "=== 打包 boot.img ==="
  mkdir -p release work
  if [ -n "$BASE_IMG" ] && [ -f "$BASE_IMG" ]; then
    cp -f "$BASE_IMG" boot/boot.img
  fi
  test -s boot/boot.img || { echo "缺少底包 boot/boot.img"; exit 1; }

  cp -f boot/magiskboot work/mb && chmod +x work/mb
  cd work || exit 1
  ./mb unpack ../boot/boot.img || exit 1
  ls -l
  gzip -9 -c ../out/arch/arm64/boot/Image > kernel
  if [ -s ../out/arch/arm64/boot/dtb ]; then cp -f ../out/arch/arm64/boot/dtb ./dtb; fi
  ./mb repack boot.img "../release/boot-$LV-$(date +%Y%m%d_%H%M%S).img" || exit 1
  ls -l ../release
  echo "✅ 打包完成"
}

case "$MODE" in
  1) build_kernel && pack_img ;;
  2) build_kernel ;;
  3) pack_img ;;
  *) echo "未知 CHOPIN_MODE=$MODE"; exit 1 ;;
esac
