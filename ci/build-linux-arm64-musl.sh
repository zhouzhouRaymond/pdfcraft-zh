#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 从上游源码构建「简体中文」版 PdfCraft 的 Linux ARM64 musl 桌面应用包
# （便携 tar.gz：二进制 + 桌面集成 install.sh + 图标 + 许可证/改动声明）
#
# 由 Gitee Go 流水线 .workflow/zh-hans-linux-arm64-musl.yml 调用，也可本地运行。
# 逻辑移植自 GitHub Actions 的 Windows 工作流，去掉 Windows 专属步骤
# （WiX/MSI、右键菜单注册表、.ico 资源、安装目录页校验），新增：
#   - aarch64-unknown-linux-musl 交叉编译（zigbuild / musl-cross / native）
#   - musl 动态链接（GUI 运行期要 dlopen X11/Wayland/GL，全静态 musl 起不了窗口）
#   - Linux 桌面集成（.desktop + hicolor 图标 + 安装/卸载脚本）
#   - Gitee API v5 创建/更新 Release 并上传附件（替代 gh release）
#
# 依赖本仓库文件（与 Windows 工作流一致）：
#   overrides/cjk.patch  overrides/cursor.patch
#   overrides/fonts/<ZH_FONT_DIR>/{<ZH_FONT_FILE>,OFL.txt,simplified-chinese-manifest.txt}
#   overrides/icons/{hicolor-256-app.png,pdfcraft-document.svg(可选)}
#   overrides/zh-hans-补充译文.tsv(可选)  overrides/add-font-whitelist.py
#   tools/regen-patch.py  tools/draw-cjk-block.rs
# ---------------------------------------------------------------------------
set -euo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
BUILDER="$ROOT"; SRC="$ROOT/src"; FONTS="$ROOT/craft-fonts"; I18N="$ROOT/craft-i18n"
DIST="$ROOT/dist/release"; TMP="$ROOT/.ci-tmp"
mkdir -p "$DIST" "$TMP"

# ---- 参数（流水线 variables 注入；本地运行时用默认值） ----------------------
: "${UPSTREAM:=storytold/pdfcraft}"
: "${UPSTREAM_REF:=auto}"                 # auto=上游最新 Release；main=开发版；或 tag
: "${VERSION_SUFFIX:=zh.1}"
: "${MAKE_RELEASE:=true}"
: "${FORCE_BUILD:=false}"
: "${GIT_BASE:=https://github.com}"       # 可换镜像前缀，见 YAML 注释
: "${GH_API_BASE:=https://api.github.com}"
: "${TOOLCHAIN_METHOD:=zigbuild}"         # zigbuild | musl-cross | native
: "${MUSL_LINKAGE:=dynamic}"              # dynamic | static（static 仅供实验，GUI 会起不来）
: "${MUSL_CROSS_URL:=https://musl.cc/aarch64-linux-musl-cross.tgz}"
: "${PIP_INDEX:=https://pypi.tuna.tsinghua.edu.cn/simple}"
: "${STRIP_BINARY:=true}"
: "${CRAFT_FONTS_REPO:=storytold/craft-fonts}"
: "${CRAFT_FONTS_REF:=8dcdacd5153e64560d109541a47d806f26f048c0}"
: "${CRAFT_I18N_REPO:=storytold/craft-i18n}"
: "${CRAFT_I18N_CATALOG:=locales/zh-hans/pdfcraft.tsv}"
: "${ZH_CATALOG_LEGACY:=crates/ui-egui/src/i18n/zh-hans.tsv}"
: "${ZH_FONT_FAMILY:=HarmonyOS Sans SC}"
: "${ZH_FONT_DIR:=harmonyos-sans-sc}"
: "${ZH_FONT_FILE:=HarmonyOS_Sans_SC_Regular.ttf}"
: "${GITEE_TOKEN:=}"                      # 密钥参数：发 Release 用；留空则只上传制品库
: "${RELEASE_REPO:=}"                     # owner/repo；留空自动从 origin 解析
TARGET="aarch64-unknown-linux-musl"
ARCH_LABEL="linux-arm64-musl"

