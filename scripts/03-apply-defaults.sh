#!/usr/bin/env bash
# ==============================================================================
# 步骤三：独立默认设置脚本（可由用户直接修改下方变量）
# 负责：默认后台 IP / 默认密码 / 主机名 / 时区 / 默认主题与中文语言
# 由工作流在拉取源码后调用，直接替换源码中的配置与密码文件
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

# ------------------------------ 可自定义参数 -----------------------------------
LAN_IP="${LAN_IP:-192.168.2.1}"          # 默认后台 IP（可由工作流输入 LAN_IP 覆盖）
ROOT_PASSWORD="${ROOT_PASSWORD:-}"        # 默认 root 密码（留空 = 首次登录无需密码）
FW_HOSTNAME="${FW_HOSTNAME:-OpenWrt}"     # 默认主机名
TZ_NAME="${TZ_NAME:-Asia/Shanghai}"       # 时区名称
TZ_CODE="${TZ_CODE:-CST-8}"               # 时区代码
DEFAULT_THEME="${DEFAULT_THEME:-argon}"   # 默认 LuCI 主题（Argon）
DEFAULT_LANG="${DEFAULT_LANG:-zh_cn}"     # 默认 LuCI 语言（简体中文）
BUILD_OWNER="${BUILD_OWNER:-GXLCLC}"      # 构建者 GitHub 用户名（写入固件元数据与横幅）
BUILD_TIME="$(date '+%Y-%m-%d %H:%M %Z')"     # 固件构建时间，精确到分钟（工作流 TZ=Asia/Shanghai）

# 校验 LAN IP（工作流可选输入）：仅允许 192.168.xx.xx，且主机位不能为 0/255
if [[ ! "${LAN_IP}" =~ ^192\.168\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || \
   ! python3 - "${LAN_IP}" <<'PY'
import ipaddress, sys
try:
    ipaddress.IPv4Address(sys.argv[1])
except Exception:
    raise SystemExit(1)
o = sys.argv[1].split(".")
if o[:2] != ["192", "168"] or int(o[3]) in (0, 255):
    raise SystemExit(1)
PY
then
    die "LAN_IP 格式非法：${LAN_IP}（要求 192.168.xx.xx，如 192.168.2.1；主机位不能为 0 或 255）"
fi

# ---------------------- 1. 网络 / 主机名 / 时区 --------------------------------
step "写入默认后台 IP、主机名与时区（源码 config_generate）"
CFG_GEN="package/base-files/files/bin/config_generate"
[[ -f "${CFG_GEN}" ]] || die "未找到 ${CFG_GEN}（源码结构异常或分支错误）"

# 后台 IP 默认值 192.168.1.1 -> 192.168.2.1
sed -i "s/192\\.168\\.1\\.1/${LAN_IP}/g" "${CFG_GEN}"
# 主机名 / 时区 / 时区名默认值（匹配 set system.@system[-1].* 行，适配上游默认值变更）
sed -i -E "s#^([[:space:]]*set system\.@system\[-1\]\.hostname=)'[^']*'#\1'${FW_HOSTNAME}'#" "${CFG_GEN}"
sed -i -E "s#^([[:space:]]*set system\.@system\[-1\]\.timezone=)'[^']*'#\1'${TZ_CODE}'#" "${CFG_GEN}"
sed -i -E "s#^([[:space:]]*set system\.@system\[-1\]\.zonename=)'[^']*'#\1'${TZ_NAME}'#" "${CFG_GEN}"

grep -q "hostname='${FW_HOSTNAME}'" "${CFG_GEN}" \
    || die "主机名写入失败：未在 ${CFG_GEN} 中匹配到默认主机名定义行。"
grep -q "timezone='${TZ_CODE}'" "${CFG_GEN}" \
    || die "时区写入失败：未在 ${CFG_GEN} 中匹配到默认时区定义行。"
grep -q "zonename='${TZ_NAME}'" "${CFG_GEN}" \
    || die "时区名写入失败：未在 ${CFG_GEN} 中匹配到默认时区名定义行。"
log "已写入：IP=${LAN_IP} 主机名=${FW_HOSTNAME} 时区=${TZ_NAME}(${TZ_CODE})"

# config_generate 默认会给静态接口写入 ip6assign='60'，按新要求默认禁用 IPv6 前缀分配长度
python3 - "${CFG_GEN}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
new, count = re.subn(
    r"(?m)^[ \t]*\[ -e /proc/sys/net/ipv6 \] && uci set network\.\$1\.ip6assign='60'[ \t]*\n",
    "",
    text,
)
if count:
    open(path, "w", encoding="utf-8").write(new)
print("removed ip6assign default lines:", count)
PY
if grep -q "ip6assign='60'" "${CFG_GEN}"; then
    warn "config_generate 中仍存在 ip6assign='60' 默认赋值（将由首启 uci-defaults 删除兜底）"
else
    log "已移除 config_generate 中默认的 ip6assign='60'"
fi

# config_generate 默认生成的 wan6 为纯 DHCPv6 客户端。保持 proto='dhcpv6'（由 odhcp6c 处理
# 上游 RA/SLAAC 并驱动 netifd 状态），并写入 reqaddress='try'（无 DHCPv6 服务器时回退
# SLAAC）、reqprefix='auto'、sourcefilter='0'、delegate='1'；配合下文升级的 odhcp6c
# （非阻塞 poll 主循环，RA 可即时处理并触发 ra-updated）。
python3 - "${CFG_GEN}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
# 先移除已有 key 行，保证重复执行幂等
for key in ("reqaddress", "reqprefix", "sourcefilter", "delegate"):
    text = re.sub(
        r"(?m)^[ \t]*set network\.\$\{1\}6\." + key + r"='[^']*'[ \t]*\n",
        "",
        text,
    )
new, count = re.subn(
    r"(?m)^([ \t]*)set network\.\$\{1\}6\.proto='dhcpv6'[ \t]*$",
    r"\1set network.${1}6.proto='dhcpv6'\n"
    r"\1set network.${1}6.reqaddress='try'\n"
    r"\1set network.${1}6.reqprefix='auto'\n"
    r"\1set network.${1}6.sourcefilter='0'\n"
    r"\1set network.${1}6.delegate='1'",
    text,
)
open(path, "w", encoding="utf-8").write(new)
print("patched wan6 defaults lines:", count)
if count < 1:
    raise SystemExit("未在 config_generate 中找到 wan6 proto='dhcpv6' 默认赋值")
PY
grep -qF "set network.\${1}6.proto='dhcpv6'" "${CFG_GEN}" \
    || die "config_generate 中 wan6 proto='dhcpv6' 缺失：${CFG_GEN}"
if grep -qF "set network.\${1}6.proto='none'" "${CFG_GEN}"; then
    die "config_generate 中仍存在 wan6 proto='none'（与 odhcp6c 方案冲突）：${CFG_GEN}"
fi
grep -qF "set network.\${1}6.reqaddress='try'" "${CFG_GEN}" \
    || die "config_generate 中 wan6 reqaddress='try' 写入失败：${CFG_GEN}"
grep -qF "set network.\${1}6.reqprefix='auto'" "${CFG_GEN}" \
    || die "config_generate 中 wan6 reqprefix='auto' 写入失败：${CFG_GEN}"
grep -qF "set network.\${1}6.sourcefilter='0'" "${CFG_GEN}" \
    || die "config_generate 中 wan6 sourcefilter='0' 写入失败：${CFG_GEN}"
grep -qF "set network.\${1}6.delegate='1'" "${CFG_GEN}" \
    || die "config_generate 中 wan6 delegate='1' 写入失败：${CFG_GEN}"
log "已改写 config_generate 生成的 wan6 默认配置：proto='dhcpv6' / reqaddress='try' / reqprefix='auto' / sourcefilter='0' / delegate='1'"

# ---------------------- 1a2. 升级 odhcp6c（修复仅 RA 上游的 RA 饥饿） -------------
# 背景：OpenWrt 25.12 自带 odhcp6c 2026-06-27（10a5222），仍早于上游 master 2026-12-11
# （3f07195）：后者改为非阻塞 socket + poll() 主循环，SIGIO 可立即中断 poll 并在循环顶部
# 处理 RA，默认 allow_slaac_only=true（不传 -S 即生效），避免“上游只发 RA、无 DHCPv6 服务器”
# 时 wan6 恒 pending、odhcpd relay 主接口失效。官方包使用 -DUBUS=1（WITH_UBUS），升级后保留
# 该选项以匹配 OpenWrt netifd 的 ubus 模式；仅替换版本号/日期/哈希并清理旧补丁。
step "升级 odhcp6c 至上游 master 3f07195（2026-12-11，非阻塞 poll 主循环，修复仅 RA 上游的 RA 饥饿）"
ODHCP6C_DIR="package/network/ipv6/odhcp6c"
ODHCP6C_MK="${ODHCP6C_DIR}/Makefile"
[[ -f "${ODHCP6C_MK}" ]] || die "未找到 ${ODHCP6C_MK}（源码结构异常）"
python3 - "${ODHCP6C_MK}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()

def sub_line(pattern, repl, desc):
    global text
    new, n = re.subn(pattern, repl, text, count=1)
    if n != 1:
        raise SystemExit("未在 %s 中找到 %s" % (path, desc))
    text = new

sub_line(r"(?m)^PKG_RELEASE:=.*$", "PKG_RELEASE:=1", "PKG_RELEASE")
sub_line(r"(?m)^PKG_SOURCE_DATE:=.*$", "PKG_SOURCE_DATE:=2026-12-11", "PKG_SOURCE_DATE")
sub_line(r"(?m)^PKG_SOURCE_VERSION:=.*$",
         "PKG_SOURCE_VERSION:=3f071959ee2f03c5182ff84f35ae4f9a9843d74d",
         "PKG_SOURCE_VERSION")
sub_line(r"(?m)^PKG_MIRROR_HASH:=.*$",
         "PKG_MIRROR_HASH:=791b7b90f99653f487cc8974c1b5b7642f955ef7df9eeb12e600ec0746104657",
         "PKG_MIRROR_HASH")

open(path, "w", encoding="utf-8").write(text)
print("patched odhcp6c Makefile to 3f07195 (2026-12-11)")
PY
rm -f "${ODHCP6C_DIR}/patches/100-gcc16-option-buffer.patch"
grep -qF "PKG_SOURCE_VERSION:=3f071959ee2f03c5182ff84f35ae4f9a9843d74d" "${ODHCP6C_MK}" \
    || die "odhcp6c 版本号改写失败：${ODHCP6C_MK}"
grep -qF "PKG_SOURCE_DATE:=2026-12-11" "${ODHCP6C_MK}" \
    || die "odhcp6c 日期改写失败：${ODHCP6C_MK}"
grep -qE "^PKG_RELEASE:=1$" "${ODHCP6C_MK}" \
    || die "odhcp6c PKG_RELEASE 改写失败：${ODHCP6C_MK}"
if grep -qF "53f07e9" "${ODHCP6C_MK}"; then
    die "odhcp6c Makefile 仍残留旧版本 53f07e9：${ODHCP6C_MK}"
fi
# 校验脚本与 proto 处理脚本仍具备 ra-updated 与 try/auto/sourcefilter 兼容逻辑
grep -q "ra-updated" "${ODHCP6C_DIR}/files/dhcpv6.script" \
    || die "dhcpv6.script 缺少 ra-updated 处理逻辑：${ODHCP6C_DIR}/files/dhcpv6.script"
grep -q "noslaaconly" "${ODHCP6C_DIR}/files/dhcpv6.sh" \
    || die "dhcpv6.sh 缺少 noslaaconly 处理逻辑：${ODHCP6C_DIR}/files/dhcpv6.sh"
grep -q "sourcefilter" "${ODHCP6C_DIR}/files/dhcpv6.sh" \
    || die "dhcpv6.sh 缺少 sourcefilter 处理逻辑：${ODHCP6C_DIR}/files/dhcpv6.sh"
log "odhcp6c 已升级至 3f07195（2026-12-11）：非阻塞 poll 主循环，保留官方构建选项（含 -DUBUS=1）"

# ---------------------- 1b. 网络 / IPv6 / 防火墙 / BBR 默认源文件 ---------------
step "写入网络 / IPv6 / 防火墙 FullCone NAT / TCP BBR 默认配置"
# 防火墙默认启用 FullCone NAT（package/network/config/firewall/files/firewall.config）
FIREWALL_CFG="package/network/config/firewall/files/firewall.config"
if [[ -f "${FIREWALL_CFG}" ]]; then
    python3 - "${FIREWALL_CFG}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
new, count = re.subn(
    r"(?m)^([ \t]*option[ \t]+fullcone[ \t]+)0([ \t]*)$",
    r"\g<1>1\2",
    text,
)
if count:
    open(path, "w", encoding="utf-8").write(new)
print("firewall fullcone patched:", count)
PY
    if grep -qE '^[[:space:]]*option[[:space:]]+fullcone[[:space:]]+1[[:space:]]*$' "${FIREWALL_CFG}"; then
        log "已开启 ${FIREWALL_CFG} 的默认 FullCone NAT"
    else
        # OpenWrt 25.12 官方 firewall.config（fw3）与 fw4 默认配置均无 fullcone 选项，
        # 不阻断构建：配置项仍由首启 uci-defaults / Turbo ACC 写入 firewall.@defaults[0]
        warn "官方 ${FIREWALL_CFG}（fw3 配置）无 fullcone 选项，跳过该项；fw4 的默认配置由 scripts/04-turboacc.sh 注入全锥形 NAT 补丁写入 fullcone='1'"
    fi
    # 防火墙默认 TCP 拥塞控制算法 BBR
    python3 - "${FIREWALL_CFG}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
if not re.search(r"(?m)^[ \t]*option[ \t]+tcpcca[ \t]+", text):
    text, n = re.subn(
        r"(?m)^([ \t]*option[ \t]+fullcone[ \t]+1[ \t]*)$",
        r"\1\n\toption tcpcca\t\tbbr",
        text,
        count=1,
    )
    if n:
        open(path, "w", encoding="utf-8").write(text)
print("firewall tcpcca patched")
PY
    grep -qE '^[[:space:]]*option[[:space:]]+tcpcca[[:space:]]+bbr[[:space:]]*$' "${FIREWALL_CFG}" \
        || warn "未能写入 ${FIREWALL_CFG} 的 tcpcca=bbr（将由首启 uci-defaults 兜底）"
    # 防火墙默认策略：输入 / 出站 / 转发全部设为 ACCEPT
    python3 - "${FIREWALL_CFG}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
m = re.search(r"(?ms)^(config[ \t]+defaults[ \t]*\n)(.*?)(?=^config[ \t]|\Z)", text)
if m:
    block = m.group(2)
    for opt in ("input", "output", "forward"):
        block = re.sub(
            rf"(?m)^([ \t]*option[ \t]+{opt}[ \t]+)\S+",
            r"\1ACCEPT",
            block,
        )
    text = text[:m.start(2)] + block + text[m.end(2):]
    open(path, "w", encoding="utf-8").write(text)
print("firewall defaults input/output/forward -> ACCEPT")
PY
    log "已写入防火墙默认策略（输入/出站/转发=ACCEPT）：${FIREWALL_CFG}；fullcone 由 fw4 补丁与首启 uci-defaults 写入，tcpcca 由 sysctl 实现 BBR"
else
    warn "未找到 ${FIREWALL_CFG}，将由首启 uci-defaults 设置 firewall.@defaults[0].fullcone='1' 兜底"
fi

# 系统级默认 TCP 拥塞控制为 BBR（sysctl.d 按文件名顺序加载，99 最后生效）
mkdir -p package/base-files/files/etc/sysctl.d
cat > package/base-files/files/etc/sysctl.d/99-custom-bbr.conf <<'EOF'
# 默认 TCP 拥塞控制为 BBR（配合 fq 队列调度）
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
log "已写入默认 BBR sysctl 配置：/etc/sysctl.d/99-custom-bbr.conf"

# X86 默认 WAN 为 eth1：转发模式下内核默认忽略 RA（accept_ra=0），这里仅对 WAN 口持久开启
# accept_ra=2（不使用会作用于所有接口的 default.accept_ra=2），使上游仅 RA/SLAAC 时也能获得地址与默认路由
mkdir -p package/base-files/files/etc/sysctl.d
cat > package/base-files/files/etc/sysctl.d/90-ipv6-wan-accept-ra.conf <<'EOF'
# 转发模式下仍接受 WAN 口（X86 默认 eth1）的 Router Advertisement（开机兜底）
net.ipv6.conf.eth1.accept_ra = 2
EOF
log "已写入 WAN 口接受 RA 的开机兜底：/etc/sysctl.d/90-ipv6-wan-accept-ra.conf（eth1）"

# iface hotplug：wan/wan6 ifup 时即时对实际设备写入 accept_ra=2（覆盖 eth1 改名/非默认 WAN 口）
mkdir -p package/base-files/files/etc/hotplug.d/iface
cat > package/base-files/files/etc/hotplug.d/iface/90-ipv6-wan-accept-ra <<'EOF'
#!/bin/sh
# WAN 口 ifup 时开启 accept_ra=2（forwarding=1 下仍接收上游 RA/SLAAC）
[ "$ACTION" = "ifup" ] || exit 0
case "$INTERFACE" in
    wan|wan6) ;;
    *) exit 0 ;;
