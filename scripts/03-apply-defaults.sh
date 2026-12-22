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
ROOT_PASSWORD="${ROOT_PASSWORD:-}"        # 默认 root 密码（留空 = 首次登录无需密码）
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

# 移除 LEDE default-settings 启动脚本中强制写入 root 密码哈希的逻辑，确保空密码在首次启动后仍生效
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
# SmartDNS 默认不勾选“自动代替 DNSMasq”
if uci -q get smartdns.@smartdns[0] >/dev/null 2>&1; then
    uci -q set smartdns.@smartdns[0].auto_set_dnsmasq='0'
    uci -q commit smartdns
fi
exit 0
EOF
chmod +x package/base-files/files/etc/uci-defaults/99-custom-defaults
log "已生成首启默认设置脚本：/etc/uci-defaults/99-custom-defaults（含 SmartDNS 不自动代替 DNSMasq）"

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
BOOTSTRAP_REFS=0
for d in feeds package/custom; do
    [[ -d "${d}" ]] || continue
    n="$(grep -rlE '\+luci-theme-bootstrap([[:space:]]|$)' "${d}" --include=Makefile 2>/dev/null \
        | grep -v '/luci-theme-bootstrap/Makefile$' | wc -l | tr -d ' ')"
    BOOTSTRAP_REFS=$((BOOTSTRAP_REFS + n))
done
if [[ "${BOOTSTRAP_REFS:-0}" -gt 0 ]]; then
    python3 - <<'PY'
import os, re, subprocess

dirs = [d for d in ("feeds", "package/custom") if os.path.isdir(d)]
files = []
for d in dirs:
    files += subprocess.check_output(
        ["grep", "-rlE", r"\+luci-theme-bootstrap([[:space:]]|$)", d, "--include=Makefile"],
        text=True,
    ).splitlines()
pat = re.compile(r"(?<!\S)\+luci-theme-bootstrap(?!\S)")
changed = []
for path in files:
    if path.endswith("/luci-theme-bootstrap/Makefile"):
        continue
    text = open(path, "r", encoding="utf-8").read()
    new = pat.sub("", text)
    # 清理因删除依赖后只剩续行符/空白的行，避免破坏 Makefile 续行结构
    new = re.sub(r"(?m)^[ \t]*\\[ \t]*\n", "", new)
    new = re.sub(r"(?m)^[ \t]+$", "", new)
    if new != text:
        open(path, "w", encoding="utf-8").write(new)
        changed.append(path)
print("bootstrap dependency patched files:", len(changed))
for p in changed:
    print("  -", p)
PY
    log "已删除 ${BOOTSTRAP_REFS} 个 Makefile 中的 +luci-theme-bootstrap 依赖"
else
    log "未发现对 +luci-theme-bootstrap 的依赖，无需处理"
fi

# 兜底校验：除主题包自身外不应再有引用
LEFT=""
for d in feeds package/custom; do
    [[ -d "${d}" ]] || continue
    found="$(grep -rlE '\+luci-theme-bootstrap([[:space:]]|$)' "${d}" --include=Makefile 2>/dev/null \
        | grep -v '/luci-theme-bootstrap/Makefile$' || true)"
    [[ -n "${found}" ]] && LEFT="${LEFT}"$'\n'"${found}"
done
if [[ -n "${LEFT}" ]]; then
    warn "仍存在 luci-theme-bootstrap 依赖引用：${LEFT}"
fi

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
