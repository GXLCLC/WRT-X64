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
  # SmartDNS 系列（smartdns / smartdns-ui / luci-app-smartdns）统一由阶段 2c / 2d
  # 用本仓库 vendor/ 内置的 pymumu 原作者版本覆盖官方 feeds，不再登记第三方补漏源
  # AdGuardHome（adguardhome / luci-app-adguardhome）已内置到本仓库 vendor/，不再从上游拉取
  "mwan3|mwan3|small:mwan3"
  # Argon 主题强制使用上游最新 3.x（3.2.3 起配置页已内置，不再需要独立 luci-app-argon-config）
  "luci-theme-argon|luci-theme-argon|small:luci-theme-argon|pkgs:luci-theme-argon"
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

# 按新要求强制使用 kenzok8/第三方完整版本（即使官方 Feeds 收录同名包也覆盖）
# - OAF：luci-app-oaf / kmod-oaf / appfilter 必须同一套 kenzok8 版本，否则 ubus "fwx" 接口缺失导致加载失败
# - AdGuardHome：已内置在仓库 vendor/ 目录中，直接复制使用（不再从上游拉取）
FORCE_THIRD_PARTY=(
  "luci-app-oaf"
  "kmod-oaf"
  "appfilter"
  "luci-theme-argon"
)