esac

DEV="${DEVICE:-}"
[ -n "${DEV}" ] || DEV="$(uci -q get "network.${INTERFACE}.device" 2>/dev/null)"
case "${DEV}" in
    ""|@*) exit 0 ;;
esac

SYSCTL="/proc/sys/net/ipv6/conf/${DEV}/accept_ra"
[ -w "${SYSCTL}" ] || exit 0
echo 2 > "${SYSCTL}" 2>/dev/null || true
exit 0
EOF
chmod +x package/base-files/files/etc/hotplug.d/iface/90-ipv6-wan-accept-ra
log "已生成 WAN 口 RA 热插拔脚本：/etc/hotplug.d/iface/90-ipv6-wan-accept-ra"

# IPv6 流量统计修复：relay 模式下 LAN 终端使用 WAN 的 /64 前缀，但 br-lan 自身默认
# 只有 fe80:: 链路本地地址。Bandix 依赖 br-lan 地址识别 LAN IPv6 网段，缺失时 IPv6
# 流量不会计入；nlbwmon 也需要该前缀作为本地子网才会统计 IPv6 流量（其 init 脚本由
# 下文自动注入当前 WAN IPv6 前缀）。本脚本按 IPv6 默认路由源前缀/默认路由设备上的
# 全局 /64 前缀，为 br-lan 补齐 prefix::1/64 地址；前缀变化时替换旧地址并重载 nlbwmon。
mkdir -p package/base-files/files/etc/hotplug.d/iface
cat > package/base-files/files/etc/hotplug.d/iface/91-lan-ipv6-prefix <<'EOF'
#!/bin/sh
# 同步 br-lan 的全局 IPv6 /64 地址（WAN 前缀变化时自动更新；Bandix + nlbwmon IPv6 统计依赖）
[ "$ACTION" = "ifup" ] || [ "$ACTION" = "ifupdate" ] || [ "$ACTION" = "ifdown" ] || exit 0

LAN_DEV="$(uci -q get network.lan.device 2>/dev/null)"
case "${LAN_DEV}" in
    ""|@*) LAN_DEV="br-lan" ;;
esac
[ -d "/sys/class/net/${LAN_DEV}" ] || exit 0

STATE="/tmp/lan-ipv6-prefix.list"
NEW="${STATE}.new"

ipv6_prefix64() {
    echo "$1" | awk '{
        n = split($0, p, "::");
        if (n == 1) {
            split($0, g, ":");
        } else {
            l = (p[1] == "") ? 0 : split(p[1], lh, ":");
            r = (p[2] == "") ? 0 : split(p[2], rh, ":");
            idx = 1;
            for (i = 1; i <= l; i++) g[idx++] = lh[i];
            for (i = 1; i <= 8 - l - r; i++) g[idx++] = "0";
            for (i = 1; i <= r; i++) g[idx++] = rh[i];
        }
        printf "%s:%s:%s:%s", g[1], g[2], g[3], g[4];
    }'
}

collect_prefixes() {
    {
        # 1) 默认 IPv6 路由上的源前缀（odhcp6c 生成的 default from <prefix>/64 via ...）
        ip -6 route show default 2>/dev/null | awk '{
            for (i = 1; i <= NF; i++)
                if ($i == "from")
                    print $(i+1);
        }' | while read -r pfx; do
            case "${pfx}" in
                *:*/*)
                    prefix="${pfx%/*}"
                    case "${prefix}" in
                        ""|::|fe80*) continue ;;
                    esac
                    case "${prefix}" in
                        *::) echo "${prefix}" ;;
                        *) echo "${prefix}::" ;;
                    esac
                    ;;
            esac
        done

        # 2) 兜底：默认路由设备上的全局 IPv6 /64 地址
        for dev in $(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") print $(i+1)}' | sort -u); do
            for addr in $(ip -6 addr show dev "${dev}" scope global 2>/dev/null | sed -n 's/.*inet6 \([0-9a-fA-F:]*\)\/64 .*/\1/p'); do
                base="$(ipv6_prefix64 "${addr}")"
                case "${base}" in
                    ""|::|fe80*) continue ;;
                esac
                echo "${base}::"
            done
        done
    } | sort -u
}

