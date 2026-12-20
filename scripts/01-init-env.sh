#!/usr/bin/env bash
# ==============================================================================
# 步骤一：写入大雕 Feeds 源 → 批量更新 → 批量安装 → 扫描可用包清单
# 策略：优先批量拉取官方 Feeds，扫描成果后只把缺失项交给第三方源补漏
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

PACKAGES_URL="https://github.com/coolsnowwolf/packages.git"
LUCI_URL="https://github.com/coolsnowwolf/luci.git"
ROUTING_URL="https://github.com/coolsnowwolf/routing.git"

step "前置校验：Feeds 仓库连通性与分支存在性"
# packages 固定 master；luci 固定 openwrt-25.12
PACKAGES_BRANCH="$(resolve_branch "${PACKAGES_URL}" master)" \
    || die "大雕 packages 源不可达或缺少 master 分支：${PACKAGES_URL}
  修复建议：检查仓库地址/分支名；若为网络问题，重新手动触发 workflow_dispatch。"
LUCI_BRANCH="$(resolve_branch "${LUCI_URL}" openwrt-25.12)" \
    || die "大雕 luci 源不可达或缺少 openwrt-25.12 分支：${LUCI_URL}
  修复建议：确认 luci 仓库仍维护 openwrt-25.12 分支，或同步更新 scripts/01-init-env.sh。"
# routing 文档要求 master；上游若已切换为 main，则自动回退到实际存在的分支并提示
if ROUTING_BRANCH="$(resolve_branch "${ROUTING_URL}" master)"; then
    log "routing 分支按文档固定为：master"
else
    ROUTING_BRANCH="$(resolve_branch "${ROUTING_URL}" main)" \
        || die "大雕 routing 源不可达，master/main 分支均不存在：${ROUTING_URL}"
    warn "routing 仓库已无 master 分支，自动使用实际存在的分支：${ROUTING_BRANCH}"
fi
log "Feeds 分支确认：packages=${PACKAGES_BRANCH} / luci=${LUCI_BRANCH} / routing=${ROUTING_BRANCH}"

step "写入 feeds.conf.default（仅使用文档指定的大雕官方软件源）"
cat > feeds.conf.default <<EOF
# 大雕 LEDE 配套软件源（分支由脚本校验后写入）
src-git packages ${PACKAGES_URL};${PACKAGES_BRANCH}
src-git luci ${LUCI_URL};${LUCI_BRANCH}
src-git routing ${ROUTING_URL};${ROUTING_BRANCH}
EOF
cat feeds.conf.default

step "批量更新 Feeds（失败立即终止并输出定位信息）"
./scripts/feeds clean >/dev/null 2>&1 || true
if ! ./scripts/feeds update -a; then
    die "Feeds 更新失败：请查看上方具体是哪个源报 'fatal:'。
  常见原因：分支名不存在、GitHub 临时限流、源码树不干净。
  修复建议：确认分支后重新手动触发工作流。"
fi

step "批量安装 Feeds 中的软件包定义"
if ! ./scripts/feeds install -a; then
    die "Feeds 安装失败：package/feeds 链接创建异常。
  修复建议：检查上方是哪个包的 Makefile 解析报错（依赖/语法/重复包名），并重新触发工作流。"
fi

step "扫描 Feeds 成果，生成可用包清单（供第三方源差分补漏判断）"
{
    ./scripts/feeds list 2>/dev/null | awk '{print $1}'
    find -L package/feeds -maxdepth 2 -mindepth 2 -type d -printf '%f\n' 2>/dev/null
} | sort -u > .feeds-available.list

COUNT="$(wc -l < .feeds-available.list)"
[[ "${COUNT}" -gt 0 ]] || die "Feeds 可用包清单为空，说明 feeds install 未生效（分支异常或源内容为空）"
log "Feeds 可用软件包数量：${COUNT}（清单已写入 .feeds-available.list）"

step "扫描文档预装插件在 Feeds 中的覆盖情况（缺失项将由第三方源补漏）"
for p in luci-app-smartdns smartdns luci-app-adguardhome adguardhome \
         luci-app-mwan3 mwan3 luci-theme-argon luci-app-argon-config \
         luci-app-wol luci-app-upnp luci-app-ttyd luci-app-autoreboot \
         luci-app-wechatpush luci-app-nlbwmon nlbwmon; do
    if grep -qx "${p}" .feeds-available.list; then
        log "Feeds 已提供：${p}"
    else
        warn "Feeds 未提供：${p} —— 将交由第三方源补漏"
    fi
done