say()  { printf '%s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*"; }
die()  { printf '❌ %s\n' "$*" >&2; exit 1; }
skip() { # 与原工作流的 skip 一致：不产出正式包，但让流水线绿色结束
  say "⏭️  $1"
  printf '跳过原因：%s\n时间：%s\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DIST/SKIPPED.txt"
  exit 0
}
retry() { local n=0; until "$@"; do n=$((n+1)); [ "$n" -ge 3 ] && return 1; warn "重试 $n/3：$*"; sleep 5; done; }
fetch_text() { curl -fsSL --connect-timeout 20 --retry 3 "$1" 2>/dev/null || wget -qO- "$1" 2>/dev/null; }
clone_at() { # $1=owner/repo $2=ref(分支/tag/commit) $3=目录
  local url="$GIT_BASE/$1.git" ref="$2" dir="$3"
  rm -rf "$dir"
  if retry git clone --depth 1 --branch "$ref" "$url" "$dir"; then return 0; fi
  say "按分支/tag 浅克隆失败，改用 fetch $ref（可能是 commit SHA）"
  mkdir -p "$dir"; git -C "$dir" init -q; git -C "$dir" remote add origin "$url"
  retry git -C "$dir" fetch --depth 1 origin "$ref"
  git -C "$dir" checkout -q FETCH_HEAD
}

# ---- 1. 基础工具（build@gcc 镜像为 Ubuntu 20.04，缺啥补啥） ------------------
SUDO=""
if [ "$(id -u)" != "0" ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo -n"; fi
need_pkgs=0
for c in git python3 curl awk tar gzip sha256sum; do command -v "$c" >/dev/null 2>&1 || need_pkgs=1; done
if [ "$need_pkgs" = 1 ] && command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  if [ -w /etc/apt/sources.list ] || [ -n "$SUDO" ]; then
    $SUDO sed -i 's|//archive.ubuntu.com|//mirrors.aliyun.com|g; s|//security.ubuntu.com|//mirrors.aliyun.com|g' /etc/apt/sources.list 2>/dev/null || true
  fi
  $SUDO apt-get update -y || true
  $SUDO apt-get install -y --no-install-recommends \
    git curl wget ca-certificates python3 python3-pip pkg-config cmake make g++ binutils xz-utils || true
fi
command -v git >/dev/null 2>&1 || die "缺少 git"
command -v python3 >/dev/null 2>&1 || die "缺少 python3（补丁重生成与 JSON 解析需要）"

# ---- 2. 解析上游 ref / sha，校验简体中文词条 --------------------------------
REF="$UPSTREAM_REF"; REF_MODE="manual"
if [ "$REF" = "auto" ]; then
  REF_MODE="auto"
  REF="$(fetch_text "$GH_API_BASE/repos/$UPSTREAM/releases/latest" \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("tag_name",""))' 2>/dev/null || true)"
  [ -n "$REF" ] || skip "取不到上游最新 Release（无 Release 或网络受限），跳过"
  say "定时/跟版模式：上游最新 Release = $REF"
fi

SLUG="$RELEASE_REPO"
if [ -z "$SLUG" ]; then
  origin="$(git -C "$ROOT" remote get-url origin 2>/dev/null || true)"
  case "$origin" in *gitee.com*) SLUG="$(printf '%s' "$origin" | sed -E 's#^.*gitee\.com[:/]##; s#\.git$##')";; esac
fi
safe_ref="$(printf '%s' "$REF" | tr '/' '-')"
RELEASE_TAG="zh-hans-${safe_ref}-${ARCH_LABEL}"

gitee_release_body() {
  local u="https://gitee.com/api/v5/repos/$SLUG/releases/tags/$RELEASE_TAG"
  [ -n "$GITEE_TOKEN" ] && u="$u?access_token=$GITEE_TOKEN"
  fetch_text "$u" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("body",""))' 2>/dev/null || true
}
if [ "$REF_MODE" = auto ] && [ "$FORCE_BUILD" != true ] && [ -n "$SLUG" ]; then
  api_sha="$(fetch_text "$GH_API_BASE/repos/$UPSTREAM/commits/$REF" \
            | python3 -c 'import sys,json;print(json.load(sys.stdin).get("sha",""))' 2>/dev/null || true)"
  if [ -n "$api_sha" ]; then
    case "$(gitee_release_body)" in *"$api_sha"*) skip "上游 $REF ($api_sha) 已构建发布过，跳过（FORCE_BUILD=true 可强制）";; esac
  fi
fi

say "拉取上游源码：$UPSTREAM @ $REF"
clone_at "$UPSTREAM" "$REF" "$SRC"
SHA="$(git -C "$SRC" rev-parse HEAD)"; SHORT="${SHA:0:7}"
say "上游 commit：$SHA"
if [ "$REF_MODE" = auto ] && [ "$FORCE_BUILD" != true ] && [ -n "$SLUG" ]; then
  case "$(gitee_release_body)" in *"$SHA"*) skip "上游 $REF ($SHORT) 已构建发布过，跳过";; esac
fi

I18N_DIR=""
if [ -f "$SRC/craft-i18n.rev" ]; then
  i18n_rev="$(tr -d '[:space:]' < "$SRC/craft-i18n.rev")"
  say "上游锁定的 craft-i18n commit：$i18n_rev"
  clone_at "$CRAFT_I18N_REPO" "$i18n_rev" "$I18N"
  CATALOG="$I18N/$CRAFT_I18N_CATALOG"
  [ -s "$CATALOG" ] || skip "craft-i18n@$i18n_rev 不含 $CRAFT_I18N_CATALOG，构建出来仍是英文界面，跳过"
  I18N_DIR="$I18N"
elif [ -s "$SRC/$ZH_CATALOG_LEGACY" ]; then
  say "旧词条机制：使用上游仓库内 $ZH_CATALOG_LEGACY"
  CATALOG="$SRC/$ZH_CATALOG_LEGACY"
else
  skip "上游 $REF 不含简体中文词条，构建出来仍是英文界面，跳过"
fi

say "拉取 craft-fonts（中日韩字形，缺失会导致中文显示成方块）"
clone_at "$CRAFT_FONTS_REPO" "$CRAFT_FONTS_REF" "$FONTS"

# ---- 3. 应用「新增中文文字」与「软光标」修复补丁（打不上自动重生成） ----------
cjk_patch="$BUILDER/overrides/cjk.patch"
cursor_patch="$BUILDER/overrides/cursor.patch"
applied_patch="$TMP/cjk-applied.patch"; applied_cursor="$TMP/cursor-applied.patch"
[ -f "$cjk_patch" ] || die "本仓库缺少 $cjk_patch"
[ -f "$cursor_patch" ] || die "本仓库缺少 $cursor_patch"

soft=0
if [ -f "$SRC/crates/ui-egui/src/canvas/page_cursor.rs" ]; then soft=1
else warn "上游 $REF 已没有 page_cursor.rs（v0.23.0 起画布重构），跳过软光标补丁，只打中文输入修复"; fi

applied=0; ok=0
if git -C "$SRC" apply --check --ignore-whitespace "$cjk_patch"; then
  if [ "$soft" = 0 ] || git -C "$SRC" apply --check --ignore-whitespace "$cursor_patch"; then ok=1; fi
fi
if [ "$ok" = 1 ]; then
  git -C "$SRC" apply --ignore-whitespace "$cjk_patch"; cp "$cjk_patch" "$applied_patch"
  if [ "$soft" = 1 ]; then
    git -C "$SRC" apply --ignore-whitespace "$cursor_patch"; cp "$cursor_patch" "$applied_cursor"
    say "✅ 已应用仓库里的两个补丁（中文输入修复 + 高对比软光标）"
  else say "✅ 已应用仓库里的补丁（中文输入修复）"; fi
  applied=1