: > "${NEW}"
for prefix in $(collect_prefixes); do
    echo "${prefix}1/64" >> "${NEW}"
done

if [ -f "${STATE}" ]; then
    while IFS= read -r old; do
        [ -n "${old}" ] || continue
        grep -Fxq "${old}" "${NEW}" 2>/dev/null || ip -6 addr del "${old}" dev "${LAN_DEV}" 2>/dev/null || true
    done < "${STATE}"
fi
while IFS= read -r new; do
    [ -n "${new}" ] || continue
    ip -6 addr show dev "${LAN_DEV}" 2>/dev/null | grep -qF "inet6 ${new}" || ip -6 addr add "${new}" dev "${LAN_DEV}" 2>/dev/null || true
done < "${NEW}"

changed=1
if [ -f "${STATE}" ] && cmp -s "${STATE}" "${NEW}"; then
    changed=0
fi
mv -f "${NEW}" "${STATE}"

if [ "${changed}" = "1" ] && pidof nlbwmon >/dev/null 2>&1; then
    /etc/init.d/nlbwmon reload >/dev/null 2>&1 || true
fi
exit 0
EOF
chmod +x package/base-files/files/etc/hotplug.d/iface/91-lan-ipv6-prefix
log "已生成 IPv6 统计热插拔脚本：/etc/hotplug.d/iface/91-lan-ipv6-prefix（按 WAN IPv6 默认路由前缀维护 br-lan 全局 /64 并重载 nlbwmon）"

# ---------------------- 1d. LAN DNS 透明劫持（IPv4/IPv6、UDP/TCP） --------------
# 目标：无论 LAN 客户端使用 DHCP 下发的 DNS、手动指定的外部 DNS（如 180.76.76.76）还是
# 通过 RA RDNSS 获取的上游 IPv6 DNS，其 53 端口查询都统一重定向到本机 dnsmasq:53，
# 再由 dnsmasq 按当前 AdGuardHome 模式转发（dnsmasq-upstream → AdGuardHome:5553；
# exchange → AdGuardHome:53），避免绕过 AdGuardHome 导致广告拦截失效。
# 说明：fw4 会自动加载 /usr/share/nftables.d/chain-post/dstnat/*.nft 并追加到 inet fw4
# 的 dstnat 链（nat prerouting）；仅拦截 LAN 侧入站（br-lan），不影响路由器自身出站查询；
# 仅覆盖 Do53（UDP/TCP 53），DoH/DoT/私人 DNS 不在拦截范围。
step "配置 fw4 nftables：将 LAN 侧全部 53 端口 DNS 请求（IPv4/IPv6、UDP/TCP）透明重定向到本机 dnsmasq"
NFT_DNS_DIR="package/base-files/files/usr/share/nftables.d/chain-post/dstnat"
mkdir -p "${NFT_DNS_DIR}"
cat > "${NFT_DNS_DIR}/30-dns-hijack.nft" <<'EOF'
# LAN 侧所有 53 端口 DNS 请求（IPv4/IPv6、UDP/TCP）透明重定向到本机 dnsmasq:53，
# 由 dnsmasq 转发至 AdGuardHome（或按当前重定向模式处理），防止外部 DNS / IPv6 RDNSS 绕过过滤。
iifname "br-lan" meta l4proto { tcp, udp } th dport 53 redirect to :53 comment "!fw4: Redirect LAN DNS to local dnsmasq"
EOF
grep -q 'redirect to :53' "${NFT_DNS_DIR}/30-dns-hijack.nft" \
    || die "LAN DNS 透明重定向 nft 规则写入失败：${NFT_DNS_DIR}/30-dns-hijack.nft"
log "已生成 fw4 nftables DNS 劫持规则：/usr/share/nftables.d/chain-post/dstnat/30-dns-hijack.nft（LAN 全量 53 端口 → 本机 dnsmasq:53）"

# ---------------------- 1c. 写入构建者 GitHub 名称与构建时间 ---------------------
step "写入固件构建信息：GitHub 用户 ${BUILD_OWNER} · 构建时间 ${BUILD_TIME}"
OR_FILE="package/base-files/files/etc/openwrt_release"
OS_FILE="package/base-files/files/usr/lib/os-release"

if [[ -f "${OR_FILE}" ]]; then
    python3 - "${OR_FILE}" "${BUILD_OWNER}" "${BUILD_TIME}" <<'PY'
import re, sys

path, owner, btime = sys.argv[1:4]
text = open(path, "r", encoding="utf-8").read()
for key, val in (("DISTRIB_BUILD_OWNER", owner), ("DISTRIB_BUILD_TIME", btime)):
    text = re.sub(rf"(?m)^{key}=.*\n?", "", text)
    if not text.endswith("\n"):
        text += "\n"
    text += f"{key}='{val}'\n"

# /etc/openwrt_release 的 DISTRIB_DESCRIPTION 同步追加作者与构建时间（保留 %D %V %C 占位符）
def add_build_info(m):
    prefix, value = m.group(1), m.group(2)
    value = re.sub(r"\s+by\s+[^()]+\(Build:[^)]*\)$", "", value)
    return f"{prefix}'{value} by {owner} (Build: {btime})'"

text, n = re.subn(r"(?m)^(DISTRIB_DESCRIPTION=)'([^']*)'", add_build_info, text, count=1)
if n != 1:
    raise SystemExit("未在 openwrt_release 中找到 DISTRIB_DESCRIPTION 行")
open(path, "w", encoding="utf-8").write(text)
print("openwrt_release patched")
PY
    log "已写入 ${OR_FILE}：DISTRIB_BUILD_OWNER / DISTRIB_BUILD_TIME / DISTRIB_DESCRIPTION（含作者与构建时间）"
else
    warn "未找到 ${OR_FILE}，跳过 /etc/openwrt_release 构建信息写入"
fi

# LuCI 状态概览页「固件版本」由 ubus system board 的 release.description 提供，
# 该字段来自 /usr/lib/os-release 的 OPENWRT_RELEASE；追加作者与构建时间。
if [[ -f "${OS_FILE}" ]]; then
    python3 - "${OS_FILE}" "${BUILD_OWNER}" "${BUILD_TIME}" <<'PY'
import re, sys

path, owner, btime = sys.argv[1:4]
text = open(path, "r", encoding="utf-8").read()

def add_release_info(m):
    prefix, value = m.group(1), m.group(2)
    value = re.sub(r"\s+by\s+[^()\"]+\(Build:[^)]*\)$", "", value)
    return f'{prefix}"{value} by {owner} (Build: {btime})"'

text, n = re.subn(r'(?m)^(OPENWRT_RELEASE=)"([^"]*)"', add_release_info, text, count=1)
if n != 1:
    raise SystemExit("未在 os-release 中找到 OPENWRT_RELEASE 行")
open(path, "w", encoding="utf-8").write(text)
print("os-release patched")
PY
    log "已写入 ${OS_FILE}：OPENWRT_RELEASE（状态概览「固件版本」显示作者与构建时间）"
else
    warn "未找到 ${OS_FILE}，跳过状态概览固件版本信息写入"
fi

BANNER_FILE="package/base-files/files/etc/banner"
if [[ -f "${BANNER_FILE}" ]]; then
    if ! grep -q "Build by ${BUILD_OWNER}" "${BANNER_FILE}"; then
        printf '\n  Build by %s | Build time: %s\n' "${BUILD_OWNER}" "${BUILD_TIME}" >> "${BANNER_FILE}"
    fi
    log "已写入登录横幅构建信息：${BANNER_FILE}"
else
    warn "未找到 ${BANNER_FILE}，跳过登录横幅构建信息"
fi


# ---------------------- 2. 默认 root 密码 --------------------------------------
step "写入默认 root 密码（替换源码 etc/shadow）"
SHADOW="package/base-files/files/etc/shadow"
[[ -f "${SHADOW}" ]] || die "未找到 ${SHADOW}（源码结构异常）"

{
    if [[ -z "${ROOT_PASSWORD}" ]]; then
        # 默认密码留空：root 密码字段为空，首次登录无需密码
        printf '%s\n' 'root:::0:99999:7:::'
    else
        command -v openssl >/dev/null 2>&1 || die "缺少 openssl 命令，无法生成密码哈希"
        PASS_HASH="$(openssl passwd -6 "${ROOT_PASSWORD}")"
        [[ "${PASS_HASH}" == '$6$'* ]] || die "密码哈希生成异常（期望 SHA-512 crypt）：${PASS_HASH}"
        printf 'root:%s:0:0:99999:7:::\n' "${PASS_HASH}"
    fi
    printf '%s\n' 'daemon:*:0:0:99999:7:::' \
                  'ftp:*:0:0:99999:7:::' \
                  'network:*:0:0:99999:7:::' \
                  'nobody:*:0:0:99999:7:::'
} > "${SHADOW}"

# 移除 default-settings 启动脚本中强制写入 root 密码哈希的逻辑，确保空密码在首次启动后仍生效
DS_SCRIPT="package/lean/default-settings/files/zzz-default-settings"
if [[ -f "${DS_SCRIPT}" ]]; then
    sed -i '/\/etc\/shadow/d' "${DS_SCRIPT}"
    log "已移除 default-settings 中强制写入 root 密码哈希的逻辑：${DS_SCRIPT}"
fi

if [[ -z "${ROOT_PASSWORD}" ]]; then
    log "默认 root 密码为空（首次登录无需密码）"
else
    log "已设置默认 root 密码（SHA-512 加密写入 ${SHADOW}）"
fi

# ---------------------- 3. 默认主题 Argon + 中文语言 ---------------------------
step "设置默认 LuCI 主题为 ${DEFAULT_THEME}、默认语言为简体中文"
# 直接改写 luci-base 默认配置（开机即生效）
LUCI_CFG="feeds/luci/modules/luci-base/root/etc/config/luci"
if [[ -f "${LUCI_CFG}" ]]; then
    sed -i -E "s#option mediaurlbase .*#option mediaurlbase /luci-static/${DEFAULT_THEME}#" "${LUCI_CFG}"
    sed -i -E "s#option lang .*#option lang ${DEFAULT_LANG}#" "${LUCI_CFG}"
    log "已改写 LuCI 默认配置：${LUCI_CFG}"
else
    warn "未找到 ${LUCI_CFG}，将由首启 uci-defaults 脚本兜底设置主题与语言"
fi

# 首启 uci-defaults 兜底（编号最大，覆盖首次启动生成的默认值）
mkdir -p package/base-files/files/etc/uci-defaults
cat > package/base-files/files/etc/uci-defaults/99-custom-defaults <<EOF
#!/bin/sh
# 首次启动时执行：固定后台 IP / 主机名 / 时区 / 中文 / Argon 主题 / 网络与防火墙默认项

