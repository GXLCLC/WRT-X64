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
