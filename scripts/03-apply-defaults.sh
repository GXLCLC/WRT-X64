#!/usr/bin/env bash
# ==============================================================================
# 步骤三：独立默认设置脚本（可由用户直接修改下方变量）
# 负责：默认后台 IP / 默认密码 / 主机名 / 时区 / 默认主题与中文语言
# 由工作流在拉取源码后调用，直接替换源码中的配置与密码文件
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

# ------------------------------ 可自定义参数 -----------------------------------
LAN_IP="${LAN_IP:-192.168.2.1}"          # 默认后台 IP
ROOT_PASSWORD="${ROOT_PASSWORD:-12345678}" # 默认 root 密码
FW_HOSTNAME="${FW_HOSTNAME:-OpenWrt}"     # 默认主机名
TZ_NAME="${TZ_NAME:-Asia/Shanghai}"       # 时区名称
TZ_CODE="${TZ_CODE:-CST-8}"               # 时区代码
DEFAULT_THEME="${DEFAULT_THEME:-argon}"   # 默认 LuCI 主题（Argon）
DEFAULT_LANG="${DEFAULT_LANG:-zh_cn}"     # 默认 LuCI 语言（简体中文）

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

# ---------------------- 2. 默认 root 密码 --------------------------------------
step "写入默认 root 密码（替换源码 etc/shadow）"
SHADOW="package/base-files/files/etc/shadow"
[[ -f "${SHADOW}" ]] || die "未找到 ${SHADOW}（源码结构异常）"
command -v openssl >/dev/null 2>&1 || die "缺少 openssl 命令，无法生成密码哈希"

PASS_HASH="$(openssl passwd -6 "${ROOT_PASSWORD}")"
[[ "${PASS_HASH}" == '$6$'* ]] || die "密码哈希生成异常（期望 SHA-512 crypt）：${PASS_HASH}"
{
    printf 'root:%s:0:0:99999:7:::\n' "${PASS_HASH}"
    printf '%s\n' 'daemon:*:0:0:99999:7:::' \
                  'ftp:*:0:0:99999:7:::' \
                  'network:*:0:0:99999:7:::' \
                  'nobody:*:0:0:99999:7:::'
} > "${SHADOW}"
log "已设置默认 root 密码（SHA-512 加密写入 ${SHADOW}）"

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
# 首次启动时执行：固定后台 IP / 主机名 / 时区 / 中文 / Argon 主题
uci -q batch <<'UCI'
set system.@system[0].hostname='${FW_HOSTNAME}'
set system.@system[0].timezone='${TZ_CODE}'
set system.@system[0].zonename='${TZ_NAME}'
set network.lan.ipaddr='${LAN_IP}'
set network.lan.netmask='255.255.255.0'
set luci.main.lang='${DEFAULT_LANG}'
set luci.main.mediaurlbase='/luci-static/${DEFAULT_THEME}'
commit
UCI
exit 0
EOF
chmod +x package/base-files/files/etc/uci-defaults/99-custom-defaults
log "已生成首启默认设置脚本：/etc/uci-defaults/99-custom-defaults"

# ---------------------- 4. 结果回显 --------------------------------------------
step "默认设置汇总"
log "后台 IP：${LAN_IP}"
log "默认密码：${ROOT_PASSWORD}"
log "主机名：${FW_HOSTNAME}"
log "时区：${TZ_NAME}（${TZ_CODE}）"
log "主题：${DEFAULT_THEME} / 语言：${DEFAULT_LANG}"