# 系统 / LuCI 默认
uci -q set system.@system[0].hostname='${FW_HOSTNAME}'
uci -q set system.@system[0].timezone='${TZ_CODE}'
uci -q set system.@system[0].zonename='${TZ_NAME}'
uci -q commit system
uci -q set luci.main.lang='${DEFAULT_LANG}'
uci -q set luci.main.mediaurlbase='/luci-static/${DEFAULT_THEME}'
uci -q commit luci

# Argon 主题：壁纸来源 Bing、登录页样式居中卡片、界面圆角 200%（30_luci-theme-argon 先执行，确保 global 节已存在）
if uci -q get argon.@global[0] >/dev/null 2>&1; then
    uci -q set argon.@global[0].online_wallpaper='bing'
    uci -q set argon.@global[0].login_style='centered'
    uci -q set argon.@global[0].radius_scale='2'
    uci -q commit argon
fi

# LAN：默认不委派 IPv6 前缀、禁用 IPv6 前缀分配长度
uci -q set network.lan.ipaddr='${LAN_IP}'
uci -q set network.lan.netmask='255.255.255.0'
uci -q set network.lan.delegate='0'
uci -q delete network.lan.ip6assign 2>/dev/null || true

# WAN：网关跃点默认 1
if uci -q get network.wan >/dev/null 2>&1; then
    uci -q set network.wan.metric='1'
fi

# WAN6：保持 DHCPv6 客户端（proto='dhcpv6'），由已升级的 odhcp6c 接收上游 RA/SLAAC
# 并驱动 netifd 状态（wan6 up + l3_device，odhcpd relay 主接口依赖它）；无 DHCPv6 服务器时
# reqaddress='try' 回退 SLAAC，reqprefix='auto' 允许请求前缀，sourcefilter='0'、delegate='1'。
if uci -q get network.wan6 >/dev/null 2>&1; then
    uci -q set network.wan6.proto='dhcpv6'
    uci -q set network.wan6.reqaddress='try'
    uci -q set network.wan6.reqprefix='auto'
    uci -q delete network.wan6.norelease 2>/dev/null || true
    uci -q delete network.wan6.multipath 2>/dev/null || true
    uci -q set network.wan6.sourcefilter='0'
    uci -q set network.wan6.delegate='1'
fi
uci -q commit network

# 首启对当前 WAN 设备写入 accept_ra=2（与 /etc/sysctl.d/90-ipv6-wan-accept-ra.conf 和 hotplug 兜底一致）
for wan_iface in wan wan6; do
    wan_dev="\$(uci -q get network.\${wan_iface}.device 2>/dev/null)"
    [ -n "\${wan_dev}" ] || continue
    case "\${wan_dev}" in @*) continue ;; esac
    if [ -w "/proc/sys/net/ipv6/conf/\${wan_dev}/accept_ra" ]; then
        echo 2 > "/proc/sys/net/ipv6/conf/\${wan_dev}/accept_ra" 2>/dev/null || true
    fi
done

# LAN IPv6 设置：RA / NDP 中继（relay），DHCPv6 服务关闭（纯 RA/SLAAC 上游），并移除 ra_flags 标记
if uci -q get dhcp.lan >/dev/null 2>&1; then
    uci -q set dhcp.lan.ra='relay'
    uci -q set dhcp.lan.dhcpv6='disabled'
    uci -q set dhcp.lan.ndp='relay'
    uci -q delete dhcp.lan.ra_flags 2>/dev/null || true
    uci -q commit dhcp
fi

# DHCP option 6：显式通告 LAN IP 为 DNS 服务器（dnsmasq 改用非 53 端口时如 exchange 模式也能正常下发；
# 结合 LAN 全量 53 端口 nftables 重定向，客户端始终通过本机 dnsmasq/AdGuardHome 解析）
if uci -q get dhcp.@dnsmasq[0] >/dev/null 2>&1; then
    for _opt in \$(uci -q get dhcp.@dnsmasq[0].dhcp_option 2>/dev/null); do
        case "\${_opt}" in
            6,*) uci -q del_list dhcp.@dnsmasq[0].dhcp_option="\${_opt}" ;;
        esac
    done
    uci -q add_list dhcp.@dnsmasq[0].dhcp_option='6,${LAN_IP}'
    # dnsmasq DNS 限制默认值（LuCI「DNS → 限制」）：EDNS0 数据包 1232、最大并发 300、
    # 缓存条目 1000、最小缓存 TTL 120s、最大缓存 TTL 3600s
    uci -q set dhcp.@dnsmasq[0].ednspacket_max='1232'
    uci -q set dhcp.@dnsmasq[0].dnsforwardmax='300'
    uci -q set dhcp.@dnsmasq[0].cachesize='1000'
    uci -q set dhcp.@dnsmasq[0].min_cache_ttl='120'
    uci -q set dhcp.@dnsmasq[0].max_cache_ttl='3600'
    uci -q commit dhcp
fi

# WAN6 DHCP 服务器 → IPv6 设置：勾选“指定的主接口”（master=1），
# 且 RA / DHCPv6 / NDP 必须为 relay，odhcpd 才会把 wan6 识别为有效上游主接口
if uci -q get network.wan6 >/dev/null 2>&1; then
    if uci -q get dhcp.wan6 >/dev/null 2>&1; then
        uci -q set dhcp.wan6.interface='wan6'
    else
        uci -q set dhcp.wan6=dhcp
        uci -q set dhcp.wan6.interface='wan6'
        uci -q set dhcp.wan6.ignore='1'
    fi
    uci -q set dhcp.wan6.master='1'
    uci -q set dhcp.wan6.ra='relay'
    uci -q set dhcp.wan6.dhcpv6='relay'
    uci -q set dhcp.wan6.ndp='relay'
    uci -q commit dhcp
fi

# 防火墙默认启用 FullCone NAT，TCP 拥塞控制算法默认 BBR，输入/出站/转发全部 ACCEPT
if uci -q get firewall.@defaults[0] >/dev/null 2>&1; then
    uci -q set firewall.@defaults[0].fullcone='1'
    uci -q set firewall.@defaults[0].tcpcca='bbr'
    uci -q set firewall.@defaults[0].input='ACCEPT'
    uci -q set firewall.@defaults[0].output='ACCEPT'
    uci -q set firewall.@defaults[0].forward='ACCEPT'
    uci -q commit firewall
fi

# SmartDNS 默认不勾选“自动代替 DNSMasq”，默认本地端口 6053，并预置 4 个上游 DNS 服务器（阿里/腾讯/114/广西联通）
if uci -q get smartdns.@smartdns[0] >/dev/null 2>&1; then
    uci -q set smartdns.@smartdns[0].auto_set_dnsmasq='0'
    uci -q set smartdns.@smartdns[0].port='6053'
    # SmartDNS 仪表盘（smartdns-ui 插件）：默认开启，监听 6080（默认账号 admin / password）
    uci -q set smartdns.@smartdns[0].ui='1'
    uci -q set smartdns.@smartdns[0].ui_port='6080'
    # SmartDNS 高级设置默认项（仅设置指定项，其余保持默认）：
    # 勾选域名预加载 / 不勾选缓存过期服务 / 缓存大小 7777777 / 不勾选持久化缓存 /
    # 域名 TTL 最小值 120 / 最大值 3600
    uci -q set smartdns.@smartdns[0].prefetch_domain='1'
    uci -q set smartdns.@smartdns[0].serve_expired='0'
    uci -q set smartdns.@smartdns[0].cache_size='7777777'
    uci -q set smartdns.@smartdns[0].cache_persist='0'
    uci -q set smartdns.@smartdns[0].rr_ttl_min='120'
    uci -q set smartdns.@smartdns[0].rr_ttl_max='3600'
    if ! uci -q show smartdns | grep -q '=server$'; then
        uci -q set smartdns.alidns=server
        uci -q set smartdns.alidns.enabled='1'
        uci -q set smartdns.alidns.name='阿里DNS'
        uci -q set smartdns.alidns.ip='223.5.5.5'
        uci -q set smartdns.alidns.type='udp'
        uci -q set smartdns.tencentdns=server
        uci -q set smartdns.tencentdns.enabled='1'
        uci -q set smartdns.tencentdns.name='腾讯DNS'
        uci -q set smartdns.tencentdns.ip='119.29.29.29'
        uci -q set smartdns.tencentdns.type='udp'
        uci -q set smartdns.dns114=server
        uci -q set smartdns.dns114.enabled='1'
        uci -q set smartdns.dns114.name='114DNS'
        uci -q set smartdns.dns114.ip='114.114.114.114'
        uci -q set smartdns.dns114.type='udp'
        uci -q set smartdns.gxunicom=server
        uci -q set smartdns.gxunicom.enabled='1'
        uci -q set smartdns.gxunicom.name='广西联通DNS'
        uci -q set smartdns.gxunicom.ip='221.7.128.68'
        uci -q set smartdns.gxunicom.type='udp'
    fi
    uci -q commit smartdns
fi

# 带宽监控 nlbwmon：默认每 30s 刷新活跃连接计数（避免较长刷新间隔导致统计明显滞后）
if uci -q get nlbwmon.@nlbwmon[0] >/dev/null 2>&1; then
    uci -q set nlbwmon.@nlbwmon[0].refresh_interval='30s'
    uci -q commit nlbwmon
fi

# Bandix 流量监控：默认开启邻居表周期清理（每 120s flush br-lan 的 IPv4/IPv6 邻居表），
# 离线判定阈值 120s。原因：Bandix 0.12.12 只要邻居表中存在非 FAILED 条目（含 STALE）就刷新
# last_online_ts，而 Linux 会长期保留 STALE 条目，导致离线设备一直显示在线；定期清理后
# 离线设备不再被刷新，约 2~4 分钟内转为离线。
if uci -q get bandix.traffic >/dev/null 2>&1; then
    uci -q set bandix.traffic.offline_timeout='120'
    uci -q set bandix.traffic.traffic_neighbor_flush_enable='1'
    uci -q set bandix.traffic.traffic_neighbor_flush_interval='120'
    uci -q commit bandix
fi

# TCP 拥塞控制默认 BBR
sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1
sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1
exit 0
EOF
chmod +x package/base-files/files/etc/uci-defaults/99-custom-defaults
log "已生成首启默认设置脚本：/etc/uci-defaults/99-custom-defaults（含 IPv6/防火墙/BBR/SmartDNS/Argon 默认项）"

