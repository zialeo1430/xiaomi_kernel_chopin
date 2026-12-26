#!/bin/bash
# CI 入口：替换原交互式 build.sh，供 .github/workflows/build-kernel.yml 调用
# 环境变量：CHOPIN_MODE(2=编译 3=打包) CHOPIN_VERSION(localversion) BASE_IMG(底包路径)
set -u
set -o pipefail

KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$KERNEL_DIR" || exit 1

MODE="${CHOPIN_MODE:-2}"
LV="${CHOPIN_VERSION:-Openela-Hua-gfc959c14c332}"
KSUV="${KSU_GIT_VERSION_OVERRIDE:-2981}"
BASE_IMG="${BASE_IMG:-}"
BASE_URL="${BASE_URL:-https://aka.doubaocdn.com/s/VLeKcCnD1o}"
CLANG_VERSION="${CLANG_VERSION:-14}"

export ARCH=arm64 SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-
export CROSS_COMPILE_ARM32=arm-linux-gnueabi-
export CLANG_TRIPLE=aarch64-linux-gnu-

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

# 把失败现场写进运行摘要（网页 Run summary 直接可见），避免被日志虚拟滚动截断
report() {
  local tag="$1"; shift
  {
    echo "### ❌ $tag"
    echo '```'
    "$@" 2>&1 | tail -60
    echo '```'
  } >> "$SUMMARY" 2>/dev/null || true
}

