#!/usr/bin/env bash
# ==============================================================================
# 步骤五：生成 .config → 冲突处理 → 自动中文语言包 → defconfig → 严格校验
# 说明：保留官方内核（不修改 KERNEL_PATCHVER），仅校验构建出的内核模块与其匹配
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

CONFIG_FILE="${BUILDER_ROOT}/config/X86_64.config"
[[ -f "${CONFIG_FILE}" ]] || die "未找到内置配置文件：${CONFIG_FILE}"

# ---------------------- 0. 记录官方内核版本 ------------------------------------
step "记录官方内核版本（保留官方内核，不做切换）"
KERNEL_PATCHVER="$(awk -F':=' '/^[[:space:]]*KERNEL_PATCHVER/{gsub(/[[:space:]]/,"",$2); print $2; exit}' target/linux/x86/Makefile)"
[[ -n "${KERNEL_PATCHVER}" ]] || die "无法从 target/linux/x86/Makefile 解析 KERNEL_PATCHVER（源码结构异常）"
KERNEL_DETAILS="include/kernel-${KERNEL_PATCHVER}"
[[ -f "${KERNEL_DETAILS}" ]] || die "缺少 ${KERNEL_DETAILS}：官方内核 ${KERNEL_PATCHVER} 定义不存在，无法构建"
KERNEL_SUFFIX="$(sed -nE "s/^[[:space:]]*LINUX_VERSION-${KERNEL_PATCHVER}[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p" "${KERNEL_DETAILS}" | head -n 1)"
[[ -n "${KERNEL_SUFFIX}" ]] || die "无法从 ${KERNEL_DETAILS} 解析完整内核版本号"
KERNEL_FULL="${KERNEL_PATCHVER}${KERNEL_SUFFIX}"
echo "${KERNEL_FULL}" > .kernel-version
log "官方内核版本：${KERNEL_FULL}（已写入 .kernel-version，供产物校验使用）"

# ---------------------- 1. 载入内置配置 ----------------------------------------
step "载入内置配置 config/X86_64.config"
cp "${CONFIG_FILE}" .config

EXPECTED_PKGS=()
while IFS= read -r p; do
    [[ -n "${p}" ]] && EXPECTED_PKGS+=("${p}")
done < <(grep -E '^CONFIG_PACKAGE_[a-z0-9][a-z0-9._+-]*=y[[:space:]]*$' "${CONFIG_FILE}" \
         | sed -E 's/^CONFIG_PACKAGE_([^=]+)=y.*/\1/' | sort -u)
log "配置文件中启用的软件包条目：${#EXPECTED_PKGS[@]} 个"

# ---------------------- 2. 依赖冲突处理 ----------------------------------------
step "冲突处理：按新要求保留 kenzok8 覆盖包，其余移除与官方 Feeds 重名的第三方副本"
# 按新要求强制覆盖官方 Feeds 的包：AdGuardHome / OAF 使用 kenzok8 完整版本
OVERRIDE_PKGS=(
  luci-app-adguardhome adguardhome
  luci-app-oaf oaf open-app-filter kmod-oaf appfilter
  luci-theme-argon
)
OVERRIDE_FEED_DIRS=(open-app-filter adguardhome luci-app-adguardhome luci-theme-argon luci-app-argon-config)

if [[ -d package/feeds ]]; then
    for d in "${OVERRIDE_FEED_DIRS[@]}"; do
        while IFS= read -r link; do
            [[ -n "${link}" ]] || continue
            warn "移除官方 Feeds 同名包：${link}（使用 package/custom 中 kenzok8 版本）"
            rm -rf "${link}"
        done < <(find package/feeds -mindepth 2 -maxdepth 2 -name "${d}" 2>/dev/null)
    done
fi

FEED_NAMES=()
if [[ -d package/feeds ]]; then
    while IFS= read -r n; do
        [[ -n "${n}" ]] && FEED_NAMES+=("${n}")
    done < <(find -L package/feeds -maxdepth 2 -mindepth 2 -type d -printf '%f\n' 2>/dev/null | sort -u)
fi

if [[ -d package/custom ]]; then
    while IFS= read -r mf; do
        [[ -n "${mf}" ]] || continue
        pkg_dir="$(dirname "${mf}")"
        pkg_name="$(basename "${pkg_dir}")"
        is_override=0
        for op in "${OVERRIDE_PKGS[@]}"; do
            if [[ "${pkg_name}" == "${op}" ]]; then
                is_override=1
                break
            fi
        done
        if [[ "${is_override}" -eq 1 ]]; then
            log "保留 kenzok8 覆盖包：${pkg_dir}"
            continue
        fi
        if [[ "${#FEED_NAMES[@]}" -gt 0 ]] && grep -Fqx "${pkg_name}" < <(printf '%s\n' "${FEED_NAMES[@]}"); then
            warn "发现重名冲突，移除第三方副本：${pkg_dir}（保留 Feeds 官方版本 ${pkg_name}）"
            rm -rf "${pkg_dir}"
        fi
    done < <(find package/custom -name Makefile -type f 2>/dev/null)
fi

step "校验第三方内核模块：仅允许文档指定的 kmod-oaf，禁止引入外部 kmod"
if [[ -d package/custom ]]; then
    while IFS= read -r mf; do
        [[ -n "${mf}" ]] || continue
        if grep -qE 'KernelPackage/' "${mf}"; then
            while IFS= read -r kpkg; do
                [[ -n "${kpkg}" ]] || continue
                if [[ "${kpkg}" == "oaf" ]]; then
                    log "允许的第三方内核模块：kmod-oaf（${mf}）"
                else
                    die "检测到未允许的外部内核模块：kmod-${kpkg}（${mf}）
  依赖冲突策略：保留官方内核，仅移除冲突第三方模块，禁止引入外部 kmod。
  修复建议：从该插件源中排除此内核模块，或改用官方内核已提供的实现。"
                fi
            done < <(grep -oE 'KernelPackage/[A-Za-z0-9._+-]+' "${mf}" | sed 's#KernelPackage/##' | sort -u)
        fi
    done < <(find package/custom -name Makefile -type f 2>/dev/null)
fi

# ---------------------- 3. 自动配套 zh-cn 中文语言包 ---------------------------
step "自动配套第三方插件中文语言包（存在独立 i18n 语言包时自动启用 zh-cn）"
I18N_ADDED=0
ENABLED_LUCI=()
while IFS= read -r n; do
    [[ -n "${n}" ]] && ENABLED_LUCI+=("${n}")
done < <(grep -E '^CONFIG_PACKAGE_luci-(app|theme)-[a-z0-9._+-]+=y[[:space:]]*$' .config \
         | sed -E 's/^CONFIG_PACKAGE_([^=]+)=y.*/\1/' | sort -u)

for name in "${ENABLED_LUCI[@]}"; do
    case "${name}" in
        luci-app-*)   base="${name#luci-app-}" ;;
        luci-theme-*) base="${name#luci-theme-}" ;;
        *) continue ;;
    esac
    pdir="$(find_pkg_dir "${name}" || true)"
    [[ -n "${pdir}" ]] || continue
    # 优先遵从 Makefile 中显式声明的 LUCI_BASENAME（如 Argon 3.x 为 argon-config）
    base_in_mk="$(sed -nE 's/^LUCI_BASENAME[?:]?=[[:space:]]*([^[:space:]]+).*/\1/p' "${pdir}/Makefile" 2>/dev/null | head -n 1)"
    [[ -n "${base_in_mk}" ]] && base="${base_in_mk}"
    # 仅处理通过 luci.mk 构建、且确实带有独立 po/zh_Hans 或 po/zh-cn 目录的插件
    if grep -q 'luci\.mk' "${pdir}/Makefile" 2>/dev/null \
       && { [[ -d "${pdir}/po/zh_Hans" ]] || [[ -d "${pdir}/po/zh-cn" ]]; }; then
        i18n="luci-i18n-${base}-zh-cn"
        if ! grep -Fqx "CONFIG_PACKAGE_${i18n}=y" .config; then
            echo "CONFIG_PACKAGE_${i18n}=y" >> .config
            EXPECTED_PKGS+=("${i18n}")
            I18N_ADDED=$((I18N_ADDED + 1))
            log "自动配套中文包：${i18n}（来源：${name}）"
        fi
    else
        log "跳过语言包配套：${name}（内置中文或未提供独立 i18n 语言包）"
    fi