else
  warn "仓库里的补丁对不上当前上游源码，尝试自动重新生成"
  regen="$TMP/patchregen"; mkdir -p "$regen"
  cp "$BUILDER/tools/regen-patch.py" "$BUILDER/tools/draw-cjk-block.rs" "$regen/"
  if python3 "$regen/regen-patch.py" "$REF" --src "$SRC" --out "$regen/cjk.patch" --no-verify; then
    okr=0
    if git -C "$SRC" apply --check --ignore-whitespace "$regen/cjk.patch"; then
      if [ "$soft" = 0 ] || { [ -f "$regen/cursor.patch" ] && git -C "$SRC" apply --check --ignore-whitespace "$regen/cursor.patch"; }; then okr=1; fi
    fi
    if [ "$okr" = 1 ]; then
      git -C "$SRC" apply --ignore-whitespace "$regen/cjk.patch"
      cp "$regen/cjk.patch" "$applied_patch"; applied=1
      if [ "$soft" = 1 ] && [ -f "$regen/cursor.patch" ]; then
        git -C "$SRC" apply --ignore-whitespace "$regen/cursor.patch"; cp "$regen/cursor.patch" "$applied_cursor"
        say "✅ 已针对上游 $REF 自动重新生成并应用两个补丁（请把新补丁更新回仓库）"
      else say "✅ 已针对上游 $REF 自动重新生成并应用中文输入修复补丁（请把新补丁更新回仓库）"; fi
    else die "自动生成的补丁仍无法应用到上游源码"; fi
  else die "自动重新生成补丁失败——上游改动超出自动处理范围，需人工重新设计补丁（docs/维护指南.md §6.1）"; fi
fi
[ "$applied" = 1 ] || die "补丁没生效就没有发布意义，已中止构建"

grep -q "fn is_cjk" "$SRC/crates/edit/src/added/layout.rs" || die "补丁应用后未找到 is_cjk"
grep -q "set_startup_update_check(false)" "$SRC/apps/pdfcraft/src/main.rs" || die "启动更新检查仍是开启的"
grep -q "fn draw_cjk" "$SRC/crates/edit/src/added/draw.rs" || die "未找到 draw_cjk，新增文字仍会写成问号"
grep -q "zh-hans build patch" "$SRC/crates/edit/src/added/draw.rs" || die "补丁里没有修改声明（Apache-2.0 §4(b)）"
if [ "$soft" = 1 ]; then
  grep -q "fn paint_soft_cursor" "$SRC/crates/ui-egui/src/canvas/page_cursor.rs" || die "软光标补丁未生效"
  grep -q "PDFCRAFT_SOFT_CURSOR" "$SRC/crates/ui-egui/src/canvas/page_cursor.rs" || die "软光标缺少关闭开关"
fi
say "✅ 补丁校验全部通过"

# ---- 4. 图标（Linux 相关部分；.ico/右键菜单/安装界面为 Windows 专属，已移除） --
hicolor="$SRC/assets/app-icon/hicolor/256x256/apps/ai.storyteller.pdfcraft.png"
src_hicolor="$BUILDER/overrides/icons/hicolor-256-app.png"
if [ -f "$hicolor" ]; then
  [ -f "$src_hicolor" ] || die "本仓库缺少 $src_hicolor"
  cp "$src_hicolor" "$hicolor"; say "✅ 已替换窗口图标 PNG（编译期内嵌 + 桌面图标）"
else warn "上游没有 $hicolor，跳过窗口图标替换"; fi
if [ -f "$BUILDER/overrides/icons/pdfcraft-document.svg" ] && [ -f "$SRC/assets/app-icon/pdfcraft-document.svg" ]; then
  cp "$BUILDER/overrides/icons/pdfcraft-document.svg" "$SRC/assets/app-icon/pdfcraft-document.svg"
  say "✅ 已替换文档图标 svg"
fi

# ---- 5. 应用简体中文界面字体（与 Windows 工作流一致的防呆） --------------------
src_dir="$BUILDER/overrides/fonts/$ZH_FONT_DIR"; dst_dir="$FONTS/fonts/$ZH_FONT_DIR"
manifest="$FONTS/fonts/manifest.txt"
[ -d "$src_dir" ] || die "本仓库缺少字体目录 $src_dir"
[ -f "$src_dir/$ZH_FONT_FILE" ] || die "$src_dir 里缺少 $ZH_FONT_FILE"
[ -f "$src_dir/OFL.txt" ] || die "$src_dir 里缺少 OFL.txt（字体许可必须随包分发）"
[ -s "$manifest" ] || die "找不到字体清单 $manifest"
mkdir -p "$dst_dir"
cp "$src_dir/$ZH_FONT_FILE" "$dst_dir/"
cp "$src_dir/OFL.txt" "$dst_dir/OFL.txt"
cp "$src_dir/simplified-chinese-manifest.txt" "$FONTS/fonts/simplified-chinese-manifest.txt"

fsha="$(sha256sum "$dst_dir/$ZH_FONT_FILE" | cut -d' ' -f1)"
tmpm="$(mktemp)"
{
  grep '^[[:space:]]*#' "$manifest" || true
  grep -v '^[[:space:]]*#' "$manifest" | grep -v '^[[:space:]]*$' | awk -F' *[|] *' '$4 !~ /Hans/'
  # scripts 必须同时含 Jpan：PDF 文字替换的候选集按 covers("Jpan") 过滤，
  # 只写 Hans 的话简体独有字会报 "Japanese fallback font has no glyph for U+XXXX"
  printf '%s | Regular | fonts/%s/%s | Hans,Jpan,Latn | OFL-1.1 | fonts/%s/OFL.txt | %s | https://developer.huawei.com/consumer/cn/design/resource-V1\n' \
    "$ZH_FONT_FAMILY" "$ZH_FONT_DIR" "$ZH_FONT_FILE" "$ZH_FONT_DIR" "$fsha"
} > "$tmpm"
mv "$tmpm" "$manifest"
say "✅ 简中字体已替换为 $ZH_FONT_FAMILY（sha256 ${fsha:0:16}…，scripts 含 Jpan）"

