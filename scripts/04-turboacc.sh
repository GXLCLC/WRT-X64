#!/usr/bin/env bash
# ==============================================================================
# 步骤四：Turbo ACC 精简（独立脚本）
# 仅保留：流量分载 / 全锥形 NAT / BBR；移除 SFE / Shortcut-FE 相关代码与开关
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

TURBO_DIR="$(find_pkg_dir luci-app-turboacc || true)"
[[ -n "${TURBO_DIR}" ]] || die "未找到 luci-app-turboacc 源码目录（第三方插件拉取阶段未成功）"
log "处理 Turbo ACC 目录：${TURBO_DIR}"

# ---------------------- 1. 默认配置：仅保留三项功能 ----------------------------
step "重写 Turbo ACC 默认配置（开启流量分载 / 全锥形 NAT / BBR，不含 SFE）"
mkdir -p "${TURBO_DIR}/root/etc/config"
cat > "${TURBO_DIR}/root/etc/config/turboacc" <<'EOF'
config turboacc 'config'
	option sw_flow '1'
	option hw_flow '0'
	option fullcone_nat '1'
	option bbr_cca '1'
EOF

# ---------------------- 2. 重写 init 脚本，彻底移除 SFE ------------------------
step "重写 Turbo ACC 启动脚本（移除 SFE / Shortcut-FE 加载与卸载逻辑）"
INIT="${TURBO_DIR}/root/etc/init.d/turboacc"
mkdir -p "$(dirname "${INIT}")"
cat > "${INIT}" <<'EOF'
#!/bin/sh /etc/rc.common
# Turbo ACC：仅保留流量分载、全锥形 NAT、BBR（精简版）

START=90
STOP=10

EXTRA_COMMANDS="check_status"
EXTRA_HELP="	check_status Check running status of utils"

inital_conf() {
	config_load "turboacc"
	config_get "hw_flow" "config" "hw_flow" "0"
	config_get "sw_flow" "config" "sw_flow" "0"
	config_get "bbr_cca" "config" "bbr_cca" "0"
	config_get "fullcone_nat" "config" "fullcone_nat" "0"

	[ ! -e "/lib/modules/$(uname -r)/xt_FLOWOFFLOAD.ko" ] && { sw_flow="0"; hw_flow="0"; }
	if [ ! -e "/lib/modules/$(uname -r)/tcp_bbr.ko" ] && \
	   ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
		bbr_cca="0"
	fi
}

start() {
	inital_conf

	uci set firewall.@defaults[0].flow_offloading="${sw_flow}"
	uci set firewall.@defaults[0].flow_offloading_hw="${hw_flow}"
	uci set firewall.@defaults[0].fullcone="${fullcone_nat}"
	uci commit firewall

	if [ "${bbr_cca}" -eq "1" ]; then
		sysctl -w net.core.default_qdisc="fq" >/dev/null 2>&1
		sysctl -w net.ipv4.tcp_congestion_control="bbr" >/dev/null 2>&1
	else
		sysctl -w net.ipv4.tcp_congestion_control="cubic" >/dev/null 2>&1
	fi
}

stop() {
	uci set firewall.@defaults[0].flow_offloading='0'
	uci set firewall.@defaults[0].flow_offloading_hw='0'
	uci set firewall.@defaults[0].fullcone='0'
	uci commit firewall
}

restart() {
	stop
	start
	/etc/init.d/firewall restart >/dev/null 2>&1
}

check_status() {
	case "$1" in
	"fastpath")
		if [ "$(cat /sys/module/xt_FLOWOFFLOAD/refcnt 2>/dev/null || echo 0)" -ne "0" ]; then
			echo -n "Flow Offloading"
			exit 0
		elif [ -d /sys/module/nf_flow_table ]; then
			echo -n "Flow Offloading"
			exit 0
		else
			exit 1
		fi
		;;
	"fullconenat")
		if iptables -t nat -L zone_wan_postrouting 2>/dev/null | grep -qi fullcone || \
		   nft list ruleset 2>/dev/null | grep -qi fullcone; then
			exit 0
		else
			exit 1
		fi
		;;
	"bbr")
		[ "x$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)" = "xbbr" ] && exit 0 || exit 1
		;;
	*)
		exit 2
		;;
	esac
}
EOF
chmod +x "${INIT}"