done
log "自动添加独立中文语言包数量：${I18N_ADDED}"

# 确保不启用 SFE / Shortcut-FE 相关包
sed -i -E 's/^(CONFIG_PACKAGE_(kmod-)?(shortcut-fe|fast-classifier|sfe)[^=]*=y)$/# \1/' .config

# ---------------------- 4. defconfig -------------------------------------------
step "执行 make defconfig（解析依赖并自动补齐）"
if ! make defconfig; then
    die "make defconfig 失败：请查看上方配置解析错误（日志位于 logs/ 或具有详细报错）。"
fi

# ---------------------- 5. 严格校验 --------------------------------------------
step "严格校验：配置文件中启用的包是否全部进入最终 .config"
MISSING=()
for p in "${EXPECTED_PKGS[@]}"; do
    grep -Fqx "CONFIG_PACKAGE_${p}=y" .config || MISSING+=("${p}")
done

if [[ "${#MISSING[@]}" -gt 0 ]]; then
    err "以下必需组件未能进入最终 .config（缺失依赖 / 路径错误 / 模块冲突）："
    for p in "${MISSING[@]}"; do
        loc="$(find_pkg_dir "${p}" 2>/dev/null || true)"
        if [[ -z "${loc}" ]] && [[ "${p}" == kmod-* ]] \
           && grep -rqE "^define KernelPackage/${p#kmod-}$" package/kernel/linux/modules 2>/dev/null; then
            defined_in="$(grep -rlE "^define KernelPackage/${p#kmod-}$" package/kernel/linux/modules 2>/dev/null | head -n 1)"
            err "  - ${p}：该内核模块定义存在于 ${defined_in}，但未被 defconfig 保留（多为 HIDDEN 符号、或当前架构已内置/不适用，请从 config/X86_64.config 移除该行）"
        elif [[ -n "${loc}" ]]; then
            err "  - ${p}：源码目录存在（${loc}），多为依赖未满足、被冲突移除或选项名错误，请检查其 Makefile 的 DEPENDS"
        else
            err "  - ${p}：源码树中不存在该包目录，请检查 config/X86_64.config 或 scripts/02-fetch-plugins.sh"
        fi
    done
    die "配置校验未通过，终止编译。"
fi

step "校验 SmartDNS-UI 构建依赖（使用官方预编译 Node 主机二进制）"
if grep -Fqx "CONFIG_PACKAGE_smartdns-ui=y" .config; then
    grep -Fqx "CONFIG_NODEJS_24=y" .config \
        || die "已启用 smartdns-ui，但未选择 Node.js 24（CONFIG_NODEJS_24=y），将从源码编译 Node 主机工具，不符合预期。"
    grep -Fqx "CONFIG_NODEJS_HOST_BIN=y" .config \
        || die "已启用 smartdns-ui，但 CONFIG_NODEJS_HOST_BIN 未生效，npm 前端构建将依赖源码编译的 Node，不符合预期。"
    log "smartdns-ui 主机构建依赖校验通过：Node.js 24 官方预编译二进制"
fi

step "校验目标平台与镜像格式"
grep -Fqx "CONFIG_TARGET_x86=y" .config                         || die "目标平台不是 x86"
grep -Fqx "CONFIG_TARGET_x86_64=y" .config                      || die "目标子架构不是 x86_64"
grep -Fqx "CONFIG_TARGET_x86_64_DEVICE_generic=y" .config       || die "目标设备不是 Generic（x86/64 Generic）"
grep -Fqx "CONFIG_TARGET_ROOTFS_SQUASHFS=y" .config             || die "未启用 squashfs 根文件系统"
grep -Fqx "CONFIG_TARGET_IMAGES_GZIP=y" .config                 || die "未启用 img.gz 镜像压缩输出"
grep -Fqx "CONFIG_GRUB_IMAGES=y" .config                        || die "未启用 GRUB 镜像（无 combined img.gz 目标产物）"

PART="$(grep -m1 '^CONFIG_TARGET_ROOTFS_PARTSIZE=' .config | cut -d= -f2 || true)"
[[ "${PART:-0}" -ge 2048 ]] || die "根分区容量未达标：CONFIG_TARGET_ROOTFS_PARTSIZE=${PART:-未设置}（要求 >= 2048 MiB，即 2G）"

if grep -Eq '^CONFIG_PACKAGE_(kmod-)?(shortcut-fe|fast-classifier)' .config; then
    die "最终配置中仍启用了 Shortcut-FE / fast-classifier，不符合仅保留 流量分载/全锥形 NAT/BBR 的要求"
fi

step "校验已按要求移除的组件（Design 主题 / KMS / FTP / IP-MAC 绑定 / Bootstrap 主题 / DDNS）"
for p in luci-theme-design luci-app-design-config luci-app-vlmcsd vlmcsd luci-app-vsftpd vsftpd luci-app-arpbind \
         luci-theme-bootstrap luci-app-ddns ddns-scripts ddns-scripts-services ddns-scripts_aliyun ddns-scripts_dnspod; do
    if grep -Eq "^CONFIG_PACKAGE_${p}=y$|^CONFIG_PACKAGE_${p}=m$" .config; then
        die "已要求移除的组件仍被启用：${p}
  修复建议：确认 config/X86_64.config 中 CONFIG_PACKAGE_${p}=n 生效，检查 include/target.mk 默认包清单是否仍包含该组件，并确认 feeds 集合（如 luci-light）的 Makefile 已删除对 +luci-theme-bootstrap 的依赖。"
    fi
done
log "已确认 Design 主题 / KMS / FTP / IP-MAC 绑定 / Bootstrap 主题 / DDNS 未进入最终配置"

log "目标：x86/64 Generic · squashfs · 根分区 ${PART} MiB · 官方内核 ${KERNEL_FULL}"
log "配置校验通过，进入编译阶段"