# 第二道防呆：清单里必须恰好只有这一款 Hans 字体（混用会基线错位）
hans_list="$(grep -v '^[[:space:]]*#' "$manifest" | grep -v '^[[:space:]]*$' | awk -F' *[|] *' '$4 ~ /Hans/ { print $1 }')"
printf '%s\n' "$hans_list" | sed 's/^/  Hans 字体: /'
grep -qxF "$ZH_FONT_FAMILY" <<<"$hans_list" || die "清单里没有 $ZH_FONT_FAMILY，界面中文会显示成方块"
n="$(printf '%s\n' "$hans_list" | grep -c . || true)"
[ "$n" -eq 1 ] || die "清单里有 $n 款 Hans 字体，应恰好 1 款"
[ -s "$dst_dir/OFL.txt" ] || die "缺少字体许可协议 OFL.txt"
zh_scripts="$(grep -v '^[[:space:]]*#' "$manifest" | grep -v '^[[:space:]]*$' | awk -F' *[|] *' -v want="$ZH_FONT_FAMILY" '$1 == want { print $4 }')"
case ",$(printf '%s' "$zh_scripts" | tr -d ' ')," in
  *,Jpan,*) ;;
  *) die "$ZH_FONT_FAMILY 的 scripts 里没有 Jpan——往 PDF 里写简体中文仍会失败";;
esac

# 加入 CJK 全嵌入白名单（否则 >4MiB 的 CJK 字体被 build.rs 静默跳过）
wl_target="$SRC/crates/fonts/src/cjk_scripts.rs"; wl_script="$BUILDER/overrides/add-font-whitelist.py"
[ -f "$wl_target" ] || die "找不到 $wl_target"
[ -f "$wl_script" ] || die "找不到 $wl_script"
python3 "$wl_script" "$wl_target" "$ZH_FONT_FAMILY"
grep -q "\"$ZH_FONT_FAMILY\"" "$wl_target" || die "$ZH_FONT_FAMILY 未进入 CJK 全嵌入白名单"
say "✅ 已把 $ZH_FONT_FAMILY 加入 CJK 全嵌入白名单"

# 精简字体目录：只保留清单引用到的（避免把未分发字体的 OFL 也带进包里）
removed=0
for d in "$FONTS"/fonts/*/; do
  [ -d "$d" ] || continue
  name="$(basename "$d")"
  if grep -qF "fonts/$name/" "$manifest"; then say "  保留 $name"
  else rm -rf "$d"; say "  移除 $name（清单未引用）"; removed=$((removed+1)); fi
done
while IFS= read -r line; do
  f="$(printf '%s' "$line" | awk -F' *[|] *' '{print $3}')"
  if [ -n "$f" ] && [ ! -f "$FONTS/$f" ]; then die "清单引用的字体文件不存在：$FONTS/$f"; fi
done < <(grep -v '^[[:space:]]*#' "$manifest" | grep -v '^[[:space:]]*$')
say "✅ 字体目录精简完成（移除 $removed 个），清单引用文件全部就位"

# ---- 6. 校验中文词条 + 条件追加补充译文（整键精确比对，避免重复键） ------------
[ -s "$CATALOG" ] || die "缺少 $CATALOG，构建结果不会是中文"
say "中文词条行数：$(grep -c '' "$CATALOG")"
grep -q '菜单' "$CATALOG" || die "$CATALOG 看起来不含中文，已中止"
SUPP="$BUILDER/overrides/zh-hans-补充译文.tsv"
if [ -s "$SUPP" ]; then
  before="$(grep -c '' "$CATALOG")"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    ctx="$(printf '%s' "$line" | awk -F'\t' '{print $1}')"
    s="$(printf '%s' "$line" | awk -F'\t' '{print $2}')"
    found="$(awk -F'\t' -v c="$ctx" -v k="$s" '$1==c && $2==k {print "yes"; exit}' "$CATALOG")"
    [ "$found" = yes ] || printf '%s\n' "$line" >> "$CATALOG"
  done < "$SUPP"
  after="$(grep -c '' "$CATALOG")"
  say "补充译文：$before → $after 行（新增 $((after-before)) 条）"
fi

# ---- 7. 版本号 ---------------------------------------------------------------
base="$(grep -A5 '^\[workspace.package\]' "$SRC/Cargo.toml" | grep -m1 '^version' | sed 's/.*"\(.*\)".*/\1/')"
[ -n "$base" ] || die "无法从 Cargo.toml 读取版本号"
BUILD_VERSION="${base}-${VERSION_SUFFIX}"
export BUILD_VERSION PDFCRAFT_VERSION="$BUILD_VERSION" PDFCRAFT_BUILD_SHA="$SHA"
say "完整版本号：$BUILD_VERSION"

# ---- 8. Rust 工具链 + musl 交叉环境 ------------------------------------------
export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
export RUSTUP_DIST_SERVER="${RUSTUP_DIST_SERVER:-https://rsproxy.cn}"
export RUSTUP_UPDATE_ROOT="${RUSTUP_UPDATE_ROOT:-https://rsproxy.cn/rustup}"
if ! command -v rustup >/dev/null 2>&1; then
  say "安装 Rust（rsproxy.cn 加速）"
  retry bash -c 'curl -fsSL https://rsproxy.cn/rustup-init.sh | sh -s -- -y --profile minimal --default-toolchain stable'
fi
command -v cargo >/dev/null 2>&1 || die "cargo 不可用"
if [ ! -f "$HOME/.cargo/config.toml" ] && [ ! -f "$HOME/.cargo/config" ]; then
  mkdir -p "$HOME/.cargo"
  cat > "$HOME/.cargo/config.toml" <<'CARGO_EOF'
[source.crates-io]
replace-with = 'rsproxy-sparse'
[source.rsproxy-sparse]
registry = "sparse+https://rsproxy.cn/index/"
[registries.rsproxy]
index = "https://rsproxy.cn/crates.io-index"
[net]
git-fetch-with-cli = true
CARGO_EOF
fi
rustup target add "$TARGET"
export CARGO_NET_GIT_FETCH_WITH_CLI=true

