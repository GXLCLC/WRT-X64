#!/usr/bin/env bash
# ==============================================================================
# 步骤七：编译产物校验（存在性 / gzip / squashfs / 分区容量 / 内核模块匹配）
#         通过后整理上传目录（仅 img.gz，文件名前加时间）并生成 Release 说明
# 任何一项不达标 → 直接终止，判定编译失败
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

BIN_DIR="bin/targets/x86/64"
STAMP="$(date '+%Y%m%d-%H%M%S')"
UPLOAD="upload"
MIN_BYTES=$((2048 * 1024 * 1024))   # 根分区要求 2G = 2048 MiB

rm -rf "${UPLOAD}"
mkdir -p "${UPLOAD}"

# ---------------------- 1. 目标镜像存在性与格式校验 ---------------------------
step "校验 1：目标镜像是否存在（x86/64 Generic · squashfs-combined）"
IMGS=()
while IFS= read -r f; do
    [[ -n "${f}" ]] && IMGS+=("${f}")
done < <(find "${BIN_DIR}" -maxdepth 1 -type f -name '*generic-squashfs-combined*.img.gz' 2>/dev/null | sort)

if [[ "${#IMGS[@]}" -eq 0 ]]; then
    die "未生成目标镜像：${BIN_DIR}/*generic-squashfs-combined*.img.gz
  定位信息：当前产物 = $(ls -1 "${BIN_DIR}" 2>/dev/null | tr '\n' ' ')
  修复建议：检查 .config 中 CONFIG_TARGET_ROOTFS_SQUASHFS / CONFIG_TARGET_IMAGES_GZIP / CONFIG_GRUB_IMAGES 是否为 y。"
fi

# 解析压缩镜像首个分区表（支持 MBR 与 GPT），校验根分区 squashfs 魔数并输出最大分区字节数
max_partition_bytes() {
    python3 - "$1" <<'PY'
import gzip, struct, sys

path = sys.argv[1]
try:
    with gzip.open(path, "rb") as f:
        head = f.read(2 * 1024 * 1024)
except Exception as exc:
    print("GZIP_READ_ERROR:%s" % exc, file=sys.stderr)
    sys.exit(1)

parts = []
if len(head) >= 512 and head[510:512] == b"\x55\xaa":
    for i in range(4):
        off = 446 + i * 16
        e = head[off:off + 16]
        if len(e) < 16:
            continue
        ptype = e[4]
        start = struct.unpack("<I", e[8:12])[0]
        size = struct.unpack("<I", e[12:16])[0]
        if ptype == 0 or size == 0:
            continue
        parts.append((ptype, start * 512, size * 512))

# 保护性 MBR（0xEE）表示 GPT，继续解析 GPT 分区表
if parts and parts[0][0] == 0xEE and len(head) >= 1024:
    ents_lba = struct.unpack("<Q", head[512 + 72:512 + 80])[0]
    num = struct.unpack("<I", head[512 + 80:512 + 84])[0]
    esz = struct.unpack("<I", head[512 + 84:512 + 88])[0]
    goff = ents_lba * 512
    gparts = []
    for i in range(min(num, 256)):
        eo = goff + i * esz
        if esz == 0 or eo + esz > len(head):
            break
        if head[eo:eo + 16] == b"\x00" * 16:
            continue
        first = struct.unpack("<Q", head[eo + 32:eo + 40])[0]
        last = struct.unpack("<Q", head[eo + 40:eo + 48])[0]
        if last < first:
            continue
        gparts.append((first * 512, (last - first + 1) * 512))
    if gparts:
        parts = [(0, a, b) for a, b in gparts]

if not parts:
    print("NO_PARTITION_TABLE", file=sys.stderr)
    sys.exit(2)

# 根分区（最大分区）起始位置必须为 squashfs 魔数 hsqs（0x73717368 小端）
root_start, root_size = max(((p[1], p[2]) for p in parts), key=lambda x: x[1])
try:
    with gzip.open(path, "rb") as f:
        if root_start:
            f.seek(root_start)
        magic = f.read(4)
except Exception as exc:
    print("GZIP_SEEK_ERROR:%s" % exc, file=sys.stderr)
    sys.exit(1)
if magic != b"hsqs":
    print("SQUASHFS_MAGIC_MISMATCH:%r@rootfs_offset=%d" % (magic, root_start), file=sys.stderr)
    sys.exit(3)

print(root_size)
PY
}