# ---------------------- 3. 移除 LuCI 页面中的 SFE 选项 -------------------------
step "移除 LuCI 页面中的 SFE / Shortcut-FE 选项"
LUA="${TURBO_DIR}/luasrc/model/cbi/turboacc.lua"
if [[ -f "${LUA}" ]]; then
    # 删除整个 Shortcut-FE 条件块（从匹配行到该块结束的 end）
    sed -i '/shortcut-fe-cm\.ko/,/^end$/d' "${LUA}"
    sed -i '/fast-classifier\.ko/d' "${LUA}"
    sed -i '/sfe_flow/d' "${LUA}"
    if grep -qiE 'sfe_flow|shortcut-fe|fast-classifier' "${LUA}"; then
        warn "LuCI 配置页仍残留 SFE 相关文本，请检查：${LUA}"
    else
        log "已从 LuCI 配置页移除 SFE 选项"
    fi
else
    warn "未找到 ${LUA}，跳过去除页面 SFE 选项"
fi

# ---------------------- 4. 最终核查 --------------------------------------------
step "核查 Turbo ACC 包内是否仍存在 SFE 相关逻辑"
if grep -rniE 'sfe_flow|shortcut-fe|fast-classifier|load_sfe|unload_sfe' \
        "${TURBO_DIR}/root" "${TURBO_DIR}/luasrc" 2>/dev/null | grep -q .; then
    grep -rniE 'sfe_flow|shortcut-fe|fast-classifier|load_sfe|unload_sfe' \
        "${TURBO_DIR}/root" "${TURBO_DIR}/luasrc" 2>/dev/null | sed 's/^/  残留：/' || true
    die "Turbo ACC 中仍残留 SFE / Shortcut-FE 内容，不符合仅保留流量分载/全锥形 NAT/BBR 的要求"
fi
log "Turbo ACC 精简完成：仅保留流量分载、全锥形 NAT、BBR"

# ---------------------- 5. 修复 Linux 6.18 软件流量分载绕过 br-lan 出向钩子 ----
# 背景：Linux 6.18.69 的 flowtable 快路径（commit b5964aac51e0
# "netfilter: flowtable: consolidate xmit path"）在 FLOW_OFFLOAD_XMIT_NEIGH
# 下改为按 flow tuple 的 out.ifindex 发送；而 nft_dev_forward_path() 在检查
# “转发路径设备是否属于 flowtable”之前，就已经把 out.ifindex 填成了
# dev_fill_forward_path() 解析出的桥端口。fw4 软件分载的设备列表是
# {br-lan, wan}（不含桥端口），校验失败后路由保持 NEIGH，但 out.ifindex 仍是
# 桥端口，下载快路径报文被 dev_queue_xmit(桥端口) 直接发出，绕过 br-lan 的
# TCX/clsact egress 钩子，导致只挂在 br-lan 上的 Bandix 系统性漏计下载流量。
# 修复：校验失败时回退 dst->dev（即 br-lan），与旧内核 neigh_xmit() 行为一致。
step "注入 Linux 6.18 flowtable 桥接出向修复补丁（避免软件流量分载绕过 br-lan）"
X86_KVER_PATCHVER="$(awk -F':=' '/^[[:space:]]*KERNEL_PATCHVER[[:space:]]*:=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' target/linux/x86/Makefile 2>/dev/null || true)"
if [[ "${X86_KVER_PATCHVER}" == "6.18" ]]; then
    X86_PATCH_DIR="target/linux/x86/patches-6.18"
    OPENWRT_FT_PATCH="target/linux/generic/pending-6.18/699-netfilter-flowtable-set-out-ifindex-when-the-forward.patch"
    if [[ ! -f "${OPENWRT_FT_PATCH}" ]]; then
        warn "未找到 ${OPENWRT_FT_PATCH}，跳过 flowtable 桥接出向补丁（请确认 OpenWrt 6.18 内核是否已自行修复）"
    elif ! grep -q 'route->tuple\[dir\]\.out\.ifindex = info\.outdev->ifindex;' "${OPENWRT_FT_PATCH}" \
         || ! grep -q 'nft_flowtable_find_dev(info\.indev, ft)' "${OPENWRT_FT_PATCH}"; then
        die "OpenWrt 6.18 flowtable 补丁（699）内容已变化，请重新核对 Bandix 出向修复补丁"
    else
        mkdir -p "${X86_PATCH_DIR}"
        cat > "${X86_PATCH_DIR}/104-netfilter-flowtable-keep-route-dev-on-neigh-xmit.patch" <<'EOF'
