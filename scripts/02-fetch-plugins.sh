#!/usr/bin/env bash
# ==============================================================================
# 步骤二：第三方插件拉取（多级源优先级 + 批量预拉 + 后置差分补漏）
# 优先级：官方 Feeds → kenzok8/small-package（补充源，优先级更高）
#         → kenzok8/openwrt-packages → 独立维护仓库
# 拉取策略：--depth=1 裁剪历史 + --filter=blob:none 部分克隆 + sparse-checkout 按需检出
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

SRC_ROOT="${OPENWRT_ROOT}/../plugin-src"     # 拉取工作区放在源码树外，避免污染包扫描
mkdir -p "${SRC_ROOT}"

# ------------------------------ 第三方源定义 -----------------------------------
declare -A SRC_REPO SRC_BRANCH SRC_LOCAL

SRC_REPO[small]="https://github.com/kenzok8/small-package"
SRC_BRANCH[small]="main"
SRC_LOCAL[small]="${SRC_ROOT}/small-package"

SRC_REPO[pkgs]="https://github.com/kenzok8/openwrt-packages"
SRC_BRANCH[pkgs]="master"
SRC_LOCAL[pkgs]="${SRC_ROOT}/openwrt-packages"

# 独立维护仓库（仅当 small / pkgs 均未提供时兜底）
SRC_REPO[oaf]="https://github.com/destan19/OpenAppFilter"
SRC_BRANCH[oaf]="master"
SRC_LOCAL[oaf]="${SRC_ROOT}/OpenAppFilter"

SRC_REPO[bandix-fe]="https://github.com/timsaya/luci-app-bandix"
SRC_BRANCH[bandix-fe]="main"
SRC_LOCAL[bandix-fe]="${SRC_ROOT}/luci-app-bandix"

SRC_REPO[bandix-be]="https://github.com/timsaya/openwrt-bandix"
SRC_BRANCH[bandix-be]="main"
SRC_LOCAL[bandix-be]="${SRC_ROOT}/openwrt-bandix"

# 格式：包名|落地目录(相对 package/custom)|候选源1|候选源2...
# 候选源格式：仓库key:仓库内相对路径；small 优先于 pkgs
# 注意：small-package 中 turboacc 实际路径为 other/lean/...，同时保留文档写的 others/lean/... 作为兜底
ENTRIES=(
  # 官方 Feeds 已收录的插件也登记备选源：仅当 Feeds 扫描缺失时才走第三方补漏
  "luci-app-smartdns|luci-app-smartdns|small:luci-app-smartdns|pkgs:luci-app-smartdns"
  "smartdns|smartdns|small:smartdns|pkgs:smartdns"
  "luci-app-adguardhome|luci-app-adguardhome|small:luci-app-adguardhome|pkgs:luci-app-adguardhome"
  "adguardhome|adguardhome|small:adguardhome|pkgs:adguardhome"
  "mwan3|mwan3|small:mwan3"
  "luci-theme-argon|luci-theme-argon|small:luci-theme-argon|pkgs:luci-theme-argon"
  "luci-app-argon-config|luci-app-argon-config|small:luci-app-argon-config|pkgs:luci-app-argon-config"
  "luci-app-autoreboot|luci-app-autoreboot|small:other/lean/luci-app-autoreboot"
  "luci-app-wechatpush|luci-app-wechatpush|small:luci-app-wechatpush|pkgs:luci-app-wechatpush"
  # 官方 Feeds 未收录的第三方插件
  "luci-app-ddnsto|luci-app-ddnsto|small:luci-app-ddnsto|pkgs:luci-app-ddnsto"
  "ddnsto|ddnsto|small:ddnsto|pkgs:ddnsto"
  "luci-app-easytier|easytier|small:luci-app-easytier"
  "luci-app-turboacc|luci-app-turboacc|small:other/lean/luci-app-turboacc|small:others/lean/luci-app-turboacc"
  "luci-app-oaf|luci-app-oaf|small:luci-app-oaf|oaf:luci-app-oaf"
  "kmod-oaf|oaf|small:oaf|oaf:oaf"
  "appfilter|open-app-filter|small:open-app-filter|oaf:open-app-filter"
  "luci-app-bandix|luci-app-bandix|bandix-fe:luci-app-bandix"
  "bandix|bandix|bandix-be:openwrt-bandix"
)