UPLOAD_FILES=()
for IMG_GZ in "${IMGS[@]}"; do
    IMG_BASE="$(basename "${IMG_GZ}")"
    log "发现目标镜像：${IMG_GZ}（$(du -h "${IMG_GZ}" | cut -f1)）"

    step "校验 2：镜像格式（gzip 完整性） ${IMG_BASE}"
    file "${IMG_GZ}" | grep -qi "gzip" || die "镜像不是 gzip 压缩包：$(file "${IMG_GZ}")"
    gzip -t "${IMG_GZ}" || die "gzip 完整性校验失败：${IMG_GZ}"
    log "gzip 完整性校验通过"

    step "校验 3：分区表 / squashfs 魔数 / 分区容量（要求根分区 >= 2G） ${IMG_BASE}"
    ERR_TMP="/tmp/verify-image-$$.err"
    if ! MAXPART="$(max_partition_bytes "${IMG_GZ}" 2>"${ERR_TMP}")"; then
        ERR_DETAIL="$(cat "${ERR_TMP}" 2>/dev/null || true)"
        rm -f "${ERR_TMP}"
        die "镜像格式校验失败：${IMG_GZ}
  定位信息：${ERR_DETAIL:-无法解析分区表或 squashfs 魔数}
  修复建议：确认产物为 MBR/GPT 分区镜像，且根分区起始为 squashfs 文件系统（魔数 hsqs）。"
    fi
    rm -f "${ERR_TMP}"
    log "分区表与根分区 squashfs 魔数（hsqs）校验通过"
    log "镜像最大分区容量：$((MAXPART / 1024 / 1024)) MiB（要求 >= 2048 MiB）"
    [[ "${MAXPART}" -ge "${MIN_BYTES}" ]] \
        || die "分区容量不达标：最大分区 $((MAXPART / 1024 / 1024)) MiB < 2048 MiB（检查 CONFIG_TARGET_ROOTFS_PARTSIZE=2048 是否生效）"

    OUT_NAME="${STAMP}-${IMG_BASE}"
    cp "${IMG_GZ}" "${UPLOAD}/${OUT_NAME}"
    UPLOAD_FILES+=("${OUT_NAME}")
    log "已整理上传文件：upload/${OUT_NAME}"
done

# 补充校验 rootfs 镜像实际大小（若存在）
step "校验 4：squashfs rootfs 镜像实际容量 >= 2G"
ROOTFS_GZ="$(find "${BIN_DIR}" -maxdepth 1 -type f -name '*squashfs-rootfs.img.gz' 2>/dev/null | head -n 1)"
ROOTFS_IMG="$(find "${BIN_DIR}" -maxdepth 1 -type f -name '*squashfs-rootfs.img' 2>/dev/null | head -n 1)"
RSIZE=0
if [[ -n "${ROOTFS_GZ}" ]]; then
    ROOT_MAGIC="$(python3 -c 'import gzip,sys; print(gzip.open(sys.argv[1],"rb").read(4).decode("latin1"))' "${ROOTFS_GZ}")"
    [[ "${ROOT_MAGIC}" == "hsqs" ]] \
        || die "rootfs 压缩镜像不是 squashfs 格式（魔数异常：${ROOT_MAGIC}）：${ROOTFS_GZ}"
    RSIZE="$(gzip -l "${ROOTFS_GZ}" | awk 'NR==2{print $2}')"
    log "rootfs 压缩镜像：${ROOTFS_GZ}，squashfs 魔数 hsqs，解压后大小 $((RSIZE / 1024 / 1024)) MiB"
elif [[ -n "${ROOTFS_IMG}" ]]; then
    ROOT_MAGIC="$(head -c 4 "${ROOTFS_IMG}")"
    [[ "${ROOT_MAGIC}" == "hsqs" ]] \
        || die "rootfs 镜像不是 squashfs 格式（魔数异常：${ROOT_MAGIC}）：${ROOTFS_IMG}"
    RSIZE="$(stat -c%s "${ROOTFS_IMG}")"
    log "rootfs 镜像：${ROOTFS_IMG}，squashfs 魔数 hsqs，大小 $((RSIZE / 1024 / 1024)) MiB"