BUILD_SUBCMD="build"
case "$TOOLCHAIN_METHOD" in
  zigbuild)
    python3 -m pip --version >/dev/null 2>&1 || die "缺少 pip（zigbuild 方案需要）"
    python3 -m pip install -i "$PIP_INDEX" ziglang cargo-zigbuild \
      || python3 -m pip install ziglang cargo-zigbuild \
      || cargo install cargo-zigbuild --locked
    cargo zigbuild --version >/dev/null || die "cargo-zigbuild 不可用"
    python3 -m ziglang version
    BUILD_SUBCMD="zigbuild"
    ;;
  musl-cross)
    tc="$ROOT/.toolchain"; mkdir -p "$tc"
    say "下载 musl 交叉工具链：$MUSL_CROSS_URL"
    retry curl -fL --connect-timeout 30 -o "$tc/musl-cross.tgz" "$MUSL_CROSS_URL"
    tar -xJf "$tc/musl-cross.tgz" -C "$tc"
    export PATH="$tc/aarch64-linux-musl-cross/bin:$PATH"
    export CC_aarch64_unknown_linux_musl=aarch64-linux-musl-gcc
    export AR_aarch64_unknown_linux_musl=aarch64-linux-musl-ar
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=aarch64-linux-musl-gcc
    aarch64-linux-musl-gcc --version | head -1
    ;;
  native)
    [ "$(uname -m)" = "aarch64" ] || die "native 方案只能在 ARM64 主机上用（当前 $(uname -m)）"
    [ -e /lib/ld-musl-aarch64.so.1 ] || warn "主机似乎不是 musl libc，产物可能不是 musl 版本"
    ;;
  *) die "未知 TOOLCHAIN_METHOD：$TOOLCHAIN_METHOD" ;;
esac

if [ "$MUSL_LINKAGE" = dynamic ]; then
  # GUI 必需：winit/glutin 运行期 dlopen X11/Wayland/libGL；全静态 musl 的 dlopen 是失效桩
  export RUSTFLAGS="${RUSTFLAGS:-} -C target-feature=-crt-static"
  say "musl 链接方式：动态（运行机需 /lib/ld-musl-aarch64.so.1，如 Alpine）"
else
  warn "musl 链接方式：全静态。静态 musl 无法 dlopen，GUI（X11/Wayland/GL）大概率起不来，仅供实验"
fi

# ---- 9. 编译 -----------------------------------------------------------------
PKG="$(awk -F'"' '/^name[[:space:]]*=/ {print $2; exit}' "$SRC/apps/pdfcraft/Cargo.toml")"
[ -n "$PKG" ] || PKG="pdfcraft"
export CRAFT_FONTS_DIR="$FONTS" CRAFT_FONTS_REQUIRED=1
if [ -n "$I18N_DIR" ]; then export CRAFT_I18N_DIR="$I18N_DIR" CRAFT_I18N_REQUIRED=1; fi
say "编译：cargo $BUILD_SUBCMD build --release --target $TARGET -p $PKG"
( cd "$SRC" && cargo $BUILD_SUBCMD build --release --target "$TARGET" -p "$PKG" )
BIN="$SRC/target/$TARGET/release/pdfcraft"
[ -f "$BIN" ] || BIN="$(find "$SRC/target/$TARGET/release" -maxdepth 1 -type f -name 'pdfcraft*' -perm -u+x | head -1)"
[ -n "$BIN" ] && [ -f "$BIN" ] || die "找不到编译出的 pdfcraft 二进制"

# ---- 10. 产物校验（内嵌字体 + Jpan + ELF 架构） -------------------------------
python3 - "$BIN" <<'PY' || die "产物不是 AArch64 ELF"
import sys, struct
d = open(sys.argv[1], 'rb').read(64)
assert d[:4] == b'\x7fELF', 'not ELF'
m = struct.unpack_from('<H', d, 18)[0]
print('ELF e_machine =', m, '(183=AArch64)')
sys.exit(0 if m == 183 else 1)
PY
say "检查二进制内嵌字体（$(du -h "$BIN" | cut -f1)）："
for f in "BIZ UDPGothic" "Shippori Mincho" "$ZH_FONT_FAMILY"; do
  if LC_ALL=C grep -a -q -F "$f" "$BIN"; then say "  ✅ $f"; else say "  ❌ $f"; fi
done
LC_ALL=C grep -a -q -F "$ZH_FONT_FAMILY" "$BIN" || die "二进制里没有嵌入 $ZH_FONT_FAMILY——界面中文会显示成方块，已中止发布"
gen="$(find "$SRC/target" -name craft_fonts.rs -path '*out*' -type f 2>/dev/null | head -1)"
if [ -z "$gen" ]; then warn "找不到编译期生成的 craft_fonts.rs，跳过 Jpan 复核"
else
  line="$(grep -F "$ZH_FONT_FAMILY" "$gen" | head -1)"
  case "$line" in
    *Jpan*) say "  ✅ 生成的字体定义含 Jpan → 可用于 PDF 文字替换" ;;
    *) die "$ZH_FONT_FAMILY 的脚本声明里没有 Jpan——往 PDF 里写简体中文仍会失败" ;;
  esac
fi
if [ "$MUSL_LINKAGE" = dynamic ]; then
  LC_ALL=C grep -a -q -F "ld-musl-aarch64.so.1" "$BIN" \
    && say "  ✅ 动态 musl 解释器就位（/lib/ld-musl-aarch64.so.1）" \
    || warn "二进制里没找到 musl 解释器字符串，请在目标机上用 ldd 复核"
fi
if [ "$STRIP_BINARY" = true ]; then
  cp "$BIN" "$TMP/pdfcraft.pre-strip"
  if strip --strip-unneeded "$BIN" 2>/dev/null && LC_ALL=C grep -a -q -F "$ZH_FONT_FAMILY" "$BIN"; then
    say "✅ 已 strip（$(du -h "$TMP/pdfcraft.pre-strip" | cut -f1) → $(du -h "$BIN" | cut -f1)），内嵌字体仍在"
  else cp "$TMP/pdfcraft.pre-strip" "$BIN"; warn "strip 失败或校验不过，保留未 strip 的二进制"; fi
fi

# ---- 11. 打包（便携 tar.gz + 桌面集成） ---------------------------------------
PKGNAME="pdfcraft-${BUILD_VERSION}-${ARCH_LABEL}"
STAGE="$TMP/pkg/$PKGNAME"
rm -rf "$TMP/pkg"; mkdir -p "$STAGE/licenses" "$STAGE/icons"
install -m755 "$BIN" "$STAGE/pdfcraft"
[ -d "$SRC/assets/app-icon/hicolor" ] && cp -r "$SRC/assets/app-icon/hicolor" "$STAGE/icons/hicolor"