declare -A REQ_PATHS=()   # 仓库key -> 待稀疏检出路径（空格分隔）

add_path() {
    local key="$1" p="$2"
    if [[ -z "${REQ_PATHS[$key]:-}" ]]; then
        REQ_PATHS[$key]="${p}"
    elif [[ " ${REQ_PATHS[$key]} " != *" ${p} "* ]]; then
        REQ_PATHS[$key]="${REQ_PATHS[$key]} ${p}"
    fi
}
paths_of() { echo "${REQ_PATHS[$1]:-}"; }

# 包目录完整性校验（easytier 为前后端+version.mk 组合包组）
pkg_complete() {
    local name="$1" base="$2"
    if [[ "${name}" == "luci-app-easytier" ]]; then
        [[ -f "${base}/luci-app-easytier/Makefile" \
           && -f "${base}/easytier/Makefile" \
           && -f "${base}/version.mk" ]]
    else
        [[ -f "${base}/Makefile" ]]
    fi
}

pkg_install() {
    local name="$1" dest="$2" base="$3"
    if [[ "${name}" == "luci-app-easytier" ]]; then
        install_bundle "${base}" "custom/easytier" \
            "luci-app-easytier/Makefile" "easytier/Makefile" "version.mk"
    else
        install_pkg "${base}" "custom/${dest}"
    fi
}

# ------------------- 阶段 0：Feeds 成果比对，仅缺失项走第三方源 ---------------
step "阶段 0：比对 Feeds 成果，仅对缺失项启用第三方源"
[[ -f .feeds-available.list ]] || die "缺少 .feeds-available.list，请先确认步骤一（Feeds 初始化）已成功执行"

TODO=()
for entry in "${ENTRIES[@]}"; do
    IFS='|' read -r -a parts <<< "${entry}"
    name="${parts[0]}"
    if grep -qx "${name}" .feeds-available.list; then
        log "Feeds 已提供，跳过第三方拉取：${name}"
    else
        TODO+=("${entry}")
    fi
done
log "需要走第三方源的条目数量：${#TODO[@]}"

# ------------------- 阶段 1：前置校验 + 批量预拉 -------------------------------
step "阶段 1：前置校验（仓库连通性 / 分支存在）"
for key in small pkgs; do
    require_repo "${SRC_REPO[$key]}" "${SRC_BRANCH[$key]}"
done

step "阶段 1：统计批量拉取目录"
for entry in "${TODO[@]}"; do
    IFS='|' read -r -a parts <<< "${entry}"
    for c in "${parts[@]:2}"; do
        key="${c%%:*}"
        p="${c#*:}"
        if [[ "${key}" == "small" || "${key}" == "pkgs" ]]; then
            add_path "${key}" "${p}"
        fi
    done
done

step "阶段 1：批量预拉（--depth=1 + --filter=blob:none + sparse-checkout）"
for key in small pkgs; do
    paths="$(paths_of "${key}")"
    [[ -z "${paths}" ]] && continue
    read -r -a arr <<< "${paths}"
    log "预拉 ${SRC_REPO[$key]} @ ${SRC_BRANCH[$key]}，目录数=${#arr[@]}"
    if sparse_clone "${SRC_REPO[$key]}" "${SRC_BRANCH[$key]}" "${SRC_LOCAL[$key]}" "${arr[@]}"; then
        log "批量预拉完成：${key}"
    else
        warn "批量预拉失败（将在逐项落地阶段按需重试）：${key}"
    fi
done