else
    die "未找到 squashfs rootfs 镜像（*squashfs-rootfs.img / *.img.gz），无法校验根分区容量"
fi
[[ "${RSIZE}" -ge "${MIN_BYTES}" ]] \
    || die "rootfs 镜像容量不达标：$((RSIZE / 1024 / 1024)) MiB < 2048 MiB（CONFIG_TARGET_ROOTFS_PARTSIZE 未生效）"

# ---------------------- 2. 内核模块与内核版本严格匹配 --------------------------
step "校验 5：内核模块版本与官方内核严格匹配"
EXPECT_KERNEL="$(cat .kernel-version 2>/dev/null || true)"
[[ -n "${EXPECT_KERNEL}" ]] || die "缺少 .kernel-version，无法校验内核版本（配置阶段未正确记录）"

KMOD_FILES=()
while IFS= read -r f; do
    [[ -n "${f}" ]] && KMOD_FILES+=("${f}")
done < <(find "${BIN_DIR}/packages" -maxdepth 1 -type f \( -name 'kmod-*.ipk' -o -name 'kmod-*.apk' \) 2>/dev/null | sort)
[[ "${#KMOD_FILES[@]}" -gt 0 ]] \
    || die "未找到任何 kmod-*.ipk / kmod-*.apk 内核模块包（${BIN_DIR}/packages），固件内核模块缺失"

KVER_LIST=""
for f in "${KMOD_FILES[@]}"; do
    v="$(basename "${f}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
    [[ -n "${v}" ]] && KVER_LIST="${KVER_LIST}${v}"$'\n'
done
KVER_UNIQ="$(printf '%s' "${KVER_LIST}" | sort -u | sed '/^$/d')"
KVER_COUNT="$(printf '%s\n' "${KVER_UNIQ}" | sed '/^$/d' | wc -l)"
[[ "${KVER_COUNT}" -eq 1 ]] \
    || die "内核模块版本不唯一，存在模块冲突：$(printf '%s' "${KVER_UNIQ}" | tr '\n' ' ')（期望 ${EXPECT_KERNEL}）"
[[ "${KVER_UNIQ}" == "${EXPECT_KERNEL}" ]] \
    || die "内核模块版本与本机编译内核不匹配：kmod=${KVER_UNIQ}，期望=${EXPECT_KERNEL}
  修复建议：确认未引入与官方内核冲突的外部 kmod，并重新完整编译。"
log "全部 kmod 包内核版本一致：${KVER_UNIQ}"

for k in kmod-oaf kmod-nft-fullcone kmod-tcp-bbr kmod-igb kmod-r8169 kmod-usb-storage kmod-usb-net-rtl8152; do
    found="$(find "${BIN_DIR}/packages" -maxdepth 1 -type f \
        \( -name "${k}_*.ipk" -o -name "${k}-*.ipk" -o -name "${k}_*.apk" -o -name "${k}-*.apk" \) \
        -print -quit 2>/dev/null)"
    [[ -n "${found}" ]] \
        || die "缺少必需内核模块包：${k}（检查 config/X86_64.config 对应配置是否生效）"