# 强制覆盖后，需要从 package/feeds 移除的官方同名源包目录（避免重复/冲突定义）
OVERRIDE_FEED_DIRS=(
  "open-app-filter"
  "adguardhome"
  "luci-app-adguardhome"
  "luci-theme-argon"
  "luci-app-argon-config"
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
step "阶段 0：比对 Feeds 成果，仅对缺失项启用第三方源（指定包强制使用 kenzok8 版本）"
[[ -f .feeds-available.list ]] || die "缺少 .feeds-available.list，请先确认步骤一（Feeds 初始化）已成功执行"

TODO=()
for entry in "${ENTRIES[@]}"; do
    IFS='|' read -r -a parts <<< "${entry}"
    name="${parts[0]}"
    is_forced=0
    for fp in "${FORCE_THIRD_PARTY[@]}"; do
        if [[ "${name}" == "${fp}" ]]; then
            is_forced=1
            break
        fi
    done
    if [[ "${is_forced}" -eq 1 ]]; then
        log "按新要求强制使用 kenzok8/第三方版本（覆盖官方 Feeds 同名包）：${name}"
        TODO+=("${entry}")
    elif grep -qx "${name}" .feeds-available.list; then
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

# ------------------- 阶段 2b：本仓库内置第三方软件包 ---------------------------
step "阶段 2b：复制本仓库内置软件包（AdGuardHome / nftables 全锥形 NAT 内核模块，不重新拉取上游）"
mkdir -p package/custom
for vpkg in adguardhome luci-app-adguardhome fullconenat-nft; do
    vsrc="${BUILDER_ROOT}/vendor/${vpkg}"
    [[ -f "${vsrc}/Makefile" ]] || die "缺少内置软件包目录：${vsrc}（请确认仓库 vendor/ 目录完整）"
    rm -rf "package/custom/${vpkg}"
    cp -a "${vsrc}" "package/custom/${vpkg}"
    INSTALLED_DIRS+=("${vpkg}")
    log "已复制内置软件包：package/custom/${vpkg}（来源：vendor/${vpkg}）"
done
[[ -f "package/custom/fullconenat-nft/src/nft_ext_fullcone.c" \
   && -f "package/custom/fullconenat-nft/src/nf_nat_fullcone.c" \
   && -f "package/custom/fullconenat-nft/src/Makefile" ]] \
    || die "内置 fullconenat-nft 源码不完整：package/custom/fullconenat-nft/src/（请确认 vendor/fullconenat-nft/src 已随仓库提交）"

# ------------------- 阶段 2c：SmartDNS 原作者打包定义（启用 smartdns-ui） ----------
step "阶段 2c：替换官方 feeds 的 SmartDNS Makefile 为 pymumu/openwrt-smartdns（同时构建 smartdns 与 smartdns-ui）"
SD_FEED_DIR="${OPENWRT_ROOT}/feeds/packages/net/smartdns"
SD_MAKEFILE_SRC="${BUILDER_ROOT}/vendor/pymumu-smartdns/Makefile"
[[ -d "${SD_FEED_DIR}" ]] || die "未找到官方 Feeds 的 SmartDNS 包目录：${SD_FEED_DIR}"
[[ -f "${SD_MAKEFILE_SRC}" ]] || die "缺少内置 SmartDNS 原作者打包定义：${SD_MAKEFILE_SRC}"
cp -f "${SD_MAKEFILE_SRC}" "${SD_FEED_DIR}/Makefile"
grep -q 'define Package/smartdns-ui' "${SD_FEED_DIR}/Makefile" \
    || die "SmartDNS Makefile 替换后缺少 Package/smartdns-ui 定义：${SD_FEED_DIR}/Makefile"
grep -q 'SMARTDNS_WEBUI_SOURCE' "${SD_FEED_DIR}/Makefile" \
    || die "SmartDNS Makefile 替换后缺少 smartdns-webui 源码定义：${SD_FEED_DIR}/Makefile"
SD_VER="$(sed -n 's/^PKG_VERSION:=[[:space:]]*//p' "${SD_FEED_DIR}/Makefile" | head -n 1)"
SD_COMMIT="$(sed -n 's/^PKG_SOURCE_VERSION:=[[:space:]]*//p' "${SD_FEED_DIR}/Makefile" | head -n 1)"
SD_UI_VER="$(sed -n 's/^SMARTDNS_WEBUI_SOURCE_VERSION:=[[:space:]]*//p' "${SD_FEED_DIR}/Makefile" | head -n 1)"
[[ -n "${SD_VER}" && -n "${SD_COMMIT}" && -n "${SD_UI_VER}" ]] \
    || die "无法从 SmartDNS Makefile 解析核心/UI 版本（PKG_VERSION / PKG_SOURCE_VERSION / SMARTDNS_WEBUI_SOURCE_VERSION）"
log "已替换 SmartDNS 打包定义：核心 ${SD_VER}（source commit ${SD_COMMIT}），webui commit ${SD_UI_VER}"

# ------------------- 阶段 2d：SmartDNS 原作者 LuCI 面板（Web UI 开关与入口） ----------
step "阶段 2d：替换官方 feeds 的 luci-app-smartdns 为 pymumu/luci-app-smartdns（提供 Web UI 开关 / 端口 / 打开入口 / 日志页）"
SD_LUCI_FEED_DIR="${OPENWRT_ROOT}/feeds/luci/applications/luci-app-smartdns"
SD_LUCI_VENDOR="${BUILDER_ROOT}/vendor/pymumu-luci-app-smartdns"
[[ -d "${SD_LUCI_FEED_DIR}" ]] || die "未找到官方 Feeds 的 luci-app-smartdns 目录：${SD_LUCI_FEED_DIR}"
[[ -f "${SD_LUCI_VENDOR}/Makefile" && -f "${SD_LUCI_VENDOR}/htdocs/luci-static/resources/view/smartdns/smartdns.js" ]] \
    || die "缺少内置 pymumu/luci-app-smartdns 源码：${SD_LUCI_VENDOR}（请确认 vendor/pymumu-luci-app-smartdns 已随仓库提交）"
rm -rf "${SD_LUCI_FEED_DIR}"
mkdir -p "${SD_LUCI_FEED_DIR}"
cp -a "${SD_LUCI_VENDOR}/." "${SD_LUCI_FEED_DIR}/"
SD_LUCI_JS="${SD_LUCI_FEED_DIR}/htdocs/luci-static/resources/view/smartdns/smartdns.js"
grep -q 'Open Web UI' "${SD_LUCI_JS}" && grep -q 'ui_port' "${SD_LUCI_JS}" \
    || die "luci-app-smartdns 替换后缺少 Web UI 集成（Open Web UI / ui_port）：${SD_LUCI_JS}"
[[ -f "${SD_LUCI_FEED_DIR}/root/usr/libexec/smartdns-status" \
   && -f "${SD_LUCI_FEED_DIR}/root/usr/libexec/smartdns-call" \
   && -f "${SD_LUCI_FEED_DIR}/htdocs/luci-static/resources/view/smartdns/log.js" ]] \
    || die "luci-app-smartdns 替换后缺少状态辅助脚本或日志页面：${SD_LUCI_FEED_DIR}"
# 状态辅助脚本需可执行（fs.exec 直接调用），显式补权限，避免 Windows 检出丢失可执行位
chmod 755 "${SD_LUCI_FEED_DIR}/root/usr/libexec/smartdns-status" "${SD_LUCI_FEED_DIR}/root/usr/libexec/smartdns-call"
SD_LUCI_VER="$(sed -n 's/^PKG_VERSION:=[[:space:]]*//p' "${SD_LUCI_FEED_DIR}/Makefile" | head -n 1)"
log "已替换 luci-app-smartdns 为 pymumu 版（${SD_LUCI_VER:-unknown}）：LuCI 状态栏显示「打开 Web UI」按钮，常规设置提供「启用 Web UI / Web UI 端口」选项与日志页"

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

step "阶段 3b：移除被 kenzok8/第三方版本覆盖的官方 Feeds 同名包链接"
for d in "${OVERRIDE_FEED_DIRS[@]}"; do
    while IFS= read -r link; do
        [[ -n "${link}" ]] || continue
        warn "移除官方 Feeds 同名包：${link}（改用 package/custom 中 kenzok8/第三方版本）"
        rm -rf "${link}"
    done < <(find package/feeds -mindepth 2 -maxdepth 2 -name "${d}" 2>/dev/null)
done

step "阶段 3c：合并 OAF 前后端 rpcd ACL（修复 ubus fwx 权限被同名 ACL 覆盖）"
python3 - <<'PY'
import json, os

# luci-app-oaf 与 open-app-filter 都会安装同名 /usr/share/rpcd/acl.d/luci-app-oaf.json，
# 一是后安装者覆盖前者导致 ubus fwx/common 权限缺失，二是 package/install 阶段会报
# "trying to overwrite ... owned by appfilter" 冲突。
# 处理：把完整 ACL 只写入 luci-app-oaf 包，并从 appfilter 包移除重复安装的 ACL 文件及安装行。
acl = {
    "luci-app-oaf": {
        "description": "Grant UCI and ubus access for OAF LuCI",
        "read": {
            "uci": ["appfilter", "fwx"],
            "ubus": {"fwx": ["common"]},
        },
        "write": {
            "uci": ["appfilter", "fwx"],
            "ubus": {"fwx": ["common"]},
        },
    },
    "oaf": {
        "description": "Grant access to OAF configuration",
        "read": {
            "uci": ["fwx", "appfilter"],
            "ubus": {"fwx": ["common"]},
        },
        "write": {
            "uci": ["fwx", "appfilter"],
            "ubus": {"fwx": ["common"]},
        },
    },
}

# 1) 完整合并 ACL 仅由 luci-app-oaf 包安装
acl_path = "package/custom/luci-app-oaf/root/usr/share/rpcd/acl.d/luci-app-oaf.json"
if os.path.isdir("package/custom/luci-app-oaf"):
    os.makedirs(os.path.dirname(acl_path), exist_ok=True)
    with open(acl_path, "w", encoding="utf-8") as f:
        json.dump(acl, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print("merged OAF ACL:", acl_path)

# 2) 移除 appfilter 包中重复安装的 ACL 文件及 Makefile 安装行，避免 package/install 覆盖冲突
dup_acl = "package/custom/open-app-filter/files/luci-app-oaf.json"
if os.path.exists(dup_acl):
    os.remove(dup_acl)
    print("removed duplicate ACL:", dup_acl)

oaf_mk = "package/custom/open-app-filter/Makefile"
if os.path.isfile(oaf_mk):
    with open(oaf_mk, "r", encoding="utf-8") as f:
        lines = f.readlines()
    kept = [line for line in lines if "luci-app-oaf.json" not in line]
    if len(kept) != len(lines):
        with open(oaf_mk, "w", encoding="utf-8") as f:
            f.writelines(kept)
        print("removed duplicate ACL install rule from:", oaf_mk)
PY
log "OAF ACL 处理完成（合并完整权限写入 luci-app-oaf，appfilter 不再重复安装同名 ACL）"

step "阶段 3d：加固 ddnsto 下载源（官方 fw0 偶发 404，增加备用镜像地址）"
DDNSTO_MK="package/custom/ddnsto/Makefile"
if [[ -f "${DDNSTO_MK}" ]]; then
    python3 - "${DDNSTO_MK}" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, "r", encoding="utf-8").read()
urls = (
    "https://fw.koolcenter.com/binary/ddnsto/linux-binary/ "
    "https://fw20.koolcenter.com/binary/ddnsto/linux-binary/ "
    "https://fw.d4ctech.com/binary/ddnsto/linux-binary/ "
    "https://fw0.koolcenter.com/binary/ddnsto/linux-binary/"
)
new_text, count = re.subn(
    r"(?m)^(\s*PKG_SOURCE_URL\s*:?=\s*)https://fw0\.koolcenter\.com/binary/ddnsto/linux-binary/\s*$",
    lambda m: m.group(1) + urls,
    text,
)
if count and new_text != text:
    open(path, "w", encoding="utf-8").write(new_text)
    print("ddnsto mirror urls patched:", count)
else:
    print("ddnsto mirror urls already ok or pattern not found:", count)
PY
else
    warn "未找到 ${DDNSTO_MK}，跳过 ddnsto 下载源加固"
fi

step "阶段 3e：校验 AdGuardHome 核心为最新 1.0.3，并升级官方 Go 至 >= 1.27.5"
ADG_MK="package/custom/adguardhome/Makefile"
if [[ -f "${ADG_MK}" ]]; then
    grep -qE '^PKG_VERSION:=1\.0\.3[[:space:]]*$' "${ADG_MK}" \
        || die "内置 AdGuardHome 版本不是 1.0.3：${ADG_MK}（请同步 vendor/adguardhome 上游最新版本）"
    grep -qE '^PKG_HASH:=2e93c47d6efb85d0be46bca4d7de4d42fcdaefba192d5d0ec462c07fb5b495bf[[:space:]]*$' "${ADG_MK}" \
        || die "AdGuardHome 1.0.3 源码哈希不匹配：${ADG_MK}"
    grep -qE '^FRONTEND_HASH:=97c9afe7dca1cfd406d232b753ccc79f418dd7bfa47a057deb99da173381e4c4[[:space:]]*$' "${ADG_MK}" \
        || die "AdGuardHome 1.0.3 前端哈希不匹配：${ADG_MK}"
    log "AdGuardHome 核心版本校验通过：1.0.3（已同步上游最新版本）"
else
    die "未找到 ${ADG_MK}，无法校验 AdGuardHome 1.0.3"
fi

# AdGuardHome 1.0.3 要求 go >= 1.27.5；OpenWrt 25.12 官方 packages 默认 Go 为 1.26，
# 但已内置 golang1.27（1.27.5，哈希与官方一致）。将 GO_DEFAULT_VERSION 指向 1.27 即可，
# 使包括内置 AdGuardHome（PKG_BUILD_DEPENDS:=golang/host）在内的所有 Go 包统一使用 1.27.5。
GOLANG_VALUES="feeds/packages/lang/golang/golang-values.mk"
GOLANG127_MK="feeds/packages/lang/golang/golang1.27/Makefile"
[[ -f "${GOLANG_VALUES}" ]] || die "未找到 ${GOLANG_VALUES}，无法调整默认 Go 版本（请确认 packages feed 已更新安装）"
[[ -f "${GOLANG127_MK}" ]] || die "未找到 ${GOLANG127_MK}，官方 packages 源未提供 Go 1.27（AdGuardHome 1.0.3 需要 go >= 1.27.5）"
python3 - "${GOLANG_VALUES}" "${GOLANG127_MK}" <<'PY'
import re, sys

values_path, mk_path = sys.argv[1:3]
TARGET = (1, 27, 5)
TARGET_HASH = "72b8bac669666b1a72706f0703babf8936f316183afd4cdc479adb2a59b34779"

# 1) 确保 golang1.27 为 1.27.5 且哈希正确（不匹配时按官方哈希修正）
mk = open(mk_path, "r", encoding="utf-8").read()
mm = re.search(r"(?m)^GO_VERSION_MAJOR_MINOR:=(\d+)\.(\d+)\s*$", mk)
pm = re.search(r"(?m)^GO_VERSION_PATCH:=(\d+)\s*$", mk)
if not mm or not pm:
    raise SystemExit("无法解析 golang1.27 Makefile 版本字段")
cur = (int(mm.group(1)), int(mm.group(2)), int(pm.group(1)))
if cur < TARGET:
    mk = re.sub(r"(?m)^GO_VERSION_PATCH:=.*$", "GO_VERSION_PATCH:=5", mk)
    mk = re.sub(r"(?m)^PKG_HASH:=.*$", f"PKG_HASH:={TARGET_HASH}", mk)
    open(mk_path, "w", encoding="utf-8").write(mk)
    print(f"golang1.27 upgraded: {cur[0]}.{cur[1]}.{cur[2]} -> 1.27.5")
else:
    print(f"golang1.27 version ok: {cur[0]}.{cur[1]}.{cur[2]}")

# 2) 默认 Go 版本指向 1.27（golang/host → golang1.27/host）
values = open(values_path, "r", encoding="utf-8").read()
dm = re.search(r"(?m)^GO_DEFAULT_VERSION:=(\d+)\.(\d+)\s*$", values)
if not dm:
    raise SystemExit("无法解析 golang-values.mk 的 GO_DEFAULT_VERSION")
dcur = (int(dm.group(1)), int(dm.group(2)))
if dcur < TARGET[:2]:
    values = re.sub(r"(?m)^GO_DEFAULT_VERSION:=.*$", "GO_DEFAULT_VERSION:=1.27", values)
    open(values_path, "w", encoding="utf-8").write(values)
    print(f"GO_DEFAULT_VERSION: {dcur[0]}.{dcur[1]} -> 1.27")
else:
    print(f"GO_DEFAULT_VERSION ok: {dcur[0]}.{dcur[1]}")
PY
grep -qE '^GO_DEFAULT_VERSION:=1\.27$' "${GOLANG_VALUES}" \
    || die "GO_DEFAULT_VERSION 未能指向 1.27：${GOLANG_VALUES}"
grep -qE '^GO_VERSION_PATCH:=5$' "${GOLANG127_MK}" \
    || die "golang1.27 版本未能确保为 1.27.5：${GOLANG127_MK}"
log "已确保默认 Go 版本为 1.27（golang1.27 = 1.27.5，满足 AdGuardHome 1.0.3 的 go >= 1.27.5 要求）"

step "阶段 3f：校验 Argon 主题已同步上游最新版 >= 3.2.3，且无旧版独立配置插件残留"
ARGON_MK="package/custom/luci-theme-argon/Makefile"
[[ -f "${ARGON_MK}" ]] || die "未找到第三方 Argon 主题包：${ARGON_MK}"
ARGON_VER="$(sed -n 's/^PKG_VERSION:=[[:space:]]*//p' "${ARGON_MK}" | head -n 1)"
[[ -n "${ARGON_VER}" ]] || die "无法从 ${ARGON_MK} 解析 PKG_VERSION"
if [[ "$(printf '%s\n%s\n' "3.2.3" "${ARGON_VER}" | sort -V | head -n 1)" != "3.2.3" ]]; then
    die "Argon 主题版本过低：${ARGON_VER}（要求同步上游 >= 3.2.3）"
fi
if [[ -d "package/custom/luci-app-argon-config" ]]; then
    die "仍存在旧版独立 luci-app-argon-config 插件，会与 Argon 3.x 内置配置冲突，请移除该插件条目"
fi
log "Argon 主题版本校验通过：${ARGON_VER}（配置页已内置，旧版独立配置插件已从 Feed 移除）"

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
[[ -f feeds/packages/lang/rust/rust-package.mk ]] \
    || die "缺少 feeds/packages/lang/rust/rust-package.mk（smartdns-ui Rust 插件构建必需）。"
[[ -n "$(find -L package/custom -maxdepth 6 -type f -path '*/luci-app-bandix/Makefile' 2>/dev/null)" ]] \
    || die "未找到 luci-app-bandix/Makefile，Bandix 前端插件目录不完整。"

log "全部第三方插件拉取完成，集成路径：package/custom/"
log "依赖可用性前置校验通过"