From: GXLCLC <GXLCLC@users.noreply.github.com>
Subject: [PATCH] netfilter: flowtable: keep dst device when forward path is not offloaded

Linux 6.18.x switched the FLOW_OFFLOAD_XMIT_NEIGH fast path to transmit
on the interface index stored in the flow tuple (commit b5964aac51e0,
"netfilter: flowtable: consolidate xmit path"). nft_dev_forward_path()
stores info.outdev (the bridge port resolved by dev_fill_forward_path())
into route->tuple[dir].out.ifindex before checking whether the resolved
forward-path device is part of the flowtable.

With the default fw4 software offload setup the flowtable only hooks the
bridge device (br-lan) and the WAN device, so the bridge port is not in
the flowtable device list and the check fails. The route therefore stays
FLOW_OFFLOAD_XMIT_NEIGH, but out.ifindex already points at the bridge
port, and the fast path calls dev_queue_xmit() on the bridge port
directly. Offloaded download packets thus bypass the br-lan egress hook
(TCX/clsact), so eBPF traffic monitors attached to br-lan such as Bandix
systematically miss them.

Fall back to dst->dev (the route device, i.e. br-lan) when the flowtable
does not accept the discovered forward path. This matches the old
neigh_xmit() behaviour that transmitted through the route device and
keeps the bridge egress hook in the path.