done
log "关键内核模块齐全：kmod-oaf / kmod-nft-fullcone / kmod-tcp-bbr / kmod-igb / kmod-r8169 / kmod-usb-storage / kmod-usb-net-rtl8152"
grep -qE '^kmod-nft-fullcone([[:space:]]|$)' "${BIN_DIR}"/*.manifest 2>/dev/null \
    || warn "固件 manifest 中未找到 kmod-nft-fullcone 条目（请检查全锥形 NAT 内核模块是否进入默认包清单）"

# 校验 odhcp6c 已升级为上游 master（2026-12-11），避免遗留 2021 版导致仅 RA 上游的 RA 饥饿
ODHCP6C_PKG="$(find "${BIN_DIR}" bin/packages -type f \
    \( -name 'odhcp6c_*.ipk' -o -name 'odhcp6c-*.ipk' -o -name 'odhcp6c_*.apk' -o -name 'odhcp6c-*.apk' \) \
    2>/dev/null | head -n 1 || true)"
[[ -n "${ODHCP6C_PKG}" ]] \
    || die "未找到 odhcp6c 包（${BIN_DIR}/packages 或 bin/packages），无法确认 odhcp6c 升级是否生效"
ODHCP6C_BASE="$(basename "${ODHCP6C_PKG}")"
# 版本段兼容两种包命名：ipk（odhcp6c_<ver>_<arch>.ipk）与 apk（odhcp6c-<ver>.apk），
# 且 ipk 的日期用点号、apk 同样用点号；统一提取 "<日期>~<短提交>" 形式的版本段
ODHCP6C_VER="$(grep -oE '[0-9]{4}\.[0-9]{2}\.[0-9]{2}~[0-9a-f]+' <<< "${ODHCP6C_BASE}" | head -n 1)"
[[ -n "${ODHCP6C_VER}" ]] \
    || die "无法从 odhcp6c 包名解析版本号：${ODHCP6C_BASE}"
if [[ "${ODHCP6C_VER}" == 2021.* || "${ODHCP6C_BASE}" == *53f07e9* ]]; then
    die "odhcp6c 仍为旧版本 2021-01-09（53f07e9），未升级至上游 master：${ODHCP6C_PKG}
  修复建议：确认 scripts/03-apply-defaults.sh 的 odhcp6c 升级步骤已执行，并清理该包编译产物后重新完整编译。"
fi
[[ "${ODHCP6C_VER}" == 2026.12.11~3f07195* ]] \
    || die "odhcp6c 包版本不符合预期（应为 2026.12.11~3f07195 上游 master 构建）：${ODHCP6C_BASE}"
log "odhcp6c 已升级校验通过：${ODHCP6C_BASE}（版本 ${ODHCP6C_VER}）"
grep -qE '^odhcp6c ' "${BIN_DIR}"/*.manifest 2>/dev/null \
    || warn "固件 manifest 中未找到 odhcp6c 条目（请检查默认包清单）"

# 校验 SmartDNS 仪表盘与 LuCI 面板（pymumu 版）已真正进入固件 rootfs 暂存区
step "校验 5b：SmartDNS 仪表盘与 LuCI Web UI 集成（pymumu 版 luci-app-smartdns）"
SD_ROOT_STAGE=""
for d in build_dir/target-*/root-x86; do
    if [[ -d "${d}" ]]; then SD_ROOT_STAGE="${d}"; break; fi
done
[[ -n "${SD_ROOT_STAGE}" ]] || die "未找到固件 rootfs 暂存目录（build_dir/target-*/root-x86），无法校验 SmartDNS 仪表盘集成"
SD_LUCI_JS="${SD_ROOT_STAGE}/www/luci-static/resources/view/smartdns/smartdns.js"
[[ -f "${SD_LUCI_JS}" ]] \
    || die "固件 rootfs 暂存区缺少 ${SD_LUCI_JS}（请检查 CONFIG_PACKAGE_luci-app-smartdns 是否生效）"
grep -q 'Open Web UI' "${SD_LUCI_JS}" && grep -q 'ui_port' "${SD_LUCI_JS}" \
    || die "固件中的 smartdns.js 不含 Web UI 集成（Open Web UI / ui_port），仍是官方旧版 luci-app-smartdns
  修复建议：确认 scripts/02-fetch-plugins.sh 阶段 2d 已用 vendor/pymumu-luci-app-smartdns 替换 feeds/luci/applications/luci-app-smartdns 后重新完整编译。"
[[ -f "${SD_ROOT_STAGE}/www/luci-static/resources/view/smartdns/log.js" ]] \
    || die "固件缺少 pymumu 版 SmartDNS 日志页：/www/luci-static/resources/view/smartdns/log.js"
for f in /usr/libexec/smartdns-status /usr/libexec/smartdns-call; do
    [[ -f "${SD_ROOT_STAGE}${f}" ]] || die "固件缺少 pymumu 版 luci-app-smartdns 辅助脚本：${f}"
    [[ -x "${SD_ROOT_STAGE}${f}" ]] || die "辅助脚本缺少可执行权限：${f}（luci-app-smartdns 安装权限异常）"