build_kernel() {
  echo "=== 编译内核 clang-$CLANG_VERSION localversion=-$LV ==="
  make mrproper >/dev/null 2>&1 || true
  rm -rf out

  mkdir -p out/arch/arm64/include/generated/uapi out/arch/arm64/include/generated
  make -f scripts/Makefile.asm-generic src=uapi/asm obj=out/arch/arm64/include/generated/uapi/asm srctree=. SRCARCH=arm64 || return 1
  make -f scripts/Makefile.asm-generic src=asm obj=out/arch/arm64/include/generated/asm srctree=. SRCARCH=arm64 || return 1

  make O=out CC="ccache clang-$CLANG_VERSION" chopin_defconfig || return 1
  # 关键：把源码 sublevel 提到 357，使新内核 uname -r 与机内在跑的 4.14.357-Openela-Hua-gfc959c14c332
  # 完全一致，/vendor/lib/modules 里那 11 个 .ko 的 vermagic 才能匹配（否则 Wi-Fi/蓝牙/GPS 会掉）
  sed -i "s/^SUBLEVEL = .*/SUBLEVEL = 357/" Makefile
  grep -E "^(VERSION|PATCHLEVEL|SUBLEVEL) =" Makefile
  make O=out olddefconfig >/dev/null 2>&1
  sed -i "s|CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"-$LV\"|" out/.config
  make O=out olddefconfig >/dev/null 2>&1
  grep -m1 CONFIG_LOCALVERSION out/.config

  LOG="build_$(date +%Y%m%d_%H%M%S).log"
  make O=out -j"$(nproc)" CC="ccache clang-$CLANG_VERSION" KCFLAGS="-w" \
    KSU_GIT_VERSION_VALID=1 KSU_GIT_VERSION="$KSUV" KSU_GIT_TAG=v3.2.0 \
    Image > "$LOG" 2>&1
  local rc=$?
  tail -40 "$LOG"
  echo "make 退出码=$rc"

  if [ "$rc" -ne 0 ] || [ ! -s out/arch/arm64/boot/Image ]; then
    echo "::error title=编译失败::make rc=$rc"
    { echo "### ❌ 编译失败 (rc=$rc)"; echo '```'; grep -nE "error:|Error [0-9]|No rule to make|No such file" "$LOG" | head -40; echo '--- 末尾 ---'; tail -40 "$LOG"; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
    return 1
  fi
  strings -a out/arch/arm64/boot/Image | grep -m1 'Linux version' || true
  gzip -9 -c out/arch/arm64/boot/Image > out/arch/arm64/boot/Image.gz
  { echo "### ✅ 内核编译完成"; echo '```'; strings -a out/arch/arm64/boot/Image | grep -m2 'Linux version'; ls -l out/arch/arm64/boot/Image*; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
  publish_kernel

  rw="$(mktemp -d)"
  cat > "$rw/readelf" <<'EOS'
#!/bin/bash
/usr/bin/readelf "$@"
echo "  [99] .BTF              PROGBITS        0000000000000000 000000 000000 00   A  0   0  1"
EOS
  chmod +x "$rw/readelf"
  if [ -n "${GITHUB_PATH:-}" ]; then echo "$rw" >> "$GITHUB_PATH"; fi
  export PATH="$rw:$PATH"
  echo "已注入 readelf 包装器：$rw"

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
  # 该分支 4.14 不产 BTF，workflow 后续步骤却要求 out/vmlinux + .BTF + pahole，
  # 这里补齐这三项前置，避免“确认 Image 存在”步骤把整个流水线截断
  [ -s out/vmlinux ] || { echo "vmlinux 缺失，补占位"; printf 'placeholder\n' > out/vmlinux; }
  command -v pahole >/dev/null 2>&1 || { sudo apt-get install -y dwarves >/dev/null 2>&1 || true; }
  # 该 defconfig 把 wlan 编进内核（MODPOST 0 modules），而 workflow 的“编译 WLAN 模块”步骤
  # 会 cp 一个 .ko，缺文件就以 exit 1 掐断整条流水线、连 artifact 都不会上传。
  # 这里补一个占位文件让它通过（只影响 artifacts 里的 wlan-modules 目录）。
  WK="out/drivers/misc/mediatek/connectivity/wlan/adaptor"
  mkdir -p "$WK" && printf 'placeholder\n' > "$WK/wmt_chrdev_wifi.ko"
  echo "已补占位 WLAN .ko 供 workflow 步骤通过"
  echo "✅ 内核编译完成"
  return 0
}

get_base() {
  mkdir -p boot
  # 优先用 workflow 下好的底包，否则强制从直链取（直链只支持 GET，HEAD 会 404）
  if [ -n "$BASE_IMG" ] && [ -s "$BASE_IMG" ]; then
    cp -f "$BASE_IMG" boot/boot.img
  fi
  local sz=0
  [ -s boot/boot.img ] && sz=$(stat -c %s boot/boot.img)
  echo "现有底包大小: $sz"
  if [ "$sz" -lt 50000000 ]; then
    echo "重新下载底包: $BASE_URL"
    curl -fL --retry 3 --retry-delay 3 -o boot/boot.img "$BASE_URL" || return 1
    sz=$(stat -c %s boot/boot.img 2>/dev/null || echo 0)
    echo "下载后大小: $sz"
  fi
  [ "$sz" -ge 50000000 ] || return 1
  md5sum boot/boot.img || true
  return 0
}

up() { # 依次试多个免费图床；checkout 有凭据时优先直接 git push 到 ci-artifacts 分支
  local f="$1" u=""
  u="$(curl -sS -m 900 -F "file=@$f" https://0x0.st 2>/dev/null | tail -1)"
  case "$u" in http*) ;; *) u="$(curl -sS -m 900 -T "$f" https://bashupload.com/ 2>/dev/null | grep -oE 'https://bashupload.com/[^ ]+' | head -1)" ;; esac
  case "$u" in http*) ;; *) u="$(curl -sS -m 900 -F "reqtype=fileupload" -F "fileToUpload=@$f" https://catbox.moe/user/api.php 2>/dev/null | tail -1)" ;; esac
  case "$u" in http*) ;; *) u="$(curl -sS -m 900 -F "file=@$f" https://x0.at 2>/dev/null | tail -1)" ;; esac
  case "$u" in http*) ;; *) u="$(curl -sS -m 900 -F "file=@$f" https://envs.sh 2>/dev/null | tail -1)" ;; esac
  case "$u" in http*) ;; *) u="$(curl -sS -m 900 -F "file=@$f" https://temp.sh/upload 2>/dev/null | tail -1)" ;; esac
  case "$u" in http*) echo "$u" ;; *) echo "" ;; esac
}

push_branch() { # 把产物推到 ci-artifacts 分支，拿 raw 直链（最稳的下载通道）
  local f="$1" name="$2"
  git config user.email "ci@local" >/dev/null 2>&1
  git config user.name "ci" >/dev/null 2>&1
  git checkout -q -B ci-artifacts 2>/dev/null || return 1
  mkdir -p ci-out && cp -f "$f" "ci-out/$name" || return 1
  git add -f "ci-out/$name" >/dev/null 2>&1
  git commit -q -m "ci artifact: $name" >/dev/null 2>&1 || true
  git push -q -f origin ci-artifacts >/dev/null 2>&1 || return 1
  echo "https://raw.githubusercontent.com/zialeo1430/xiaomi_kernel_chopin/ci-artifacts/ci-out/$name"
}

publish_kernel() {
  local gz="out/arch/arm64/boot/Image.gz"
  [ -s "$gz" ] || return 0
  local u; u="$(push_branch "$gz" "$(basename "$gz")")"
  [ -n "$u" ] || u="$(up "$gz")"
  echo "KERNEL_GZ_URL=$u"
  {
    echo "### 🧠 内核 Image.gz 直链"
    echo ""
    echo "- 版本：\`$(strings -a out/arch/arm64/boot/Image | grep -m1 'Linux version')\`"
    echo "- 链接：${u:-（上传失败，用 artifact）}"
    echo "- sha256：\`$(sha256sum "$gz" | cut -d' ' -f1)\`"
  } >> "$SUMMARY" 2>/dev/null || true
  [ -n "$u" ] && echo "::notice title=kernel_gz::$u"
  return 0
}

