#!/usr/bin/env bash
# ==============================================================================
# 公共函数库：日志输出 / 错误上报 / 前置校验 / 稀疏克隆 / 软件包集成
# 被 scripts 下的所有脚本 source 引用，请勿直接执行
# ==============================================================================
set -Eeuo pipefail
export GIT_TERMINAL_PROMPT=0

C_RED='\033[31m'; C_GREEN='\033[32m'; C_YELLOW='\033[33m'; C_BLUE='\033[34m'; C_OFF='\033[0m'

log()  { echo -e "${C_GREEN}[INFO]${C_OFF}  $*"; }
warn() { echo -e "${C_YELLOW}[WARN]${C_OFF}  $*" >&2; }
err()  {
    echo -e "${C_RED}[ERROR]${C_OFF} $*" >&2
    _error_log_write "ERROR: $*"
}
step() { echo -e "\n${C_BLUE}==>${C_OFF} $*"; }

# ---- 目录约定 -----------------------------------------------------------------
# BUILDER_ROOT : 本构建工程（仓库）根目录
# OPENWRT_ROOT : OpenWrt 25.12 源码根目录（工作流通过环境变量注入）
_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_ROOT="$(cd "${_LIB_DIR}/../.." && pwd)"
export BUILDER_ROOT="${BUILDER_ROOT:-${_REPO_ROOT}}"
export OPENWRT_ROOT="${OPENWRT_ROOT:-${_REPO_ROOT}/lede}"
ERROR_LOG="${OPENWRT_ROOT}/build-error.log"
CURRENT_SCRIPT="${0##*/}"

# ---- 失败日志：只输出精确定位信息，避免整份日志过载 ---------------------------
_error_log_write() {
    mkdir -p "$(dirname "${ERROR_LOG}")" 2>/dev/null || true
    printf '%s\n' "$*" >> "${ERROR_LOG}" 2>/dev/null || true
}

die() {
    err "$*"
    _error_log_write "  时间：$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || date) / 脚本：${CURRENT_SCRIPT} / 目录：$(pwd)"
    exit 1
}

# 未预期命令失败时兜底写入错误日志（配合 set -E 继承到函数内部）
_on_err() {
    local rc=$?
    local line="${BASH_LINENO[0]:-?}"
    local cmd="${BASH_COMMAND:-未知命令}"
    trap - ERR
    err "命令执行失败：${cmd}（${CURRENT_SCRIPT}:${line}，退出码 ${rc}）"
    _error_log_write "  时间：$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || date) / 脚本：${CURRENT_SCRIPT} / 目录：$(pwd)"
    exit "${rc}"
}
trap _on_err ERR

enter_source() {
    [[ -d "${OPENWRT_ROOT}" ]] || die "未找到 OpenWrt 源码目录：${OPENWRT_ROOT}（路径错误或源码未拉取）"
    cd "${OPENWRT_ROOT}"
    log "进入源码目录：${OPENWRT_ROOT}"
}

# ---- 前置校验：仓库连通性 + 分支存在 ------------------------------------------
repo_branch_exists() {
    git ls-remote --exit-code --heads "$1" "$2" >/dev/null 2>&1
}

resolve_branch() {
    local repo="$1"; shift
    local b
    for b in "$@"; do
        if repo_branch_exists "${repo}" "${b}"; then
            echo "${b}"
            return 0
        fi
    done
    return 1
}

require_repo() {
    local repo="$1" branch="$2"
    if repo_branch_exists "${repo}" "${branch}"; then
        log "连通性校验通过：${repo} @ ${branch}"
    else
        die "仓库不可达或分支不存在：${repo} @ ${branch}
  定位信息：git ls-remote --heads ${repo} ${branch} 返回失败
  修复建议：
    1) 确认分支名是否正确（OpenWrt 官方 feeds：packages/luci/routing 均为 openwrt-25.12）；
    2) 若为网络抖动或 GitHub 限流，重新手动触发 workflow_dispatch 即可；
    3) 若上游改名或删分支，请同步修改 scripts/01-init-env.sh 与 scripts/02-fetch-plugins.sh 中的源定义。"
    fi
}

# ---- 拉取策略：--depth=1 裁剪历史 + --filter=blob:none 部分克隆 + 稀疏检出 ----
# 用法：sparse_clone <仓库> <分支> <本地目录> <路径1> [路径2 ...]
sparse_clone() {
    local repo="$1" branch="$2" dest="$3"; shift 3
    local paths=("$@")
    rm -rf "${dest}"
    mkdir -p "$(dirname "${dest}")"
    git clone --filter=blob:none --no-checkout --depth=1 --branch "${branch}" \
        "${repo}" "${dest}" >/dev/null 2>&1 || return 1
    git -C "${dest}" sparse-checkout init --cone >/dev/null 2>&1 || return 1
    git -C "${dest}" sparse-checkout set "${paths[@]}" >/dev/null 2>&1 || return 1
    git -C "${dest}" checkout >/dev/null 2>&1 || return 1
    return 0
}

# 已克隆仓库追加稀疏路径（后置差分补漏用，避免重复克隆）
sparse_add() {
    local dest="$1"; shift
    [[ -d "${dest}/.git" ]] || return 1
    [[ "$#" -gt 0 ]] || return 0
    git -C "${dest}" sparse-checkout set "$@" >/dev/null 2>&1 || return 1
    git -C "${dest}" checkout >/dev/null 2>&1 || return 1
    return 0
}

# ---- 软件包完整性校验与集成 ----------------------------------------------------
valid_pkg() { [[ -d "$1" && -f "$1/Makefile" ]]; }

# install_pkg <源目录> <目标路径(相对 $OPENWRT_ROOT/package)>
install_pkg() {
    local src="$1" rel="$2"
    local dest="${OPENWRT_ROOT}/package/${rel}"
    valid_pkg "${src}" || { warn "目录不完整（缺少 Makefile）：${src}"; return 1; }
    rm -rf "${dest}"
    mkdir -p "$(dirname "${dest}")"
    cp -a "${src}" "${dest}"
    log "集成软件包：package/${rel}"
    return 0
}

# install_bundle <源目录> <目标路径> <必须存在的相对文件...>
install_bundle() {
    local src="$1" rel="$2"; shift 2
    local dest="${OPENWRT_ROOT}/package/${rel}"
    local f
    for f in "$@"; do
        [[ -f "${src}/${f}" ]] || { warn "包组不完整（缺少 ${f}）：${src}"; return 1; }
    done
    rm -rf "${dest}"
    mkdir -p "$(dirname "${dest}")"
    cp -a "${src}" "${dest}"
    log "集成插件包组：package/${rel}"
    return 0
}

# 在 package/（含 feeds 符号链接）中按目录名查找软件包源码目录
find_pkg_dir() {
    local name="$1"
    find -L "${OPENWRT_ROOT}/package" -maxdepth 6 -type d -name "${name}" 2>/dev/null | head -n 1
}

# 输出标准化「修复建议」块
suggest() {
    local name="$1"; shift
    err "插件【${name}】在所有候选源中均未找到可用目录。"
    err "  已尝试的源："
    local s
    for s in "$@"; do
        err "    - ${s}"
    done
    err "  修复建议：
    1) 打开对应仓库确认目录名/分支是否变更（大小写、others/other、重命名等）；
    2) 修正 scripts/02-fetch-plugins.sh 中该包的候选源路径；
    3) 若该插件已被官方 Feeds 收录，请确认 scripts/01-init-env.sh 的 feeds.conf 是否包含对应源。"
}