cat > "$STAGE/run.sh" <<'RUN_EOF'
#!/bin/sh
# 便携运行：不安装，直接启动。PDFCRAFT_SOFT_CURSOR=0 可关闭高对比软光标。
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec "$DIR/pdfcraft" "$@"
RUN_EOF
chmod +x "$STAGE/run.sh"

cat > "$STAGE/ai.storyteller.pdfcraft.desktop" <<'DESKTOP_EOF'
[Desktop Entry]
Type=Application
Name=PdfCraft
Name[zh_CN]=PdfCraft PDF 编辑器
GenericName=PDF Editor
GenericName[zh_CN]=PDF 编辑器
Comment=Edit, merge and create PDF files
Comment[zh_CN]=编辑、合并与创建 PDF
Exec=pdfcraft %F
TryExec=pdfcraft
Icon=ai.storyteller.pdfcraft
Terminal=false
Categories=Office;Graphics;
MimeType=application/pdf;
StartupNotify=true
DESKTOP_EOF

cat > "$STAGE/install.sh" <<'INSTALL_EOF'
#!/bin/sh
# 桌面集成：root 装到 /opt + /usr/share；普通用户装到 ~/.local。
# 运行依赖（Alpine/musl 示例）：
#   apk add libx11 libxcb libxkbcommon libxcursor libxrandr libxi wayland-libs mesa-gl mesa-egl mesa-gles
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ "$(id -u)" = 0 ]; then
  APP=/opt/pdfcraft; DATA=/usr/share
else
  APP="$HOME/.local/opt/pdfcraft"; DATA="$HOME/.local/share"
fi
mkdir -p "$APP" "$DATA/applications"
cp -r "$DIR/." "$APP/"
sed -i "s|^Exec=.*|Exec=$APP/pdfcraft %F|; s|^TryExec=.*|TryExec=$APP/pdfcraft|" \
  "$APP/ai.storyteller.pdfcraft.desktop"
cp "$APP/ai.storyteller.pdfcraft.desktop" "$DATA/applications/"
if [ -d "$APP/icons/hicolor" ]; then
  mkdir -p "$DATA/icons"
  cp -r "$APP/icons/hicolor/." "$DATA/icons/hicolor/"
fi
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$DATA/applications" || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q "$DATA/icons/hicolor" || true
echo "✅ 已安装到 $APP（菜单项：$DATA/applications/ai.storyteller.pdfcraft.desktop）"
if command -v apk >/dev/null 2>&1; then
  echo "提示：若启动报缺库，请执行："
  echo "  apk add libx11 libxcb libxkbcommon libxcursor libxrandr libxi wayland-libs mesa-gl mesa-egl mesa-gles"
fi
echo "卸载：sh $APP/uninstall.sh"
INSTALL_EOF
chmod +x "$STAGE/install.sh"

cat > "$STAGE/uninstall.sh" <<'UNINSTALL_EOF'
#!/bin/sh
set -eu
if [ "$(id -u)" = 0 ]; then APP=/opt/pdfcraft; DATA=/usr/share
else APP="$HOME/.local/opt/pdfcraft"; DATA="$HOME/.local/share"; fi
rm -f "$DATA/applications/ai.storyteller.pdfcraft.desktop"
rm -rf "$APP"
echo "✅ 已卸载（hicolor 图标如不再需要可手动删除 ai.storyteller.pdfcraft.png）"
UNINSTALL_EOF
chmod +x "$STAGE/uninstall.sh"

# 许可证与字体许可（与上游 package.ps1 便携版行为对齐：OFL-<目录>.txt 逐目录随包）
for f in README.md LICENSE LICENSE-MIT LICENSE-APACHE NOTICE; do
  [ -f "$SRC/$f" ] && cp "$SRC/$f" "$STAGE/"
