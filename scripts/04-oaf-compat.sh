#!/usr/bin/env bash
# ==============================================================================
# 兼容官方内核 6.15+/6.17+ 定时器 API 重命名：
#   del_timer_sync() -> timer_delete_sync()
#   from_timer()     -> timer_container_of()
# 来源：官方 Feeds 的 open-app-filter（提供 kmod-oaf / appfilter）仍使用旧 API，
#       在官方内核 6.18 上会报 implicit declaration of function 'del_timer_sync'。
# 处理：仅在构建期向官方 Feeds 包注入一次 Build/Prepare 后处理，不改动上游源码仓库。
# ==============================================================================
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
enter_source

# ---------------------- 1. 解析官方内核版本 ------------------------------------
KERNEL_PATCHVER="$(awk -F':=' '/^[[:space:]]*KERNEL_PATCHVER/{gsub(/[[:space:]]/,"",$2); print $2; exit}' target/linux/x86/Makefile)"
[[ -n "${KERNEL_PATCHVER}" ]] || die "无法解析 target/linux/x86/Makefile 的 KERNEL_PATCHVER"
KMAJ="${KERNEL_PATCHVER%%.*}"
KMIN="${KERNEL_PATCHVER#*.}"; KMIN="${KMIN%%.*}"

SED_EXPR=""
if (( KMAJ > 6 || (KMAJ == 6 && KMIN >= 15) )); then
    SED_EXPR="${SED_EXPR}s/\\bdel_timer_sync\\b/timer_delete_sync/g;"
fi
if (( KMAJ > 6 || (KMAJ == 6 && KMIN >= 17) )); then
    SED_EXPR="${SED_EXPR}s/\\bfrom_timer\\b/timer_container_of/g;"
fi

step "检查 open-app-filter 内核模块与官方内核 ${KMAJ}.${KMIN} 的定时器 API 兼容性"
if [[ -z "${SED_EXPR}" ]]; then
    log "当前官方内核 ${KERNEL_PATCHVER} 无需定时器 API 兼容处理"
    exit 0
fi

# ---------------------- 2. 官方 Feeds open-app-filter -------------------------
OAF_MF=""
while IFS= read -r mf; do
    [[ -n "${mf}" ]] && { OAF_MF="${mf}"; break; }
done < <(find -L package/feeds -maxdepth 4 -type f -path '*/open-app-filter/Makefile' 2>/dev/null | sort)

if [[ -n "${OAF_MF}" ]]; then
    OAF_MF_REAL="$(readlink -f "${OAF_MF}")"
    if grep -q "OAF_TIMER_API_COMPAT" "${OAF_MF_REAL}" 2>/dev/null; then
        log "已存在 OAF 定时器 API 兼容处理，跳过：${OAF_MF}"
        exit 0
    fi

    log "为官方 Feeds open-app-filter 注入定时器 API 兼容处理：${OAF_MF}"
    python3 - "${OAF_MF_REAL}" "${SED_EXPR}" <<'PY'
import sys

path, expr = sys.argv[1], sys.argv[2]
text = open(path, "r", encoding="utf-8").read()
marker = "OAF_TIMER_API_COMPAT"
if marker in text:
    sys.exit(0)

block = (
    "\n# --- " + marker + ": Linux 6.15+/6.17+ 定时器 API 重命名兼容（构建工程自动注入） ---\n"
    "define Build/Prepare\n"
    "\t$(call Build/Prepare/Default)\n"
    "\t@if [ -d \"$(PKG_BUILD_DIR)\" ]; then \\\n"
    "\t\tfind \"$(PKG_BUILD_DIR)\" -name '*.c' -exec sed -i -E '" + expr + "' {} +; \\\n"
    "\tfi\n"
    "endef\n"
)

lines = text.splitlines(keepends=True)
inserted = False
for i, line in enumerate(lines):
    stripped = line.lstrip()
    if stripped.startswith("$(eval $(call KernelPackage") or stripped.startswith("$(eval $(call BuildPackage"):
        lines.insert(i, block)
        inserted = True
        break
if not inserted:
    lines.append(block)

with open(path, "w", encoding="utf-8") as f:
    f.write("".join(lines))
PY
    log "OAF 定时器 API 兼容处理注入完成"
    exit 0
fi

# ---------------------- 3. 兜底：第三方源本地源码 ------------------------------
FIXED_ANY=0
for d in package/custom/oaf/src package/custom/open-app-filter/src; do
    if [[ -d "${d}" ]]; then
        find "${d}" -name '*.c' -exec sed -i -E "${SED_EXPR}" {} +
        log "已直接修正本地 OAF 源码定时器 API：${d}"
        FIXED_ANY=1
    fi
done

if [[ "${FIXED_ANY}" -eq 0 ]]; then
    log "未发现 open-app-filter / kmod-oaf 包，跳过兼容处理"
fi