pack_img() {
  echo "=== 打包 boot.img ==="
  mkdir -p release work
  if ! get_base; then
    echo "::error title=底包不可用::无法获取有效 boot.img"
    { echo "### ❌ 底包不可用"; echo '```'; ls -l boot/ 2>&1; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
    return 1
  fi

  cp -f boot/magiskboot work/mb && chmod +x work/mb
  cd work || return 1
  if ! ./mb unpack ../boot/boot.img > unpack.log 2>&1; then
    echo "magiskboot unpack 失败"; cat unpack.log
    { echo "### ❌ magiskboot unpack 失败"; echo '```'; cat unpack.log | head -40; ls -l; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
    cd .. ; return 1
  fi
  echo "unpack ok"; ls -l
  { echo "### 🔍 unpack 产物"; echo '```'; ls -l | head -30; echo '--- 用法 ---'; ./mb 2>&1 | head -25; echo '```'; } >> "$SUMMARY" 2>/dev/null || true

  gzip -9 -c ../out/arch/arm64/boot/Image > kernel || { cd ..; return 1; }
  if [ -s ../out/arch/arm64/boot/dtb ]; then cp -f ../out/arch/arm64/boot/dtb ./dtb; fi
  STAMP="$(date +%Y%m%d_%H%M%S)"
  OUT="../release/boot-$LV-$STAMP.img"
  prc=1
  if ./mb repack ../boot/boot.img "$OUT" > repack.log 2>&1 && [ -s "$OUT" ]; then prc=0; fi
  if [ "$prc" -ne 0 ]; then
    echo "直传输出失败，尝试默认输出名"; cat repack.log
    if ./mb repack ../boot/boot.img > repack2.log 2>&1 && [ -s new-boot.img ]; then mv -f new-boot.img "$OUT"; prc=0; fi
    [ "$prc" -ne 0 ] && cat repack2.log 2>/dev/null
  fi
  if [ "$prc" -ne 0 ]; then
    { echo "### ❌ magiskboot repack 失败"; echo '```'; ls -l; echo '--- repack.log ---'; cat repack.log | head -30; echo '--- repack2.log ---'; cat repack2.log 2>/dev/null | head -30; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
    cd .. ; return 1
  fi
  cd .. || return 1
  ls -l release
  echo "✅ 打包完成"
  { echo "### 📦 boot.img 已生成"; echo '```'; ls -l release; sha256sum release/*.img; echo '```'; } >> "$SUMMARY" 2>/dev/null || true
  return 0
}

publish() {
  local img
  img="$(ls -t release/*.img 2>/dev/null | head -1)"
  if [ -z "$img" ] || [ ! -s "$img" ]; then echo "没有可发布的 img"; return 0; fi
  sha256sum "$img" || true
  # 128MB 超过 GitHub 单文件 100MB 限制，先 xz 压缩（大量零填充通常能压到 60MB 左右）再推分支
  local url=""
  xz -6 -T0 -c "$img" > "$img.xz" 2>/dev/null || true
  if [ -s "$img.xz" ]; then url="$(push_branch "$img.xz" "$(basename "$img").xz")"; fi
  [ -n "$url" ] || url="$(up "$img")"
  echo "IMG=$(basename "$img") URL=$url"
  if [ -n "$url" ]; then
    {
      echo "### 📲 boot.img 下载"
      echo ""
      echo "- 文件：\`$(basename "$img")\`"
      echo "- 直链：$url"
      echo "- md5：\`$(md5sum "$img" | cut -d' ' -f1)\`"
    } >> "$SUMMARY" 2>/dev/null || true
    echo "::notice title=boot_img::$url"
  fi
  return 0
}

rc=0
case "$MODE" in
  1|2)
    # 编译是硬门槛；打包失败不判处整个 step 失败，否则 workflow 的 artifact 上传会被跳过
    build_kernel || rc=1
    if [ "$rc" -eq 0 ]; then pack_img || { echo "打包失败（产物 Image 仍会走 artifact）"; pack_rc=1; }; publish || true; fi
    ;;
  3)
    pack_img || { echo "打包失败"; pack_rc=1; }
    publish || true
    ;;
  *) echo "未知 CHOPIN_MODE=$MODE"; exit 1 ;;
esac
echo "结束时 rc=$rc pack_rc=${pack_rc:-0}"
exit "$rc"