done
[ -s "$STAGE/LICENSE-MIT" ] || die "找不到上游 LICENSE-MIT——再分发必须随附许可证"
for d in "$FONTS"/fonts/*/; do
  [ -f "$d/OFL.txt" ] && cp "$d/OFL.txt" "$STAGE/OFL-$(basename "$d").txt"
done
[ -s "$STAGE/OFL-$ZH_FONT_DIR.txt" ] || die "包内缺少 OFL-$ZH_FONT_DIR.txt（字体许可必须随包分发）"

cat > "$STAGE/安装与运行说明.txt" <<'HELP_EOF'
PdfCraft 简体中文版 · Linux ARM64 (aarch64) · musl
====================================================
适用系统：ARM64 的 musl 发行版（Alpine / postmarketOS / Void-musl / Chimera 等）。
本包为动态链接 musl：运行机需有 /lib/ld-musl-aarch64.so.1（Alpine 自带）。
glibc 发行版（openEuler/Ubuntu/Debian 等）不能直接运行本包，请下载 glibc 版。

快速开始（Alpine 示例）：
  1) 安装图形运行库（X11/Wayland 会话必需，纯终端环境无法启动 GUI）：
     apk add libx11 libxcb libxkbcommon libxcursor libxrandr libxi \
             wayland-libs mesa-gl mesa-egl mesa-gles
  2) 解压后直接运行：  sh run.sh
  3) 集成到桌面菜单：  sh install.sh        （root 装 /opt，普通用户装 ~/.local）
     卸载：            sh uninstall.sh

界面语言：一般自动跟随系统；若为英文，进入 菜单 → 编辑 → 首选项 → 界面语言 → 简体中文。
软光标：白底页面上的高对比 I-beam/十字默认启用，PDFCRAFT_SOFT_CURSOR=0 可关闭。
本包为非官方构建：改动与许可见 licenses/UNOFFICIAL-BUILD-zh-CN.txt 及 licenses/*.patch。
HELP_EOF

# 改动声明（Apache-2.0 §4(b)）：动态头 + 静态双语正文
{
  printf '源码：storytold/pdfcraft @ %s (%s)\n' "$REF" "$SHA"
  printf '目标：%s（%s 链接，工具链 %s）\n' "$TARGET" "$MUSL_LINKAGE" "$TOOLCHAIN_METHOD"
  printf '版本：%s\n构建时间：%s\n\n' "$BUILD_VERSION" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$STAGE/licenses/UNOFFICIAL-BUILD-zh-CN.txt"
cat >> "$STAGE/licenses/UNOFFICIAL-BUILD-zh-CN.txt" <<'NOTICE_EOF'
这是基于 PdfCraft 的【非官方】简体中文构建，不是官方发布。
程序主体为原作者 "ArtCraft Team and the PdfCraft contributors" 的作品，
采用 MIT OR Apache-2.0 双许可（全文见包根目录 LICENSE-MIT / LICENSE-APACHE，
版权、商标与第三方组件声明见 NOTICE）。

★ 本构建【修改了程序源码】。按 Apache-2.0 第 4(b) 条，每个被修改的源文件都带
  "zh-hans build patch" 字样的显著声明；licenses/cjk.patch（及如有的 cursor.patch）
  是完整改动补丁，可直接与上游源码比对。

修改的源文件（相对上游）：
  crates/edit/src/text.rs
      fallback 模块由 mod 改为 pub(crate)，让 Type 3 回退字体能被 added 模块使用。
  crates/edit/src/text/fallback.rs
      放开 type3_font / type3_encode / Type3Run 及其字段、Type3Fallback::widths 可见性。
  crates/edit/src/added/layout.rs
      新增 is_cjk() / cjk_has()；first_undrawable() 增加 CJK 分支（此前中文一律被判
      「画不出来」并阻止提交）。
  crates/edit/src/added/draw.rs
      新增 draw_cjk()：含中文的新增文字用 Type 3 回退字体绘制（此前写成 '?'），
      带 ToUnicode 映射，复制/搜索中文仍可用。
  apps/pdfcraft/src/main.rs
      set_startup_update_check(true) → false：启动时不再联网查新版本。
  crates/ui-egui/src/canvas/page_cursor.rs（仅上游仍有此文件时）
      新增高对比软光标（白晕黑线），PDFCRAFT_SOFT_CURSOR=0 可退回系统光标。

修改的构建配置（不含源码）：
  1) 界面简中字体嵌入 HarmonyOS Sans SC，清单脚本声明 Hans,Jpan,Latn，
     同时参与 PDF 内文字替换；并加入 CJK 全嵌入白名单。
  2) 界面词条补充本仓库自有译文。
  3) 替换窗口/文档图标（PNG/SVG）。
  4) Linux 打包为本仓库自制（便携 tar.gz + .desktop + 安装脚本），非上游打包产物。

----------------------------------------------------------------------
This is an UNOFFICIAL Simplified-Chinese build of PdfCraft for Linux ARM64 (musl).
The application is the work of "ArtCraft Team and the PdfCraft contributors",
licensed under MIT OR Apache-2.0 (see LICENSE-MIT / LICENSE-APACHE; third-party
notices in NOTICE). THIS BUILD MODIFIES THE PROGRAM SOURCE: every modified file
carries a prominent "zh-hans build patch" notice; the complete patches are in
licenses/ (cjk.patch, and cursor.patch when applicable). Changes: CJK added-text
layout/draw fixes (Type 3 fallback with ToUnicode), startup update check disabled,
optional high-contrast soft cursor; build-config changes: embedded HarmonyOS Sans
SC (Hans,Jpan,Latn, whole-CJK whitelist), extra zh-hans translations, replaced
icons, and a custom Linux portable packaging. Third-party automated build; not
affiliated with or endorsed by the original authors. Not code-signed.
NOTICE_EOF
[ -f "$applied_patch" ] && cp "$applied_patch" "$STAGE/licenses/cjk.patch"
[ -f "$applied_cursor" ] && cp "$applied_cursor" "$STAGE/licenses/cursor.patch"

{
  printf '上游: %s @ %s\ncommit: %s\n版本: %s\n目标: %s\nmusl链接: %s\n工具链: %s\n时间: %s\n' \
    "$UPSTREAM" "$REF" "$SHA" "$BUILD_VERSION" "$TARGET" "$MUSL_LINKAGE" "$TOOLCHAIN_METHOD" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$STAGE/licenses/BUILD-INFO.txt"
( cd "$STAGE" && sha256sum pdfcraft OFL-*.txt licenses/* > sha256sums.txt )

tar --owner=0 --group=0 -czf "$DIST/$PKGNAME.tar.gz" -C "$TMP/pkg" "$PKGNAME"

# Release 附件用的独立 licenses 目录（与 Windows 工作流一致）
rm -rf "$DIST/licenses"; mkdir -p "$DIST/licenses"
for f in LICENSE LICENSE-MIT LICENSE-APACHE NOTICE; do
  [ -f "$SRC/$f" ] && cp "$SRC/$f" "$DIST/licenses/$f.txt"
done
[ -s "$DIST/licenses/LICENSE-MIT.txt" ] || die "再分发必须随附 LICENSE-MIT"
cp "$STAGE/licenses/"* "$DIST/licenses/"
cp "$STAGE/licenses/BUILD-INFO.txt" "$DIST/BUILD-INFO.txt"
( cd "$DIST" && sha256sum ./*.tar.gz > SHA256SUMS.txt )
say "✅ 打包完成："; ls -la "$DIST" "$DIST/licenses"

# ---- 12. 创建/更新 Gitee Release（API v5；无 token 则只保留制品库） ------------
gitee_release() {
  [ "$MAKE_RELEASE" = true ] || { say "MAKE_RELEASE=false，跳过 Release"; return 0; }
  [ -n "$GITEE_TOKEN" ] || { warn "未配置 GITEE_TOKEN（密钥参数），跳过 Release；请到流水线制品库下载"; return 0; }
  [ -n "$SLUG" ] || { warn "无法识别 Gitee 仓库 slug，跳过 Release"; return 0; }
  local api="https://gitee.com/api/v5/repos/$SLUG"
  local title="PdfCraft 简体中文版 ${BUILD_VERSION} (${SHORT}) · Linux arm64 musl · 非官方构建"
  local notes="$TMP/release-notes.md"
  {
    printf 'PdfCraft 简体中文版（Linux ARM64 / musl）\n\n'
    printf '> ⚠️ **非官方构建** —— 第三方自动构建，与原项目作者无隶属、赞助或背书关系。\n'
    printf '> 程序采用 MIT OR Apache-2.0 双许可，**本构建修改了程序源码**（中文输入绘制/判定、\n'
    printf '> 关闭启动联网更新检查），改动文件均带 zh-hans build patch 声明，完整补丁见附件。\n\n'
    printf -- '- 源码：%s @ %s\n- commit：%s\n- 版本：%s\n' "$UPSTREAM" "$REF" "$SHA" "$BUILD_VERSION"
    printf -- '- 目标：%s（%s 链接 musl；界面简中字体 %s 已编译进程序）\n\n' "$TARGET" "$MUSL_LINKAGE" "$ZH_FONT_FAMILY"
  } > "$notes"
  cat >> "$notes" <<'NOTES_EOF'
## 运行方法（Alpine / musl 发行版）

```sh
apk add libx11 libxcb libxkbcommon libxcursor libxrandr libxi wayland-libs mesa-gl mesa-egl mesa-gles
tar xzf pdfcraft-*-linux-arm64-musl.tar.gz && cd pdfcraft-*-linux-arm64-musl
sh run.sh          # 便携运行
sh install.sh      # 可选：集成到桌面菜单（卸载 sh uninstall.sh）
```

- 仅适用于 **musl** 系统（需 /lib/ld-musl-aarch64.so.1）；glibc 系统请用 glibc 版。
- 需要 X11/Wayland 图形会话；界面语言自动跟随系统，也可在 首选项 → 界面语言 选简体中文。
- 白底页面高对比软光标默认启用，PDFCRAFT_SOFT_CURSOR=0 可关闭。
- 「帮助 → 检查更新」指向官方发布页（英文包），**下载请回到本仓库 Releases/制品库**。

## 许可证、署名与改动声明

| 附件 | 内容 |
|---|---|
| LICENSE-MIT.txt / LICENSE-APACHE.txt | 上游许可证全文 |
| NOTICE.txt | 上游版权、商标与第三方组件声明 |
| UNOFFICIAL-BUILD-zh-CN.txt | 本构建改动说明（非官方声明） |
| cjk.patch（及如有的 cursor.patch） | 本次实际使用的源码补丁 |

**字体署名**：本软件使用 HarmonyOS Sans 字体，由 Huawei Device Co., Ltd. 授权、
未经修改地随包分发，许可全文见包内 OFL-harmonyos-sans-sc.txt。
HarmonyOS Sans fonts are licensed from Huawei Device Co., Ltd.
NOTES_EOF

  local rid
  rid="$(fetch_text "$api/releases/tags/$RELEASE_TAG?access_token=$GITEE_TOKEN" \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("id",""))' 2>/dev/null || true)"
  if [ -n "$rid" ]; then
    say "Release $RELEASE_TAG 已存在，刷新说明并覆盖同名附件"
    curl -fsS -X PATCH "$api/releases/$rid" \
      --data-urlencode "access_token=$GITEE_TOKEN" --data-urlencode "tag_name=$RELEASE_TAG" \
      --data-urlencode "name=$title" --data-urlencode "body@$notes" >/dev/null
    fetch_text "$api/releases/$rid/attach_files?access_token=$GITEE_TOKEN" \
      | python3 -c 'import sys,json
for f in json.load(sys.stdin): print(f["id"], f["name"])' > "$TMP/old-attachments.txt" 2>/dev/null || true
  else
    rid="$(curl -fsS -X POST "$api/releases" \
      --data-urlencode "access_token=$GITEE_TOKEN" --data-urlencode "tag_name=$RELEASE_TAG" \
      --data-urlencode "name=$title" --data-urlencode "body@$notes" \
      --data-urlencode "target_commitish=${GITEE_COMMIT:-${GITEE_BRANCH:-master}}" \
      | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')"
    : > "$TMP/old-attachments.txt"
  fi
  [ -n "$rid" ] || die "创建/获取 Gitee Release 失败"

  local uploads=("$DIST/$PKGNAME.tar.gz" "$DIST/SHA256SUMS.txt" "$DIST/BUILD-INFO.txt")
  local f
  for f in "$DIST/licenses/"*; do uploads+=("$f"); done
  # 删同名旧附件（DELETE /releases/{id}/attach_files/{file_id}），实现覆盖更新
  local aid aname up
  while read -r aid aname; do
    for up in "${uploads[@]}"; do
      if [ "$(basename "$up")" = "$aname" ]; then
        curl -fsS -X DELETE "$api/releases/$rid/attach_files/$aid?access_token=$GITEE_TOKEN" >/dev/null 2>&1 || true
      fi
    done
  done < "$TMP/old-attachments.txt"
  for up in "${uploads[@]}"; do
    local sz; sz="$(stat -c%s "$up" 2>/dev/null || stat -f%z "$up")"
    if [ "$sz" -gt 104857600 ]; then
      warn "$(basename "$up") 超过 Gitee 单附件 100MB 限制，跳过上传（请到制品库下载）"; continue
    fi
    curl -fsS -X POST "$api/releases/$rid/attach_files" \
      -F "access_token=$GITEE_TOKEN" -F "file=@$up" >/dev/null
    say "  ✅ 已上传附件 $(basename "$up")"
  done
  say "下载地址：https://gitee.com/$SLUG/releases/tag/$RELEASE_TAG"
}
gitee_release

# ---- 13. 汇总（GITEE_PARAMS 供流水线下游引用） --------------------------------
{
  printf 'BUILD_VERSION=%s\n' "$BUILD_VERSION"
  printf 'UPSTREAM_SHA=%s\n' "$SHA"
  printf 'RELEASE_TAG=%s\n' "$RELEASE_TAG"
} >> "$ROOT/GITEE_PARAMS" 2>/dev/null || true
say "🎉 构建完成：$PKGNAME.tar.gz（上游 $REF @ $SHORT，$TARGET，$MUSL_LINKAGE musl）"