# ---------------------- 3a. 修复带宽监控 nlbwmon 控制连接异常 -------------------
# 现象：打开“网络带宽监控”页面查询返回空数据/报错。补充防护：nlbwmon 控制套接字
# 无响应时（进程存活但拒绝连接），nlbwmon-action 的 stdout 为空导致 JSON 解析失败；
# 修复：执行查询前先探测控制套接字，失败则自动重启 nlbwmon 后再查询。
step "修复带宽监控 nlbwmon 控制套接字异常导致 LuCI 页面报 SyntaxError"
NLBW_ACTION="feeds/luci/applications/luci-app-nlbwmon/root/usr/libexec/nlbwmon-action"
if [[ -f "${NLBW_ACTION}" ]]; then
    python3 - "${NLBW_ACTION}" <<'PY'
import sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
if "ensure_nlbwmon" not in text:
    helper = (
        "\n"
        "# 控制套接字无响应时（nlbwmon 进程存活但拒绝连接）自动重启服务后再查询，\n"
        "# 避免 action 输出为空导致 LuCI 前端 JSON 解析报 SyntaxError\n"
        "ensure_nlbwmon() {\n"
        "\t/usr/sbin/nlbw -c list >/dev/null 2>&1 && return 0\n"
        "\tlogger -t nlbwmon \"control socket unavailable, restarting nlbwmon\"\n"
        "\t/etc/init.d/nlbwmon restart >/dev/null 2>&1\n"
        "\tsleep 1\n"
        "\treturn 0\n"
        "}\n"
        "\n"
        "case \"$1\" in\n"
    )
    marker = '\ncase "$1" in\n'
    if marker not in text:
        raise SystemExit("未在 %s 中找到 case 入口" % path)
    text = text.replace(marker, helper, 1)
    for branch in ("\tcommit)\n", "\tdownload)\n", "\tperiods)\n"):
        if branch not in text:
            raise SystemExit("未在 %s 中找到分支：%r" % (path, branch))
        text = text.replace(branch, branch + "\t\tensure_nlbwmon\n", 1)
    open(path, "w", encoding="utf-8").write(text)
    print("nlbwmon-action patched:", path)
else:
    raise SystemExit("未找到 %s（luci-app-nlbwmon 未安装/结构异常）" % path)
PY
    [[ "$(grep -c 'ensure_nlbwmon' "${NLBW_ACTION}")" -ge 4 ]] \
        || die "nlbwmon-action 自动恢复补丁写入失败：${NLBW_ACTION}"
    log "已修补 nlbwmon-action：控制套接字无响应时自动重启 nlbwmon 并重试（避免查询返回空数据）"
else
    die "未找到 ${NLBW_ACTION}，无法修复带宽监控页面报错（请确认 nlbwmon 已由官方 packages feed 提供）"
fi

# 根因（已实测复现）：display.js 的 loadOUI() 在页面加载时请求
# https://raw.githubusercontent.com/jow-/oui-database/master/oui.json，该地址在部分网络
# 环境下返回 503 非 JSON 错误页（如 XML），res.json() 同步抛出 SyntaxError，且 Promise.all
# 未捕获 → 整个“网络带宽监控”页面停留在“加载视图中…”并提示 SyntaxError。
# 修复：loadOUI() 不再依赖外部网络（仅影响 MAC 厂商名显示，不影响流量统计）。
step "修复带宽监控页面因外网 OUI 数据库加载失败抛 SyntaxError（页面无法渲染）"
NLBW_JS="feeds/luci/applications/luci-app-nlbwmon/htdocs/luci-static/resources/view/nlbw/display.js"
if [[ -f "${NLBW_JS}" ]]; then
    python3 - "${NLBW_JS}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
if "外网 OUI 数据库" not in text:
    new_text, n = re.subn(
        r"\tloadOUI\(\) \{.*?\n\t\},\n",
        "\tloadOUI() {\n"
        "\t\t// 外网 OUI 数据库（raw.githubusercontent.com）在部分网络下不可达或返回非 JSON 错误页，\n"
        "\t\t// 未捕获的 SyntaxError 会导致整个带宽监控页面无法渲染；这里跳过远程加载，\n"
        "\t\t// 仅影响 MAC 厂商名显示，不影响流量统计。\n"
        "\t\treturn Promise.resolve();\n"
        "\t},\n",
        text,
        count=1,
        flags=re.S,
    )
    if n != 1:
        raise SystemExit("未在 %s 中找到 loadOUI() 定义" % path)
    open(path, "w", encoding="utf-8").write(new_text)
    print("display.js loadOUI patched:", path)
PY
    grep -q "外网 OUI 数据库" "${NLBW_JS}" \
        || die "display.js loadOUI 补丁写入失败：${NLBW_JS}"
    log "已修补 nlbwmon display.js：loadOUI() 不再请求外部 raw.githubusercontent.com（修复页面 SyntaxError 无法渲染）"
else
    die "未找到 ${NLBW_JS}，无法修复带宽监控页面 SyntaxError（请确认 luci-app-nlbwmon 已由官方 luci feed 提供）"
fi

# ---------------------- 3a2. 修复 nlbwmon 完全不统计 IPv6 流量 -------------------
# 根因：nlbwmon 只统计 local_network 列表内的“本地子网 ↔ 远端”会话，而默认列表中的
# lan 仅解析到 IPv4 地址（relay 模式下 br-lan 没有全局 IPv6 地址，之前只有 fe80::），
# 其余 192.168/172.16/10 均为 IPv4 CIDR，因此所有 IPv6 流量被整体忽略（下载/上传统计
# 明显小于 Bandix 等按接口计数的工具）。修补 nlbwmon init：启动/重载时从当前 IPv6
# 默认路由提取 WAN /64 源前缀（relay 模式下 LAN 终端与 WAN 共用该前缀），自动追加到
# nlbwmon 的 -s local_network 参数中。
step "修补 nlbwmon init：自动注入当前 WAN IPv6 /64 前缀，使带宽监控统计 IPv6 流量"
NLBW_INIT="feeds/packages/net/nlbwmon/files/nlbwmon.init"
if [[ -f "${NLBW_INIT}" ]]; then
    python3 - "${NLBW_INIT}" <<'PY'
import sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
if "add_wan6_prefix" not in text:
    helper = r'''
# 追加当前 WAN IPv6 /64 前缀（relay 模式下 LAN 终端与 WAN 同前缀），修复 IPv6 流量漏计
ipv6_prefix64() {
	echo "$1" | awk '{
		n = split($0, p, "::");
		if (n == 1) {
			split($0, g, ":");
		} else {
			l = (p[1] == "") ? 0 : split(p[1], lh, ":");
			r = (p[2] == "") ? 0 : split(p[2], rh, ":");
			idx = 1;
			for (i = 1; i <= l; i++) g[idx++] = lh[i];
			for (i = 1; i <= 8 - l - r; i++) g[idx++] = "0";
			for (i = 1; i <= r; i++) g[idx++] = rh[i];
		}
		printf "%s:%s:%s:%s", g[1], g[2], g[3], g[4];
	}'
}

add_wan6_prefix() {
	local pfx dev addr base seen
	seen=" "
	for pfx in $(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "from") print $(i+1)}'); do
		case "$pfx" in
			*:*/*) ;;
			*) continue ;;
		esac
		case "$pfx" in
			fe80:*|::/*) continue ;;
		esac
		case "$seen" in
			*" $pfx "*) continue ;;
		esac
		seen="$seen$pfx "
		procd_append_param command '-s' "$pfx"
	done
	for dev in $(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") print $(i+1)}' | sort -u); do
		for addr in $(ip -6 addr show dev "$dev" scope global 2>/dev/null | sed -n 's/.*inet6 \([0-9a-fA-F:]*\)\/64 .*/\1/p'); do
			base="$(ipv6_prefix64 "$addr")"
			[ -n "$base" ] || continue
			pfx="${base}::/64"
			case "$seen" in
				*" $pfx "*) continue ;;
			esac
			seen="$seen$pfx "
			procd_append_param command '-s' "$pfx"
		done
	done
}
'''
    parse_fn = 'parse_config() {\n'
    if parse_fn not in text:
        raise SystemExit("未在 %s 中找到 parse_config()" % path)
    text = text.replace(parse_fn, helper + '\n' + parse_fn, 1)
    cfg_anchor = '\tconfig_list_foreach "$cfg" local_network add_subnet\n'
    if cfg_anchor not in text:
        raise SystemExit("未在 %s 中找到 local_network 配置行" % path)
    text = text.replace(cfg_anchor, cfg_anchor + '\tadd_wan6_prefix\n', 1)
    open(path, "w", encoding="utf-8").write(text)
    print("nlbwmon init patched:", path)
else:
    print("nlbwmon init already patched")
PY
    [[ "$(grep -c 'add_wan6_prefix' "${NLBW_INIT}")" -ge 2 ]] \
        || die "nlbwmon init IPv6 前缀注入补丁写入失败：${NLBW_INIT}"
    log "已修补 nlbwmon init：自动追加当前 WAN IPv6 /64 前缀作为本地子网（修复 IPv6 流量完全不统计）"
else
    die "未找到 ${NLBW_INIT}，无法修复 IPv6 流量漏计（请确认 luci-app-nlbwmon 已由官方 luci feed 提供）"
fi

# ---------------------- 3b. 修复 SmartDNS 状态显示误判 -------------------------
step "修复 luci-app-smartdns 状态轮询 Bug（Promise.all 返回数组恒为真，导致未启用也显示运行中）"
SD_JS="feeds/luci/applications/luci-app-smartdns/htdocs/luci-static/resources/view/smartdns/smartdns.js"
if [[ -f "${SD_JS}" ]]; then
    python3 - "${SD_JS}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
new_text, count = re.subn(
    r"function smartdnsServiceStatus\(\)\s*\{\s*return Promise\.all\(\[\s*getServiceStatus\(\)\s*\]\);\s*\}",
    "function smartdnsServiceStatus() {\n\treturn getServiceStatus();\n}",
    text,
)
if count:
    text = new_text
# 额外兜底：即使上游改回 Promise.all 返回数组，也正确取第一项
new_text2, count2 = re.subn(
    r"(view\.innerHTML\s*=\s*smartdnsRenderStatus\()res(\))",
    r"\1Array.isArray(res) ? res[0] : res\2",
    text,
)
if count2:
    text = new_text2
if count or count2:
    open(path, "w", encoding="utf-8").write(text)
print("smartdns status patch:", count, count2)
PY
    log "已修复 SmartDNS 状态显示误判：${SD_JS}"
else
    warn "未找到 ${SD_JS}，跳过 SmartDNS 状态显示修复"
fi

step "修复 SmartDNS 表格表头重复、移除设置区重复的「常规设置」说明行，并设置默认本地端口 6053"
if [[ -f "${SD_JS}" ]]; then
    python3 - "${SD_JS}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()