# ------------------- 阶段 2：按优先级落地 + 后置差分补漏 ----------------------
step "阶段 2：按优先级落地软件包，失败项自动补漏 / 切换备选源"
FAILED=()
INSTALLED_DIRS=()
for entry in "${TODO[@]}"; do
    IFS='|' read -r -a parts <<< "${entry}"
    name="${parts[0]}"
    dest="${parts[1]}"
    got=0

    for c in "${parts[@]:2}"; do
        key="${c%%:*}"
        p="${c#*:}"
        base="${SRC_LOCAL[$key]}/${p}"

        # 独立维护仓库此前未拉取 → 按需浅克隆 + 稀疏检出
        if [[ ! -d "${SRC_LOCAL[$key]}/.git" ]]; then
            log "[${name}] 按需拉取源 ${key}：${SRC_REPO[$key]} @ ${SRC_BRANCH[$key]}"
            require_repo "${SRC_REPO[$key]}" "${SRC_BRANCH[$key]}"
            if ! sparse_clone "${SRC_REPO[$key]}" "${SRC_BRANCH[$key]}" "${SRC_LOCAL[$key]}" "${p}"; then
                warn "[${name}] 源 ${key} 拉取失败，尝试下一候选源"
                continue
            fi
        fi

        # 后置差分补漏：目录不在稀疏列表 → 追加检出后重试
        if ! pkg_complete "${name}" "${base}"; then
            old="$(paths_of "${key}")"
            if [[ -z "${old}" || " ${old} " != *" ${p} "* ]]; then
                warn "[${name}] 目录不在稀疏列表，执行后置差分补漏：${key}:${p}"
                if [[ -n "${old}" ]]; then
                    read -r -a old_arr <<< "${old}"
                    sparse_add "${SRC_LOCAL[$key]}" "${old_arr[@]}" "${p}" || true
                else
                    sparse_add "${SRC_LOCAL[$key]}" "${p}" || true
                fi
                REQ_PATHS[$key]="${old:+${old} }${p}"
            fi
        fi

        if pkg_complete "${name}" "${base}"; then
            if pkg_install "${name}" "${dest}" "${base}"; then
                got=1
                INSTALLED_DIRS+=("${dest}")
                break
            fi
        fi
    done

    if [[ "${got}" -ne 1 ]]; then
        FAILED+=("${entry}")
    fi
done

# ------------------- 阶段 3：结果汇总 ----------------------------------------
if [[ "${#FAILED[@]}" -gt 0 ]]; then
    step "阶段 3：拉取失败汇总"
    for entry in "${FAILED[@]}"; do
        IFS='|' read -r -a parts <<< "${entry}"
        name="${parts[0]}"
        labels=()
        for c in "${parts[@]:2}"; do
            key="${c%%:*}"
            p="${c#*:}"
            labels+=("${SRC_REPO[$key]}@${SRC_BRANCH[$key]} -> ${p}")
        done
        suggest "${name}" "${labels[@]}"
    done
    die "共 ${#FAILED[@]} 个插件拉取失败，已终止（不进入编译，避免产出缺插件的假成功固件）"
fi

step "阶段 3：校验第三方插件落地目录完整性"
for d in "${INSTALLED_DIRS[@]}"; do
    [[ -d "package/custom/${d}" ]] || die "集成后目录缺失：package/custom/${d}
  修复建议：检查 scripts/02-fetch-plugins.sh 中对应条目的候选源路径是否随上游结构调整。"
done
log "本次第三方落地目录数量：${#INSTALLED_DIRS[@]}"

# ------------------- 阶段 4：依赖可用性前置校验 -------------------------------
step "阶段 4：依赖可用性前置校验（内核模块定义 / luci.mk / rust 映射）"
grep -qE 'KernelPackage/ipt-offload' package/kernel/linux/modules/netfilter.mk \
    || die "源码缺少 kmod-ipt-offload 定义（流量分载必需），无法继续。"
grep -qE 'KernelPackage/nft-offload' package/kernel/linux/modules/netfilter.mk \
    || die "源码缺少 kmod-nft-offload 定义（nftables 流量分载必需），无法继续。"
grep -qE 'KernelPackage/tcp-bbr' package/kernel/linux/modules/netsupport.mk \
    || die "源码缺少 kmod-tcp-bbr 定义（BBR 必需），无法继续。"
[[ -f feeds/luci/luci.mk ]] \
    || die "缺少 feeds/luci/luci.mk（LuCI 插件无法构建），请确认 luci feed 已正确更新安装。"
[[ -f feeds/packages/lang/rust/rust-values.mk ]] \
    || die "缺少 feeds/packages/lang/rust/rust-values.mk（Bandix 后端 Makefile 依赖该映射文件）。"
[[ -n "$(find -L package/custom -maxdepth 6 -type f -path '*/luci-app-bandix/Makefile' 2>/dev/null)" ]] \
    || die "未找到 luci-app-bandix/Makefile，Bandix 前端插件目录不完整。"

log "全部第三方插件拉取完成，集成路径：package/custom/"
log "依赖可用性前置校验通过"
