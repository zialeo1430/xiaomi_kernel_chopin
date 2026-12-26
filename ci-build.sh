#!/usr/bin/env bash
# 自建 chopin 内核 + 打包 boot.img（Actions 用）
# 通过环境变量覆盖：LV=localversion KSUV=KSU提交数 BASE_URL=底包直链
set -euxo pipefail

LV="${LV:-Openela-Hua-gfc959c14c332}"
KSUV="${KSUV:-2981}"
BASE_URL="${BASE_URL:-https://aka.doubaocdn.com/s/VLeKcCnD1o}"

export ARCH=arm64 SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-
export CROSS_COMPILE_ARM32=arm-linux-gnueabi-
export CLANG_TRIPLE=aarch64-linux-gnu-

echo "=== 安装工具链 ==="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  clang-14 lld-14 llvm-14 \
  gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu \
  gcc-arm-linux-gnueabi binutils-arm-linux-gnueabi \
  build-essential flex bison libssl-dev libelf-dev \
  bc cpio rsync zip ccache python3

echo "=== 预生成 uapi 头 ==="
mkdir -p out/arch/arm64/include/generated/uapi out/arch/arm64/include/generated
make -f scripts/Makefile.asm-generic src=uapi/asm obj=out/arch/arm64/include/generated/uapi/asm srctree=. SRCARCH=arm64
make -f scripts/Makefile.asm-generic src=asm obj=out/arch/arm64/include/generated/asm srctree=. SRCARCH=arm64

echo "=== 配置 ==="
make O=out CC="ccache clang-14" chopin_defconfig
make O=out olddefconfig
sed -i "s|CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"-$LV\"|" out/.config
make O=out olddefconfig
grep -m1 CONFIG_LOCALVERSION out/.config

echo "=== 编译 Image ==="
make O=out -j"$(nproc)" CC="ccache clang-14" KCFLAGS="-w" \
  KSU_GIT_VERSION_VALID=1 KSU_GIT_VERSION="$KSUV" KSU_GIT_TAG=v3.2.0 \
  Image 2>&1 | tee full_build.log | tail -30

test -s out/arch/arm64/boot/Image
strings -a out/arch/arm64/boot/Image | grep -m1 'Linux version' || true
grep -m1 'KernelSU-Next version' full_build.log || true

echo "=== 打包 boot.img ==="
mkdir -p work release
curl -fL --retry 3 -o work/boot_base.img "$BASE_URL"
sha256sum work/boot_base.img
cp boot/magiskboot work/mb
chmod +x work/mb
cd work
cp boot_base.img boot.img
./mb unpack boot.img
ls -l
gzip -9 -c ../out/arch/arm64/boot/Image > kernel
if [ -s ../out/arch/arm64/boot/dtb ]; then cp ../out/arch/arm64/boot/dtb ./dtb; fi
./mb repack boot.img "../release/boot-$LV-$(date +%Y%m%d_%H%M%S).img"
ls -l ../release