done
[[ -x "${SD_ROOT_STAGE}/usr/share/smartdns/subscription.sh" ]] \
    || die "固件缺少 SmartDNS 订阅更新脚本 /usr/share/smartdns/subscription.sh（luci-app-smartdns 订阅列表更新依赖，检查 vendor/pymumu-smartdns/Makefile 安装规则）"
[[ -f "${SD_ROOT_STAGE}/usr/lib/smartdns_ui.so" ]] \
    || die "固件缺少 smartdns-ui 插件 /usr/lib/smartdns_ui.so（检查 CONFIG_PACKAGE_smartdns-ui=y）"
[[ -d "${SD_ROOT_STAGE}/usr/share/smartdns/wwwroot" ]] \
    || die "固件缺少 smartdns-ui 前端文件 /usr/share/smartdns/wwwroot（检查 CONFIG_PACKAGE_smartdns-ui=y）"
if grep -q '^smartdns-ui ' "${BIN_DIR}"/*.manifest 2>/dev/null; then
    log "SmartDNS 仪表盘与 LuCI 集成校验通过：smartdns_ui.so、wwwroot、smartdns-status/call（可执行）、log.js、「打开 Web UI」按钮与 ui_port 选项"
else
    warn "固件 manifest 中未找到 smartdns-ui 条目（但 rootfs 暂存区文件存在，请留意）"
fi

# ---------------------- 3. 生成 Release 说明 -----------------------------------
step "校验 6：生成 Release 说明（内核版本 / 固件版本 / 纯净插件清单）"
MANIFEST="$(find "${BIN_DIR}" -maxdepth 1 -type f -name '*.manifest' 2>/dev/null | head -n 1)"
[[ -n "${MANIFEST}" ]] || die "未找到固件 manifest 文件：${BIN_DIR}/*.manifest"
MANIFEST_PKGS="$(awk '{print $1}' "${MANIFEST}" | sort -u)"

FW_RELEASE_FILE="$(find build_dir -maxdepth 5 -type f -path '*/root-x86/etc/openwrt_release' 2>/dev/null | head -n 1)"
FIRMWARE_VER="unknown"
if [[ -n "${FW_RELEASE_FILE}" ]]; then
    FIRMWARE_VER="$(grep -m1 '^DISTRIB_DESCRIPTION=' "${FW_RELEASE_FILE}" | cut -d= -f2- | tr -d "'\"" || true)"
    [[ -n "${FIRMWARE_VER}" ]] || FIRMWARE_VER="unknown"
fi
COMMIT="$(git -C "${OPENWRT_ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)"