# 1) 关闭各 GridSection 的说明行：新版 LuCI 会把 option.description 渲染成额外一行，
#    在 Argon 下与表头样式相同，表现为表头“启用 / DNS服务器名称 / ip / 端口 / 类型 / 服务器组”重复
anchors = [
    ('s = m.section(form.GridSection, "server",', "s"),
    ("o = s.taboption('files', form.SectionValue, '__files__', form.GridSection, 'download-file',", "ss"),
    ("o = s.taboption('domain-rule-list', form.SectionValue, '__domain-rule-list__', form.GridSection, 'domain-rule-list',", "ss"),
    ("o = s.taboption('ip-rule-list', form.SectionValue, '__ip-rule-list__', form.GridSection, 'ip-rule-list',", "ss"),
]
patched = 0
for anchor, var in anchors:
    pos = text.find(anchor)
    if pos < 0:
        # OpenWrt 25.12 官方 luci-app-smartdns 已移除部分旧表格（如 ip-rule-list），缺失即跳过
        print(f"smartdns table anchor not found, skipped: {anchor[:48]}")
        continue
    m = re.search(rf"(?m)^[ \t]*{re.escape(var)}\.sortable = true;[ \t]*$", text[pos:])
    if not m:
        print(f"smartdns sortable not found, skipped: {anchor[:48]}")
        continue
    insert_at = pos + m.end()
    if f"{var}.nodescriptions = true;" not in text[insert_at:insert_at + 160]:
        text = text[:insert_at] + f"\n\t\t{var}.nodescriptions = true;" + text[insert_at:]
        patched += 1

# 2) 默认本地端口 53 -> 6053
text, n_port = re.subn(
    r'(form\.Value, "port", _\("Local Port"\),[\s\S]*?o\.placeholder = )53(;\s*\n\s*o\.default = )53;',
    r'\g<1>6053\g<2>6053;',
    text,
)
if n_port != 1:
    raise SystemExit("未找到 SmartDNS Local Port 默认值定义")

# 3) 移除「设置」分区下重复的“常规设置”说明行（cbi-section-descr），下方已有同名标签页
text, n_desc = re.subn(
    r'(s\s*=\s*m\.section\(\s*form\.TypedSection\s*,\s*"smartdns"\s*,\s*_\(\s*"Settings"\s*\))\s*,\s*_\(\s*"General Settings"\s*\)\s*\)',
    r'\1)',
    text,
    count=1,
)
if n_desc != 1:
    print("smartdns section description anchor not found, skipped")
open(path, "w", encoding="utf-8").write(text)
print("smartdns nodescriptions patched:", patched, "port default patched:", n_port, "duplicate descr removed:", n_desc)
PY
    log "已关闭 SmartDNS 表格重复表头、移除设置区重复的「常规设置」说明行并设置默认本地端口 6053：${SD_JS}"
else
    warn "未找到 ${SD_JS}，跳过 SmartDNS 表格与默认端口修复"
fi

# ---------------------- 3c. Argon 登录页品牌 / 居中卡片 / 圆角 200% / 默认壁纸 -----
step "配置 Argon 主题：登录页居中卡片、界面圆角 200%、显示 argon.svg 图标 + TypoGraphica 字标、壁纸来源 Bing"
ARGON_DIR="package/custom/luci-theme-argon"
ARGON_CSS="${ARGON_DIR}/htdocs/luci-static/argon/css/base.css"
ARGON_CFG="${ARGON_DIR}/root/etc/config/argon"
ARGON_ICON="${ARGON_DIR}/htdocs/luci-static/argon/img/argon.svg"
ARGON_ICON_SRC="${BUILDER_ROOT}/vendor/argon/argon.svg"
[[ -f "${ARGON_CSS}" ]] || die "未找到 Argon 样式文件：${ARGON_CSS}（请确认步骤二已拉取 luci-theme-argon）"
[[ -f "${ARGON_CFG}" ]] || die "未找到 Argon 默认配置文件：${ARGON_CFG}（请确认步骤二已拉取 luci-theme-argon）"
[[ -f "${ARGON_ICON_SRC}" ]] || die "未找到内置 Argon 登录页图标：${ARGON_ICON_SRC}"

# 用仓库内置的 argon.svg 覆盖主题自带图标，确保登录页左侧显示指定 SVG 图标
mkdir -p "$(dirname "${ARGON_ICON}")"
cp -f "${ARGON_ICON_SRC}" "${ARGON_ICON}"
[[ -s "${ARGON_ICON}" ]] || die "Argon 登录页图标写入失败：${ARGON_ICON}"

python3 - "${ARGON_CSS}" "${ARGON_CFG}" <<'PY'
import re, sys

css_path, cfg_path = sys.argv[1:3]

# 1) 登录页品牌：保留 Argon 默认布局（图标在左、文字在右），图标不再隐藏（显示 argon.svg），
#    文字沿用侧栏同一 TypoGraphica 字体与字号（1.8rem）
css = open(css_path, "r", encoding="utf-8").read()
marker = "/* custom: Argon login brand icon (argon.svg) + TypoGraphica wordmark */"
if marker not in css:
    css, n_var = re.subn(
        r"--login-brand-font:\s*var\(--font-family-sans-serif\)",
        "--login-brand-font: var(--font-family-brand)",
        css,
    )
    css = css.rstrip() + "\n\n" + marker + """
.login-page .login-form .brand .icon {
\tdisplay: block;
\tflex: 0 0 auto;
}
.login-page .login-form .brand .brand-text {
\tfont-family: var(--font-family-brand);
\tfont-size: 1.8rem;
\tfont-weight: normal;
}
"""
    open(css_path, "w", encoding="utf-8").write(css)
    print("argon login brand css patched; login-brand-font vars:", n_var)
else:
    print("argon login brand css already patched")

# 2) 包默认配置：壁纸来源 bing、登录页样式居中卡片（centered）、界面圆角 200%（radius_scale=2）
cfg = open(cfg_path, "r", encoding="utf-8").read()

def set_option(text, key, value):
    pat = rf"(?m)^([ \t]*option[ \t]+{re.escape(key)}[ \t]+)\S+"
    new, n = re.subn(pat, lambda m: f"{m.group(1)}'{value}'", text)
    if n == 0:
        new, n = re.subn(
            r"(?m)^(config[ \t]+global[ \t]*\n)",
            lambda m: m.group(1) + f"\toption {key} '{value}'\n",
            text,
            count=1,
        )
    if n == 0:
        raise SystemExit(f"无法在 Argon 默认配置中设置 {key}")
    return new

for key, value in (("online_wallpaper", "bing"), ("login_style", "centered"), ("radius_scale", "2")):
    cfg = set_option(cfg, key, value)
open(cfg_path, "w", encoding="utf-8").write(cfg)
print("argon default config patched: online_wallpaper=bing login_style=centered radius_scale=2")
PY

grep -q "custom: Argon login brand icon (argon.svg) + TypoGraphica wordmark" "${ARGON_CSS}" \
    || die "Argon 登录页品牌样式补丁未生效：${ARGON_CSS}"
if grep -q -- "--login-brand-font: var(--font-family-sans-serif)" "${ARGON_CSS}"; then
    die "Argon 登录页品牌字体变量仍为 sans-serif，补丁未生效：${ARGON_CSS}"
fi
if grep -qE '\.brand \.icon *\{[^}]*display: *none' "${ARGON_CSS}"; then
    die "Argon 登录页图标仍被 CSS 隐藏，补丁未生效：${ARGON_CSS}"
fi
grep -q "<svg" "${ARGON_ICON}" || die "Argon 登录页图标文件内容异常（非 SVG）：${ARGON_ICON}"
grep -qE "^[[:space:]]*option[[:space:]]+online_wallpaper[[:space:]]+'bing'" "${ARGON_CFG}" \
    || die "Argon 默认壁纸来源未设置为 bing：${ARGON_CFG}"
grep -qE "^[[:space:]]*option[[:space:]]+login_style[[:space:]]+'centered'" "${ARGON_CFG}" \
    || die "Argon 登录页样式未设置为居中卡片（centered）：${ARGON_CFG}"
grep -qE "^[[:space:]]*option[[:space:]]+radius_scale[[:space:]]+'2'" "${ARGON_CFG}" \
    || die "Argon 界面圆角未设置为 200%（radius_scale=2）：${ARGON_CFG}"
log "已配置 Argon：登录页居中卡片、界面圆角 200%、显示 argon.svg 图标 + TypoGraphica 字标、壁纸来源=Bing"

# ---------------------- 3d. OAF 行为管理默认关闭 TCP 连接重置 / 应用过滤 / 上网控制 -----
step "设置 OAF 行为管理默认值：TCP 连接重置=关、应用过滤=关、上网控制=关"
OAF_INIT="package/custom/open-app-filter/files/appfilter.init"
[[ -f "${OAF_INIT}" ]] || die "未找到 OAF 初始化脚本：${OAF_INIT}（请确认步骤二已拉取 appfilter）"
python3 - "${OAF_INIT}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
repls = [
    (r"(?m)^(\s*option\s+tcp_rst\s+)'1'", r"\1'0'"),
    (r"(?ms)(config appfilter appfilter\n\s*option enable )1\b", r"\g<1>0"),
    (r"(?ms)(config macfilter macfilter\n\s*option enable )1\b", r"\g<1>0"),
    (r"(?ms)(ensure_config_file /etc/config/macfilter <<'EOF'\nconfig global 'global'\n\s*option enable )'1'", r"\g<1>'0'"),
]
for pat, repl in repls:
    text, n = re.subn(pat, repl, text)
    if n != 1:
        raise SystemExit(f"appfilter.init 默认值补丁匹配异常（期望 1 处，实际 {n}）：{pat}")
open(path, "w", encoding="utf-8", newline="\n").write(text)
print("appfilter.init defaults patched: tcp_rst=0 appfilter=0 macfilter=0")
PY
grep -qE "option[[:space:]]+tcp_rst[[:space:]]+'0'" "${OAF_INIT}" || die "OAF 默认未关闭 TCP 连接重置：${OAF_INIT}"
if grep -qE "option[[:space:]]+tcp_rst[[:space:]]+'1'" "${OAF_INIT}"; then
    die "OAF 仍默认开启 TCP 连接重置：${OAF_INIT}"
fi
if grep -A1 -E "config appfilter appfilter" "${OAF_INIT}" | grep -qE "option enable 1"; then
    die "OAF 仍默认开启应用过滤：${OAF_INIT}"
fi
if grep -A1 -E "config macfilter macfilter" "${OAF_INIT}" | grep -qE "option enable 1"; then
    die "OAF 仍默认开启上网控制：${OAF_INIT}"
fi
if grep -A1 -E "config global 'global'" "${OAF_INIT}" | grep -qE "option enable '1'"; then
    die "macfilter 全局开关仍默认开启：${OAF_INIT}"
