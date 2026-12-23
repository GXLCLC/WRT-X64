#!/usr/bin/env bash
# ==============================================================================
# 步骤六：严格模式编译（任意包报错立即终止整体编译，杜绝假成功/缺插件）
# 失败时只生成精简的 ERROR 定位日志 build-error.log，供工作流单独上传
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

JOBS="$(nproc)"
LOG="build.log"
ERR="${ERROR_LOG}"
rm -f "${LOG}" "${ERR}"

KERNEL_FULL="$(cat .kernel-version 2>/dev/null || echo unknown)"

# ---------------------- 预下载源码包（配合 DL 缓存） ---------------------------
step "预下载依赖源码包（配合 DL 缓存加速编译）"
# 下载阶段允许个别无关包失败；真正缺失的必需包会在严格编译阶段直接暴露并终止
make download -j"${JOBS}" V=s > "${LOG}" 2>&1 || warn "部分源码包下载失败（编译阶段将严格校验必需包）"
# 清理明显不完整的下载残留，再补拉一次
# 仅处理 dl 顶层归档文件，禁止递归清理 dl/go-mod-cache、dl/cargo 等解压后的目录
find dl -maxdepth 1 -type f -size -1024c -print -delete 2>/dev/null | sed 's/^/  清理不完整下载：/' || true
make download -j"${JOBS}" V=s >> "${LOG}" 2>&1 || true

# ---------------------- 修复 host 工具并行依赖 ---------------------------------
step "修复 host 工具并行依赖：dwarves 需要 cmake/ninja 先完成安装"
if [[ -f tools/Makefile ]] && ! grep -q 'dwarves/compile.*cmake/compile' tools/Makefile; then
    echo '$(curdir)/dwarves/compile += $(curdir)/cmake/compile $(curdir)/ninja/compile' >> tools/Makefile
    log "已为 tools/dwarves 补充 cmake/ninja 编译依赖"
fi

# ---------------------- 严格编译 -----------------------------------------------
step "开始编译固件（-j${JOBS} V=s，严格模式：不使用 -k，不跳过失败包）"
# 临时移除 ERR trap，避免 make 返回非零时提前触发公共错误处理，跳过下方错误定位摘要
trap - ERR
set +e
make -j"${JOBS}" V=s 2>&1 | tee -a "${LOG}"
RC=${PIPESTATUS[0]}
set -e
trap _on_err ERR

if [[ "${RC}" -ne 0 ]]; then
    step "编译失败，生成 ERROR 定位摘要（仅上传该文件，避免日志过载）"
    {
        echo "ERROR: 固件编译失败（退出码 ${RC}）"
        echo "编译时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "目标内核：${KERNEL_FULL}"
        echo
        echo "---- 缺失依赖 / 路径错误 / 分支异常 / 模块冲突 关键行 ----"
        grep -nE "ERROR[: ]|ERROR: package/|error:|Error [0-9]+|No such file or directory|No rule to make target|conflicts with|conflict|is not installed|not found|failed|Download failed|failed to build|trying to overwrite|requires go|fatal:|make(\[[0-9]+\])?: \*\*\*" "${LOG}" \
            | grep -vE "for mod in|modules\.builtin|echo \"ERROR: module" \
            | awk 'length($0) <= 600' \
            | tail -n 150 || true
        echo
        echo "---- 最后 80 行日志上下文 ----"
        tail -n 80 "${LOG}"
    } > "${ERR}"
    cat "${ERR}"
    die "编译失败：任意包报错已立即终止整体编译，详情见 ${ERR}（工作流只上传该 ERROR 日志）"
fi

step "编译成功（严格模式：所有包均无报错）"