--- a/net/netfilter/nf_flow_table_path.c
+++ b/net/netfilter/nf_flow_table_path.c
@@ -204,14 +204,16 @@ static void nft_dev_forward_path(struct nf_flow_route *route,
 	if (nft_dev_fill_forward_path(route, dst, ct, dir, ha, &stack) >= 0)
 		nft_dev_path_info(&stack, &info, ha, &ft->data);
 
+	if (!info.indev || !nft_flowtable_find_dev(info.indev, ft)) {
+		route->tuple[dir].out.ifindex = dst->dev->ifindex;
+		return;
+	}
+
 	if (info.outdev)
 		route->tuple[dir].out.ifindex = info.outdev->ifindex;
 	else
 		route->tuple[dir].out.ifindex = dst->dev->ifindex;
 
-	if (!info.indev || !nft_flowtable_find_dev(info.indev, ft))
-		return;
-
 	route->tuple[!dir].in.ifindex = info.indev->ifindex;
 	for (i = 0; i < info.num_encaps; i++) {
 		route->tuple[!dir].in.encap[i].id = info.encap[i].id;
EOF
        log "已写入 ${X86_PATCH_DIR}/104-netfilter-flowtable-keep-route-dev-on-neigh-xmit.patch"
    fi
else
    log "当前 x86 内核补丁版本为 ${X86_KVER_PATCHVER:-未知}（非 6.18），跳过 flowtable 桥接出向补丁"
fi

# ---------------------- 6. 全锥形 NAT（nftables fullcone）官方 25.12 适配 -------
# 背景：OpenWrt 25.12 官方 firewall4（b6e5157）不识别 firewall.@defaults[0].fullcone，
# 其 nftables / libnftnl 也不含 fullcone 表达式，导致 Turbo ACC 的“全锥形 NAT”
# 始终显示未在运行。这里为官方包注入 fullcone 支持补丁，配合 vendor/fullconenat-nft
# 提供的 kmod-nft-fullcone 内核模块，由 fw4 自动探测并在 nat 链生成 fullcone 规则。
step "注入全锥形 NAT（nftables fullcone 表达式）支持补丁"
FULLCONE_PATCH_DIR="${BUILDER_ROOT}/patches/fullcone"
NFTABLES_MK="package/network/utils/nftables/Makefile"
LIBNFTNL_MK="package/libs/libnftnl/Makefile"
FIREWALL4_MK="package/network/config/firewall4/Makefile"
for f in "${NFTABLES_MK}" "${LIBNFTNL_MK}" "${FIREWALL4_MK}"; do
    [[ -f "${f}" ]] || die "未找到官方包 Makefile：${f}，无法注入全锥形 NAT 补丁"
done

NFTABLES_VER="$(sed -n 's/^PKG_VERSION:=[[:space:]]*//p' "${NFTABLES_MK}" | head -n 1)"
LIBNFTNL_VER="$(sed -n 's/^PKG_VERSION:=[[:space:]]*//p' "${LIBNFTNL_MK}" | head -n 1)"
FIREWALL4_VER="$(sed -n 's/^PKG_SOURCE_VERSION:=[[:space:]]*//p' "${FIREWALL4_MK}" | head -n 1)"
[[ "${NFTABLES_VER}" == "1.1.6" ]] \
    || die "nftables 版本已变化（当前 ${NFTABLES_VER:-未知}）：patches/fullcone/002-nftables-fullcone.patch 针对 1.1.6 生成，请按新版本重新生成补丁"
[[ "${LIBNFTNL_VER}" == "1.3.1" ]] \
    || die "libnftnl 版本已变化（当前 ${LIBNFTNL_VER:-未知}）：patches/fullcone/001-libnftnl-fullcone.patch 针对 1.3.1 生成，请按新版本重新生成补丁"
[[ "${FIREWALL4_VER}" == "b6e5157527d361f99ad52eaa6da273cb0f2dfd59" ]] \
    || die "firewall4 源码版本已变化（当前 ${FIREWALL4_VER:-未知}）：patches/fullcone/003-firewall4-fullcone.patch 针对 b6e5157 生成，请按新版本重新生成补丁"
[[ -f package/custom/fullconenat-nft/Makefile ]] \
    || die "缺少内置内核模块包 package/custom/fullconenat-nft（vendor/fullconenat-nft 未复制成功）"

mkdir -p package/libs/libnftnl/patches package/network/utils/nftables/patches package/network/config/firewall4/patches
cp "${FULLCONE_PATCH_DIR}/001-libnftnl-fullcone.patch" package/libs/libnftnl/patches/001-libnftnl-fullcone.patch
cp "${FULLCONE_PATCH_DIR}/002-nftables-fullcone.patch" package/network/utils/nftables/patches/002-nftables-fullcone.patch
cp "${FULLCONE_PATCH_DIR}/003-firewall4-fullcone.patch" package/network/config/firewall4/patches/001-firewall4-fullcone.patch
for f in \
    package/libs/libnftnl/patches/001-libnftnl-fullcone.patch \
    package/network/utils/nftables/patches/002-nftables-fullcone.patch \
    package/network/config/firewall4/patches/001-firewall4-fullcone.patch; do
    [[ -s "${f}" ]] || die "全锥形 NAT 补丁注入失败（文件缺失或为空）：${f}"
done
# firewall4 补丁会在默认防火墙配置中写入 option fullcone '1'，并新增 zone-fullcone.uc 模板
grep -q "option fullcone" package/network/config/firewall4/patches/001-firewall4-fullcone.patch \
    || die "firewall4 全锥形 NAT 补丁内容异常：未包含默认 fullcone 配置"
# libnftnl 补丁会修改 src/Makefile.am（新增 expr/fullcone.c），需启用 autoreconf 重新生成构建文件
LIBNFTNL_PKG_MK="package/libs/libnftnl/Makefile"
if ! grep -qE '^PKG_FIXUP[?:]?=' "${LIBNFTNL_PKG_MK}"; then
    sed -i '0,/^PKG_BUILD_PARALLEL:=1$/s//PKG_FIXUP:=autoreconf\nPKG_BUILD_PARALLEL:=1/' "${LIBNFTNL_PKG_MK}"
    grep -qE '^PKG_FIXUP:=autoreconf$' "${LIBNFTNL_PKG_MK}" \
        || die "为 libnftnl 启用 PKG_FIXUP:=autoreconf 失败：${LIBNFTNL_PKG_MK}"
    log "已为 libnftnl 启用 PKG_FIXUP:=autoreconf（重新生成 Makefile.in，纳入 src/expr/fullcone.c）"
fi
log "已注入全锥形 NAT 补丁：libnftnl ${LIBNFTNL_VER} / nftables ${NFTABLES_VER} / firewall4 ${FIREWALL4_VER:0:7}（配合 kmod-nft-fullcone 内核模块）"