fi
log "OAF 默认已关闭：TCP 连接重置=0、应用过滤=0、上网控制=0"

# ---------------------- 3e. 修复 DDNSTO 页面宽度被限制（未铺满页面） ---------------
step "修复 DDNSTO 页面宽度：移除内部 max-w-5xl（1024px）宽度限制，使页面铺满 LuCI 内容区"
DDNSTO_JS="package/custom/luci-app-ddnsto/root/www/luci-static/ddnsto/index.js"
[[ -f "${DDNSTO_JS}" ]] || die "未找到 DDNSTO 前端脚本：${DDNSTO_JS}（请确认步骤二已拉取 luci-app-ddnsto）"
python3 - "${DDNSTO_JS}" <<'PY'
import sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
old = ".max-w-5xl{max-width:var(--container-5xl)}"
new = ".max-w-5xl{max-width:none}"
if old in text:
    text = text.replace(old, new, 1)
    open(path, "w", encoding="utf-8").write(text)
    print("ddnsto max-width cap removed")
elif new in text:
    print("ddnsto max-width cap already removed")
else:
    raise SystemExit("未在 DDNSTO 前端脚本中找到 .max-w-5xl 宽度样式")
PY
grep -qF ".max-w-5xl{max-width:none}" "${DDNSTO_JS}" || die "DDNSTO 页面宽度修复未生效：${DDNSTO_JS}"
log "DDNSTO 页面已铺满内容区（.max-w-5xl 最大宽度限制由 64rem 改为 none）"


# ---------------------- 3f. 状态概览页新增 温度 / CPU 使用率 ----------------------
step "状态概览页增强：新增「温度」（架构与目标平台之间）与「CPU 使用率（%）」（平均负载下方）"
CPU_TEMP_SCRIPT="package/base-files/files/usr/libexec/cpu-temp"
mkdir -p "$(dirname "${CPU_TEMP_SCRIPT}")"
cat > "${CPU_TEMP_SCRIPT}" <<'EOF'
#!/bin/sh
# 输出 CPU 温度（毫摄氏度）：优先使用 CPU 专属 hwmon 驱动（coretemp/k10temp/zenpower/cpu_thermal），
# 找不到时回退到第一个 thermal_zone；无传感器时无输出、退出码 0。
found=0
max=0
for hw in /sys/class/hwmon/hwmon*; do
	[ -r "$hw/name" ] || continue
	name="$(cat "$hw/name" 2>/dev/null)"
	case "$name" in
		coretemp|k10temp|zenpower|cpu_thermal|cpu-thermal|soc_thermal|soc-thermal) ;;
		*) continue ;;
	esac
	for f in "$hw"/temp*_input; do
		[ -r "$f" ] || continue
		v="$(cat "$f" 2>/dev/null)"
		case "$v" in ''|*[!0-9-]*) continue ;; esac
		found=1
		[ "$v" -gt "$max" ] && max="$v"
	done
done
if [ "$found" -eq 0 ]; then
	for z in /sys/class/thermal/thermal_zone*/temp; do
		[ -r "$z" ] || continue
		v="$(cat "$z" 2>/dev/null)"
		case "$v" in ''|*[!0-9-]*) continue ;; esac
		max="$v"
		found=1
		break
	done
fi
[ "$found" -eq 1 ] && [ "$max" -gt 0 ] && echo "$max"
exit 0
EOF
chmod +x "${CPU_TEMP_SCRIPT}"
grep -q 'coretemp|k10temp' "${CPU_TEMP_SCRIPT}" \
    || die "CPU 温度采集脚本写入失败：${CPU_TEMP_SCRIPT}"

LUCI_STATUS_JS="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/10_system.js"
LUCI_STATUS_ACL="feeds/luci/modules/luci-mod-status/root/usr/share/rpcd/acl.d/luci-mod-status-index.json"
[[ -f "${LUCI_STATUS_JS}" ]] || die "未找到 LuCI 状态概览脚本：${LUCI_STATUS_JS}"
[[ -f "${LUCI_STATUS_ACL}" ]] || die "未找到 LuCI 状态概览 ACL：${LUCI_STATUS_ACL}"

python3 - "${LUCI_STATUS_JS}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()

if "cpuPrev" in text:
    if "CPU 温度" in text:
        open(path, "w", encoding="utf-8", newline="\n").write(text.replace("_('CPU 温度')", "_('温度')"))
        print("status overview js label normalized")
    else:
        print("status overview js already patched")
    sys.exit(0)

# 1) 插入 CPU 使用率计算辅助函数（置于 baseclass.extend 之前）
anchor = "return baseclass.extend({"
assert anchor in text, "未找到 return baseclass.extend 锚点"
helpers = (
    "var cpuPrev = null;\n\n"
    "function readCpuStat(str) {\n"
    "\tif (!str)\n"
    "\t\treturn null;\n\n"
    "\tvar m = str.match(/^cpu\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)/m);\n"
    "\tif (!m)\n"
    "\t\treturn null;\n\n"
    "\tvar total = 0;\n"
    "\tfor (var i = 1; i <= 7; i++)\n"
    "\t\ttotal += parseInt(m[i], 10);\n\n"
    "\treturn { total: total, idle: parseInt(m[4], 10) + parseInt(m[5], 10) };\n"
    "}\n\n"
    "function calcCpuUsage(a, b) {\n"
    "\tif (!a || !b)\n"
    "\t\treturn null;\n\n"
    "\tvar dt = b.total - a.total,\n"
    "\t    di = b.idle - a.idle;\n"
    "\tif (dt <= 0)\n"
    "\t\treturn null;\n\n"
    "\treturn Math.max(0, Math.min(100, 100 * (dt - di) / dt));\n"
    "}\n\n"
)
text = text.replace(anchor, helpers + anchor, 1)

# 2) 替换 load()（读取 /proc/stat 与 /usr/libexec/cpu-temp，计算 CPU 使用率）
start = text.find("load: function() {")
if start < 0:
    start = text.find("load:function(){")
render_pos = text.find("render:", start)
assert start >= 0 and render_pos > start, "未找到 load/render 锚点"
render_line_start = text.rfind("\n", 0, render_pos) + 1
new_load = (
    "load: function() {\n"
    "\t\tvar tempCall = L.resolveDefault(fs.exec('/usr/libexec/cpu-temp', []), null).then(function(r) {\n"
    "\t\t\treturn (r && r.code === 0 && r.stdout) ? parseInt(String(r.stdout).trim(), 10) : null;\n"
    "\t\t}).catch(function() {\n"
    "\t\t\treturn null;\n"
    "\t\t});\n\n"
    "\t\treturn Promise.all([\n"
    "\t\t\tL.resolveDefault(callSystemBoard(), {}),\n"
    "\t\t\tL.resolveDefault(callSystemInfo(), {}),\n"
    "\t\t\tL.resolveDefault(callLuciVersion(), { revision: _('unknown version'), branch: 'LuCI' }),\n"
    "\t\t\tL.resolveDefault(callGetUnixtime(), 0),\n"
    "\t\t\tuci.load('system'),\n"
    "\t\t\tL.resolveDefault(fs.read('/proc/stat'), ''),\n"
    "\t\t\ttempCall\n"
    "\t\t]).then(function(res) {\n"
    "\t\t\tvar cur = readCpuStat(res[5]);\n"
    "\t\t\tres.push(null);\n"
    "\t\t\tif (!cur)\n"
    "\t\t\t\treturn res;\n"
    "\t\t\tif (cpuPrev) {\n"
    "\t\t\t\tres[7] = calcCpuUsage(cpuPrev, cur);\n"
    "\t\t\t\tcpuPrev = cur;\n"
    "\t\t\t\treturn res;\n"
    "\t\t\t}\n"
    "\t\t\treturn new Promise(function(resolve) { setTimeout(resolve, 300); }).then(function() {\n"
    "\t\t\t\treturn L.resolveDefault(fs.read('/proc/stat'), '');\n"
    "\t\t\t}).then(function(s2) {\n"
    "\t\t\t\tvar cur2 = readCpuStat(s2);\n"
    "\t\t\t\tif (cur2) {\n"
    "\t\t\t\t\tres[7] = calcCpuUsage(cur, cur2);\n"
    "\t\t\t\t\tcpuPrev = cur2;\n"
    "\t\t\t\t}\n"
    "\t\t\t\treturn res;\n"
    "\t\t\t});\n"
    "\t\t});\n"
    "\t},\n\n"
)
text = text[:start] + new_load + text[render_line_start:]

# 3) render() 内增加 cputemp / cpuusage 变量与显示字符串
pat_rv = re.compile(r"(unixtime\s*=\s*data\[3\])\s*;")
new_rv = (
    "\\1,\n"
    "\t\t    cputemp = data[6],\n"
    "\t\t    cpuusage = data[7];\n\n"
    "\t\tvar cputempstr = (typeof cputemp === 'number' && isFinite(cputemp) && cputemp > 0) ? (cputemp / 1000).toFixed(1) + ' °C' : null;\n"
    "\t\tvar cpuusagestr = (typeof cpuusage === 'number' && isFinite(cpuusage)) ? Math.round(cpuusage) + ' %' : null;"
)
text, n = pat_rv.subn(new_rv, text, count=1)
assert n == 1, "未找到 unixtime = data[3] 锚点"

# 4) 字段：在「目标平台」上方插入「温度」（紧随「架构」之后）
pat_f1 = re.compile(r"(?m)^(\s*)_\('Target Platform'\),")
text, n = pat_f1.subn(lambda m: f"{m.group(1)}_('温度'),            cputempstr,\n{m.group(1)}_('Target Platform'),", text, count=1)
assert n == 1, "未找到 Target Platform 字段锚点"

# 5) 字段：在「平均负载」下方追加「CPU 使用率（%）」
pat_f2 = re.compile(r"(systeminfo\.load\[2\]\s*/\s*65535\.0\s*\)\s*:\s*null)")
text, n = pat_f2.subn(lambda m: m.group(1) + ",\n\t\t\t_('CPU usage (%)'),   cpuusagestr", text, count=1)
assert n == 1, "未找到 Load Average 字段锚点"

assert "_('温度')" in text and "_('CPU usage (%)')" in text
open(path, "w", encoding="utf-8", newline="\n").write(text)
print("status overview js patched")
PY
grep -qF "_('温度')" "${LUCI_STATUS_JS}" || die "状态概览「温度」补丁未生效：${LUCI_STATUS_JS}"
grep -qF "cpu-temp" "${LUCI_STATUS_JS}" || die "状态概览 CPU 温度采集调用未生效：${LUCI_STATUS_JS}"

python3 - "${LUCI_STATUS_ACL}" <<'PY'
import json, re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
if '"/usr/libexec/cpu-temp"' in text:
    print("status overview acl already patched")
    sys.exit(0)