{
    echo "## OpenWrt X86_64 自动编译固件"
    echo
    echo "| 项目 | 值 |"
    echo "|---|---|"
    echo "| 编译时间 | $(date '+%Y-%m-%d %H:%M:%S %Z') |"
    echo "| 构建者 | ${BUILD_OWNER:-GXLCLC} |"
    echo "| 源码分支 | openwrt/openwrt @ openwrt-25.12 |"
    echo "| 源码提交 | ${COMMIT} |"
    echo "| 内核版本 | **${KVER_UNIQ}**（官方内核，未强制切换） |"
    echo "| 固件版本 | ${FIRMWARE_VER} |"
    echo "| 目标平台 | x86/64 Generic（squashfs-combined img.gz） |"
    echo "| 根分区/Overlay | 2048 MiB（2G） |"
    echo "| 默认后台 IP | ${LAN_IP:-192.168.2.1}（工作流可选输入） |"
    echo "| 默认密码 | 空（首次登录无需密码） |"
    echo "| 默认主题 | Argon |"
    echo "| 时区 | Asia/Shanghai（CST-8） |"
    echo
    echo "### 固件文件"
    echo
    for f in "${UPLOAD_FILES[@]}"; do
        echo "- \`${f}\`（$(du -h "${UPLOAD}/${f}" | cut -f1)，SHA256：\`$(sha256sum "${UPLOAD}/${f}" | awk '{print $1}')\`）"
    done
    echo
    echo "### 纯净插件清单（已过滤 kmod 内核模块）"
    echo
    echo "**LuCI 面板 / 主题**"
    echo
    while IFS= read -r p; do
        [[ -n "${p}" ]] && echo "- ${p}"
    done < <(grep -E '^(luci-app-|luci-theme-)' <<< "${MANIFEST_PKGS}" | grep -v '^luci-i18n-' | sort)
    echo
    echo "**核心程序 / 服务**"
    echo
    for svc in smartdns smartdns-ui ddnsto adguardhome appfilter mwan3 bandix easytier wol etherwake wakeonlan \
               miniupnpd-nftables miniupnpd-iptables ttyd nlbwmon; do
        if grep -Fqx "${svc}" <<< "${MANIFEST_PKGS}"; then
            echo "- ${svc}"
        fi
    done
    echo
    echo "### 说明"
    echo "- Turbo ACC 仅保留：流量分载、全锥形 NAT、BBR；已移除 SFE / Shortcut-FE。"
    echo "- 全锥形 NAT 已在策略中实际生效：内置 kmod-nft-fullcone 内核模块，并为官方 nftables 1.1.6 / libnftnl 1.3.1 / firewall4(b6e5157) 注入 fullcone 表达式补丁，fw4 自动探测并在 nat 链生成 fullcone 规则（Turbo ACC 页面状态显示运行中）。"
    echo "- 仅上传 squashfs 格式的 combined img.gz（BIOS/UEFI），其余产物全部过滤。"
    echo "- 已按要求移除 Design 主题、KMS 服务器、FTP 服务器、IP/MAC 绑定、Bootstrap 主题、DDNS；MultiWAN 默认仅保留规则。"
    echo "- 默认配置：LAN 不委派 IPv6 前缀且禁用 IPv6 前缀分配长度，RA/NDP 为中继模式、DHCPv6 关闭并移除 ra_flags；WAN 网关跃点为 1，WAN 接口（X86 默认 eth1）持久开启 accept_ra=2（sysctl.d 90 + iface hotplug + 首启兜底）；WAN6 保持 proto='dhcpv6' 并写入 reqaddress='try' / reqprefix='auto' / sourcefilter='0' / delegate='1'，并已将 odhcp6c 由 25.12 自带 2026-06-27 升级至上游 master 2026-12-11（非阻塞 poll 主循环，修复仅 RA 上游时 RA 饥饿导致 wan6 pending / 中继不生效），DHCP 服务器 IPv6 设置勾选指定主接口（dhcp.wan6: ignore=1 / master=1 / ra+dhcpv6+ndp=relay）；防火墙默认启用 FullCone NAT、TCP CCA 默认 BBR、输入/出站/转发全部 ACCEPT；WOL 已预装后端 etherwake / wakeonlan。"
    echo "- Bandix 流量监控修复：新增 /etc/hotplug.d/iface/91-lan-ipv6-prefix，按 IPv6 默认路由动态维护 br-lan 上的 WAN /64 前缀（prefix::1/64），使 relay 模式下的 LAN IPv6 流量可被 Bandix 正常识别统计（含多 WAN/WAN6 接口命名）；默认开启邻居表周期清理（traffic_neighbor_flush_enable=1、interval=120s）并将 offline_timeout 设为 120s，避免 Linux 长期保留 STALE 邻居条目导致离线设备持续显示在线。"
    echo "- 带宽监控（nlbwmon）修复：display.js 的 loadOUI() 不再请求外网 OUI 数据库（此前 raw.githubusercontent.com 返回非 JSON 错误页会抛未捕获 SyntaxError 导致整页无法渲染）；nlbwmon-action 查询前探测控制套接字，异常时自动重启 nlbwmon 并重试；修补 nlbwmon init 自动将当前 WAN IPv6 /64 前缀加入本地子网（修复此前 IPv6 流量整体漏计导致统计显著小于 Bandix），默认刷新间隔 30s。"
    echo "- 固件元数据与登录横幅已写入构建者 GitHub 名称与构建时间（精确到分钟 YYYY-MM-DD HH:MM TZ）；状态概览页面「固件版本」同步显示作者与构建时间（DISTRIB_DESCRIPTION 追加 by 作者 (Build: 时间)）。"
    echo "- 状态概览页面增强：在「架构」下方、「目标平台」上方新增「温度」（显示 CPU 温度；优先 coretemp/k10temp 等 hwmon，回退 thermal_zone；由 /usr/libexec/cpu-temp 采集，单位 °C）；在「平均负载」下方新增「CPU 使用率（%）」（/proc/stat 采样差值计算，随轮询刷新，整数显示如 3 %）；并已在 luci-mod-status-index ACL 放行 /proc/stat 读取与 cpu-temp 执行。"
    echo "- Argon 主题已同步上游 3.2.3（配置页已内置）：登录页样式默认居中卡片、界面圆角默认 200%（radius_scale=2）、登录页品牌显示 argon.svg 图标 + TypoGraphica 字标（1.8rem）、壁纸来源默认 Bing；SmartDNS 默认本地端口 6053，预置阿里/腾讯/114/广西联通（221.7.128.68）四个 UDP 上游（已移除 1.1.1.1），高级设置默认：域名预加载开、缓存过期服务关、缓存大小 7777777、持久化缓存关、域名 TTL 120~3600。"
    echo "- SmartDNS 打包定义已改用 pymumu/openwrt-smartdns（替换官方 feeds 的 net/smartdns/Makefile）：核心升级至 48.5.20261230（commit f63f22d），新增 smartdns-ui 仪表盘插件（/usr/lib/smartdns_ui.so + /usr/share/smartdns/wwwroot），首启默认开启（UCI ui=1、ui_port=6080，访问 http://路由器IP:6080，默认账号 admin / password）；LuCI 面板同步替换为作者版 pymumu/luci-app-smartdns（48.5，内置 vendor/pymumu-luci-app-smartdns）：状态栏显示「打开 Web UI」按钮，常规设置提供「启用 Web UI」「Web UI 端口」选项及日志页；构建依赖 Rust（rust/host + rust-package.mk）与 Node.js 22/npm（smartdns-webui）。"
    echo "- AdGuardHome 默认仅预置 GXLCLC/Ad-blocking-list 推荐的 3 个拦截清单（自定义规则 user_rules 为空，无预置自定义域名）；DNS 配置默认：无自定义域名（rewrites 为空）、EDNS 客户端子网开、DNSSEC 开、缓存大小 7777777 字节、覆盖最小 TTL 120s / 最大 TTL 3600s、乐观缓存关；后备 DNS=223.5.5.5、拦截响应 TTL=30s；查询日志与统计忽略域名开启并默认包含 ||wpad.lan^、||*.in-addr.arpa^、||*.ip6.arpa^；默认开启私有反向 DNS 解析器（use_private_ptr_resolvers）与客户端 IP 地址反向查找（resolve_clients），local_ptr_upstreams 自动指向本机 dnsmasq 端口（dnsmasq-upstream=127.0.0.1:53，exchange=127.0.0.1:<dnsmasq端口>）。"
    echo "- DNS 防绕过：fw4 nftables 将 LAN 侧全部 53 端口查询（IPv4/IPv6、UDP/TCP）透明重定向到本机 dnsmasq:53；AdGuardHome 默认模式为「作为 dnsmasq 上游服务器（含 53 端口全量劫持）」（原 53 端口劫持模式已合并并自动迁移，已移除 iptables 劫持与防火墙重载触发器）；exchange 模式自动补写 DHCP option 6；DoH/DoT/私人 DNS 不在拦截范围。"
    echo "- dnsmasq 限制默认：最大 EDNS0 数据包 1232、最大并发查询 300、DNS 查询缓存 1000 条、最小缓存 TTL 120s、最大缓存 TTL 3600s。"
    echo "- OAF 行为管理默认设置：TCP 连接重置=关闭、应用过滤=关闭、上网控制=关闭（首次生成 /etc/config/fwx 即为关闭状态）。"
    echo "- DDNSTO 页面展示优化：移除前端内部 1024px（max-w-5xl）最大宽度限制，使 DDNSTO 远程控制页面铺满 LuCI 内容区。"
    echo "- 预装命令行排障工具：bind-dig（dig）、tcpdump。"
    echo "- 默认密码为空，公网使用请首次登录后立即设置密码。"
} > release-notes.md

log "Release 说明已生成：${OPENWRT_ROOT}/release-notes.md"
step "全部校验通过"