m = re.search(r'("/proc/sys/net/netfilter/nf_conntrack_max"\s*:\s*\[\s*"read"\s*\]),', text)
assert m, "未找到 status overview ACL 的 nf_conntrack_max 锚点"
insert = (
    m.group(1)
    + ',\n\t\t\t\t"/proc/stat": [ "read" ]'
    + ',\n\t\t\t\t"/usr/libexec/cpu-temp": [ "exec" ],'
)
text = text[:m.start()] + insert + text[m.end():]

old_ubus = '"file": [ "list", "read" ],'
assert old_ubus in text, "未找到 status overview ACL 的 ubus file list/read 锚点"
text = text.replace(old_ubus, '"file": [ "list", "read", "exec" ],', 1)

json.loads(text)
open(path, "w", encoding="utf-8", newline="\n").write(text)
print("status overview acl patched")
PY
grep -qF "/usr/libexec/cpu-temp" "${LUCI_STATUS_ACL}" || die "状态概览 ACL 未放行 cpu-temp：${LUCI_STATUS_ACL}"
log "状态概览页已增强：新增「温度」（位于「架构」下方、「目标平台」上方；优先 coretemp/k10temp 等 hwmon，回退 thermal_zone，脚本 /usr/libexec/cpu-temp）与「CPU 使用率（%）」（位于「平均负载」下方；/proc/stat 采样差值计算）；ACL 已放行 /proc/stat 读取与 cpu-temp 执行"

# ---------------------- 4. 移除官方默认包中不需要的组件 ------------------------
step "从官方默认包清单移除 Design 主题 / KMS / FTP / IP-MAC 绑定 / Bootstrap 主题 / DDNS"
TARGET_MK="include/target.mk"
REMOVE_PKGS=(
    luci-theme-design luci-app-design-config
    luci-app-vlmcsd
    luci-app-vsftpd
    luci-app-arpbind
    luci-theme-bootstrap
    luci-app-ddns ddns-scripts ddns-scripts-services
    ddns-scripts_aliyun ddns-scripts_dnspod luci-i18n-ddns-zh-cn
)
if [[ -f "${TARGET_MK}" ]]; then
    # 先移除 DEFAULT_PACKAGES.router 中的默认勾选，避免 make defconfig 自动启用
    for pkg in "${REMOVE_PKGS[@]}"; do
        sed -i -E "s/(^|[[:space:]])${pkg}([[:space:]]|$)/\\1\\2/g" "${TARGET_MK}"
    done
    log "已从 ${TARGET_MK} 的默认包清单移除：${REMOVE_PKGS[*]}"
else
    warn "未找到 ${TARGET_MK}，将仅依赖 config/X86_64.config 中的 =n 配置禁用"
fi

# ---------------------- 4b. 移除 LuCI 集合对 Bootstrap 主题的强制依赖 ----------
# luci-light 等集合包默认 DEPENDS +luci-theme-bootstrap，仅设 =n 会被依赖重新拉起，
# 因此构建前删除所有 Makefile 中的 +luci-theme-bootstrap 依赖（保留主题包自身）。
step "删除 Feeds/插件 Makefile 中对 +luci-theme-bootstrap 的依赖（保留 Argon 主题）"
python3 - <<'PY'
import os, re, subprocess

def find_refs(dirs):
    files = []
    for d in dirs:
        res = subprocess.run(
            ["grep", "-rlE", r"\+luci-theme-bootstrap([[:space:]]|$)", d, "--include=Makefile"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        if res.returncode not in (0, 1):
            raise SystemExit(f"grep failed in {d}: exit {res.returncode}")
        for path in res.stdout.splitlines():
            if path.endswith("/luci-theme-bootstrap/Makefile"):
                continue
            files.append(path)
    return sorted(set(files))

dirs = [d for d in ("feeds", "package/custom") if os.path.isdir(d)]
files = find_refs(dirs)
pat = re.compile(r"(?<!\S)\+luci-theme-bootstrap(?!\S)")
changed = []
for path in files:
    text = open(path, "r", encoding="utf-8").read()
    new = pat.sub("", text)
    # 清理因删除依赖后只剩续行符/空白的行，避免破坏 Makefile 续行结构
    new = re.sub(r"(?m)^[ \t]*\\[ \t]*\n", "", new)
    new = re.sub(r"(?m)^[ \t]+$", "", new)
    if new != text:
        open(path, "w", encoding="utf-8").write(new)
        changed.append(path)

left = find_refs(dirs)
print(f"bootstrap refs found: {len(files)}, patched: {len(changed)}, left: {len(left)}")
for path in changed:
    print("  patched:", path)
for path in left:
    print("  left:", path)
PY
log "已处理 +luci-theme-bootstrap 依赖（保留 luci-theme-bootstrap 主题包自身）"

# ---------------------- 5. MultiWAN3 仅保留规则配置 ----------------------------
step "精简 MultiWAN3 默认配置：移除 interface / member / policy，仅保留 rule（及 globals）"
MWAN3_CFG=""
while IFS= read -r f; do
    [[ -n "${f}" ]] && { MWAN3_CFG="${f}"; break; }
done < <(find -L package -maxdepth 8 -type f -path '*/mwan3/files/etc/config/mwan3' 2>/dev/null | sort)

if [[ -n "${MWAN3_CFG}" ]]; then
    python3 - "${MWAN3_CFG}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
# 按 config 段切分，保留段首注释；仅移除 interface / member / policy 段
sections = re.split(r"(?m)^(?=config\s+)", text)
kept = []
for sec in sections:
    m = re.match(r"config\s+(\S+)", sec)
    if m and m.group(1) in ("interface", "member", "policy"):
        continue
    kept.append(sec.rstrip())
out = "\n\n".join(s for s in kept if s.strip()) + "\n"
open(path, "w", encoding="utf-8").write(out)
PY
    log "已精简 MultiWAN3 默认配置：${MWAN3_CFG}（仅保留 globals 与 rule）"
else
    warn "未找到 mwan3 默认配置文件（*/mwan3/files/etc/config/mwan3），跳过精简"
fi

# ---------------------- 6. 结果回显 --------------------------------------------
step "默认设置汇总"
log "后台 IP：${LAN_IP}"
if [[ -z "${ROOT_PASSWORD}" ]]; then
    log "默认密码：空（首次登录无需密码）"
else
    log "默认密码：${ROOT_PASSWORD}"
fi
log "主机名：${FW_HOSTNAME}"
log "时区：${TZ_NAME}（${TZ_CODE}）"
log "主题：${DEFAULT_THEME} / 语言：${DEFAULT_LANG}"
log "构建信息：GitHub 用户=${BUILD_OWNER} / 构建时间=${BUILD_TIME}（状态概览固件版本同步显示）"
log "状态概览增强：温度（架构下方/目标平台上方）与 CPU 使用率（平均负载下方，整数显示）；构建时间精确到分钟"
log "网络默认：LAN 不委派 IPv6 前缀 / 禁用 IPv6 前缀分配长度 / RA+NDP=relay、DHCPv6=disabled、移除 ra_flags；WAN 网关跃点=1；WAN 口持久 accept_ra=2（sysctl.d + hotplug + 首启）；WAN6 proto='dhcpv6'（reqaddress='try' / reqprefix='auto' / sourcefilter='0' / delegate='1'）/ DHCP 主接口=wan6 且 RA+DHCPv6+NDP=relay；odhcp6c 升级至上游 master 3f07195（2026-12-11，非阻塞 poll 主循环，修复仅 RA 上游 RA 饥饿）"
log "主题默认：Argon 登录页样式=居中卡片、界面圆角=200%、品牌显示 argon.svg 图标 + TypoGraphica 字标（1.8rem）、壁纸来源=Bing"
log "防火墙默认：输入+出站+转发=ACCEPT；firewall4 已打全锥形 NAT 补丁（默认 fullcone='1'，nftables fullcone 表达式 + kmod-nft-fullcone）；tcpcca 由 sysctl 实现 BBR；系统默认 TCP 拥塞控制=BBR"
log "IPv6 统计修复：/etc/hotplug.d/iface/91-lan-ipv6-prefix 按 WAN IPv6 前缀维护 br-lan 全局 /64 并重载 nlbwmon（Bandix 识别 LAN IPv6 网段 + nlbwmon 统计 IPv6 流量）"
log "带宽监控修复：nlbwmon display.js 的 loadOUI() 不再请求外网 OUI 数据库（修复页面 SyntaxError 无法渲染）；nlbwmon-action 查询前探测控制套接字，失败时自动重启 nlbwmon 并重试；nlbwmon init 自动追加 WAN IPv6 /64 本地子网（修复 IPv6 流量漏计）"
log "Bandix 默认：offline_timeout=120s、邻居表周期清理=开（traffic_neighbor_flush_interval=120s），避免 STALE 邻居条目导致离线设备一直显示在线"
log "SmartDNS 默认：上游=阿里/腾讯/114/广西联通(221.7.128.68)（已移除 1.1.1.1）；域名预加载=1 / 缓存过期服务=0 / 缓存大小=7777777 / 持久化缓存=0 / 域名 TTL 最小=120 最大=3600；仪表盘 smartdns-ui=开（ui_port=6080）；nlbwmon 刷新间隔=30s"
log "AdGuardHome 默认：无自定义域名（rewrites=[]）；EDNS 客户端子网=开、DNSSEC=开、缓存大小=7777777 字节、覆盖最小 TTL=120s、覆盖最大 TTL=3600s、乐观缓存=关；后备 DNS=223.5.5.5；拦截响应 TTL=30s；查询日志与统计忽略域名=开启（||wpad.lan^、||*.in-addr.arpa^、||*.ip6.arpa^）；私有反向 DNS 解析器=开、客户端 IP 地址反向查找=开、私有反向 DNS 服务器自动指向本机 dnsmasq（dnsmasq-upstream=127.0.0.1:53，exchange=127.0.0.1:<dnsmasq端口>）；默认重定向模式=dnsmasq-upstream（作为 dnsmasq 上游服务器）"
log "DNS 防绕过：fw4 nftables 将 LAN 侧全部 53 端口请求（IPv4/IPv6、UDP/TCP）透明重定向到本机 dnsmasq:53；DHCP option 6 显式通告 LAN IP=${LAN_IP}"
log "dnsmasq 限制默认：EDNS0 数据包大小=1232、最大并发查询数=300、缓存条目=1000、最小缓存 TTL=120s、最大缓存 TTL=3600s"
log "AdGuardHome 默认拦截清单：仅保留 GXLCLC/Ad-blocking-list 推荐的 3 个清单"
log "OAF 默认：TCP 连接重置=关 / 应用过滤=关 / 上网控制=关"
log "DDNSTO 页面：移除 1024px 宽度限制，铺满 LuCI 内容区"
