# OpenWrt 25.12 X86_64 自动云编译工程

使用 **GitHub Actions（Ubuntu 24.04）+ 一揽子脚本** 自动编译 `openwrt/openwrt`（**openwrt-25.12** 分支）**X86_64 Generic / squashfs** 固件。仅手动触发，全程无人值守，成功后自动发布 Release。

## 一、固件规格

| 项目 | 值 |
|---|---|
| 源码 | `openwrt/openwrt` @ `openwrt-25.12`（固定分支，保留官方内核） |
| 架构 / 产物 | x86/64 Generic，squashfs-combined `img.gz`（BIOS + UEFI） |
| 内核模块 | 全部 kmod 与官方内核严格匹配 |
| 后台 IP | 默认 `192.168.2.1`；工作流可选输入 `lan_ip`（`192.168.xx.xx`） |
| 默认密码 / 主机名 | 空密码 / `OpenWrt` |
| 时区 / 主题 / 语言 | `Asia/Shanghai` / Argon / 简体中文 |
| 根分区 / Overlay | `2048 MiB` |
| 产物命名 | `时间戳-原镜像名.img.gz`（如 `20261220-213000-openwrt-x86-64-generic-squashfs-combined.img.gz`） |

## 二、仓库结构

```
.
├── .github/workflows/build-openwrt-x86-64.yml # 工作流（仅 workflow_dispatch）
├── config/X86_64.config                      # 插件、驱动、镜像配置（增删插件改这里）
├── vendor/                                   # 内置包：adguardhome / luci-app-adguardhome / fullconenat-nft / pymumu-smartdns（打包定义）/ pymumu-luci-app-smartdns（LuCI 面板）及 argon/argon.svg
├── patches/fullcone/                         # 全锥形 NAT 补丁（libnftnl / nftables / firewall4）
└── scripts/
    ├── lib/common.sh                         # 公共函数（日志/校验/稀疏克隆等）
    ├── 01-init-env.sh                        # 官方 Feeds 写入 → 更新 → 安装 → 扫描
    ├── 02-fetch-plugins.sh                   # 第三方插件拉取、内置包复制与校验
    ├── 03-apply-defaults.sh                  # 默认设置与源码/插件修补（核心脚本）
    ├── 04-oaf-compat.sh                      # OAF 内核定时器 API 适配（内核 6.15+/6.17+）
    ├── 04-turboacc.sh                        # Turbo ACC 精简与全锥形 NAT / flowtable 补丁
    ├── 05-configure.sh                       # 生成 .config、冲突处理、中文语言包、严格校验
    ├── 06-build.sh                           # 严格模式编译
    └── 07-verify.sh                          # 产物校验与 Release 说明
```

## 三、使用方法

1. 进入 **Actions → OpenWrt X86_64 固件自动编译 → Run workflow**；可选填 `lan_ip`（留空即 `192.168.2.1`，格式校验为 `192.168.xx.xx` 且主机位不能是 `.0`/`.255`）。
2. 编译成功后自动创建 Release `OpenWrt-x86_64-<时间戳>`，上传全部 `img.gz`；说明含内核/固件版本、默认配置、SHA256 与纯净插件清单（不含 kmod）；Artifacts 为 `OpenWrt-X86_64-固件`（仅 `img.gz`）。
3. 编译失败仅上传 `ERROR-失败日志`（`build-error.log`），包含缺失依赖、路径错误、分支异常、模块冲突等定位信息。
4. 首次完整编译耗时较长（超时上限 360 分钟）；已通过 `actions/cache` 缓存 `dl/` 目录加速二次编译。

## 四、默认设置与默认配置

修改 [scripts/03-apply-defaults.sh](scripts/03-apply-defaults.sh) 顶部变量即可调整基础项：

```bash
LAN_IP="${LAN_IP:-192.168.2.1}"            # 默认后台 IP（工作流 lan_ip 以环境变量传入）
ROOT_PASSWORD="${ROOT_PASSWORD:-}"         # 默认 root 密码（留空 = 无密码）
FW_HOSTNAME="${FW_HOSTNAME:-OpenWrt}"      # 默认主机名
TZ_NAME="${TZ_NAME:-Asia/Shanghai}"        # 时区名称
TZ_CODE="${TZ_CODE:-CST-8}"                # 时区代码
DEFAULT_THEME="${DEFAULT_THEME:-argon}"    # 默认 LuCI 主题
DEFAULT_LANG="${DEFAULT_LANG:-zh_cn}"      # 默认 LuCI 语言
```

以下默认配置由 `03-apply-defaults.sh` 直接写入源码与首启 `uci-defaults`，详细根因与实现见脚本内注释：

- **账户与网络**：空密码；防火墙 input/output/forward 全 ACCEPT；全锥形 NAT（`firewall.@defaults[0].fullcone='1'`）与 TCP BBR（`/etc/sysctl.d/99-custom-bbr.conf` + Turbo ACC）默认启用；WAN 网关跃点 `1`；WAN 口持久 `accept_ra=2`。
- **dnsmasq DNS 限制**：最大 EDNS0 数据包 `1232`、最大并发查询 `300`、DNS 查询缓存 `1000` 条、最小缓存 TTL `120` 秒、最大缓存 TTL `3600` 秒。
- **IPv6**：LAN 为 RA/NDP relay、DHCPv6 关闭；WAN6 保持 `proto='dhcpv6'`（`reqaddress='try'`、`reqprefix='auto'`、`sourcefilter='0'`、`delegate='1'`）；`dhcp.wan6` 作为 odhcpd relay 主接口；`odhcp6c` 升级至上游 `3f07195`（2026-12-11，非阻塞 `poll()` 主循环，修复仅 RA 上游时的 RA 饥饿，保留 `-DUBUS=1`）。
- **组件裁剪**：移除 Design 主题、KMS（vlmcsd）、FTP（vsftpd）、IP/MAC 绑定（arpbind）、Bootstrap 主题（保留 Argon）、DDNS；去除 `luci-light` 等集合包对 bootstrap 的强依赖；mwan3 仅保留 `rule`/`globals`。
- **外观与状态概览**：Argon 登录页居中卡片、圆角 200%、显示 `vendor/argon/argon.svg` 图标、壁纸 Bing；概览页在「架构」下方新增「温度」（`/usr/libexec/cpu-temp`，hwmon 优先、thermal_zone 回退，显示 `xx.x °C`）、在「平均负载」下方新增「CPU 使用率（%）」（`/proc/stat` 采样差值，整数显示）；固件版本追加 `by 构建者 (Build: YYYY-MM-DD HH:MM TZ)`（同步写入 `openwrt_release`、`os-release`、`/etc/banner`）。
- **SmartDNS**：不自动代替 DNSMasq；4 个 UDP 上游——阿里 `223.5.5.5`、腾讯 `119.29.29.29`、114 `114.114.114.114`、广西联通 `221.7.128.68`（已移除 `1.1.1.1`）；预加载开、过期服务关、缓存 `7777777`、持久化关、TTL `120~3600`；默认开启 `smartdns-ui` 仪表盘（`ui='1'`、`ui_port='6080'`，访问 `http://路由器IP:6080`，默认账号 `admin / password`）；LuCI 面板使用作者版 `pymumu/luci-app-smartdns`：状态栏显示「打开 Web UI」按钮，常规设置提供「启用 Web UI」「Web UI 端口」选项及日志页。
- **AdGuardHome**：仅保留 3 个推荐拦截清单，`rewrites: []`、`user_rules: []`；EDNS 客户端子网开、DNSSEC 开、缓存 `7777777`、TTL `120~3600`、乐观缓存关；后备 DNS `223.5.5.5`、拦截响应 TTL `30` 秒；查询日志与统计的忽略域名开启并默认包含 `||wpad.lan^`、`||*.in-addr.arpa^`、`||*.ip6.arpa^`；默认重定向 `dnsmasq-upstream`（原 `redirect` 模式已合并并自动迁移）；fw4 将 LAN 全部 53 端口（IPv4/IPv6、UDP/TCP）透明重定向到 dnsmasq:53；`exchange` 模式自动补写 DHCP option 6；私有反向 DNS 解析器与客户端 IP 反向查找默认开启并随模式自动指向 dnsmasq 端口。
- **OAF / DDNSTO**：OAF 强制使用 kenzok8 同套版本，默认关闭 TCP 连接重置、应用过滤、上网控制；DDNSTO 已解除页面 `max-w-5xl` 宽度限制并补充下载备用镜像。
- **带宽监控**：修复 nlbwmon 页面 `SyntaxError`（离线 OUI）、IPv6 漏计（WAN `/64` 注入 + 30s 刷新）、`nft_fullcone` 误清 ctnetlink notifier 问题；新增 `91-lan-ipv6-prefix` 热插拔维护 `br-lan` 前缀。

## 五、预装插件（15 项）与排障工具

1. `luci-app-smartdns`（LuCI 面板使用 `pymumu/luci-app-smartdns` 48.5，含 `smartdns` + `smartdns-ui` 仪表盘；打包定义使用 `pymumu/openwrt-smartdns`，核心 48.5.20261230 + `smartdns-webui`；不自动代替 DNSMasq）
2. `luci-app-ddnsto`（含 `ddnsto`，默认中文）
3. `luci-app-adguardhome`（内置 kenzok8 版：面板 + `adguardhome` 1.0.3 + 完整依赖；构建时 Go 指向 1.27 / `golang1.27` 1.27.5；修复开关保存导致服务停用等 Bug）
4. `luci-app-oaf`（kenzok8 同套：`luci-app-oaf` + `appfilter` + `kmod-oaf`，修复用户列表/状态加载失败）
5. `luci-app-turboacc`（仅保留流量分载、全锥形 NAT、BBR，已移除 SFE/Shortcut-FE；全锥形由内置 `kmod-nft-fullcone` + 官方包补丁生效）
6. `luci-app-mwan3`（含 `mwan3`）
7. `luci-theme-argon`（强制同步上游 3.2.3，配置页已内置，不再装旧 `luci-app-argon-config`）
8. `luci-app-bandix`（含 `bandix`）
9. `luci-app-easytier`（含 `easytier` + `kmod-tun`）
10. `luci-app-wol`（后端 `etherwake` + `wakeonlan`）
11. `luci-app-upnp`（含 `miniupnpd-nftables`）
12. `luci-app-ttyd`（含 `ttyd`）
13. `luci-app-autoreboot`
14. `luci-app-wechatpush`
15. `luci-app-nlbwmon`（含 `nlbwmon`）

**排障工具**：`bind-dig`（`dig`）、`tcpdump`。

**依赖冲突策略**：保留官方内核，仅允许外部 `kmod-oaf` 与 `kmod-nft-fullcone` 两个 kmod。常规插件优先官方 Feeds；`adguardhome`、`luci-app-adguardhome`、`fullconenat-nft` 直接使用 `vendor/` 内置包；OAF 强制 kenzok8 版本并移除官方同名链接，避免版本混用。

**中文语言包**：[scripts/05-configure.sh](scripts/05-configure.sh) 自动为启用的 `luci-app-*` / `luci-theme-*` 追加 `luci-i18n-<名称>-zh-cn=y`（需存在 `po/zh_Hans` 或 `po/zh-cn`）。

## 六、Feeds 与第三方插件源

官方 Feeds 由 [scripts/01-init-env.sh](scripts/01-init-env.sh) 固定写入并校验分支存在性：

```
src-git packages https://github.com/openwrt/packages.git;openwrt-25.12
src-git luci     https://github.com/openwrt/luci.git;openwrt-25.12
src-git routing  https://github.com/openwrt/routing.git;openwrt-25.12
```

- **第三方源优先级**：仅当官方 Feeds 缺失对应包时启用——`kenzok8/small-package`（`main`）→ `kenzok8/openwrt-packages`（`master`）→ 独立仓（`destan19/OpenAppFilter`、`timsaya/luci-app-bandix`、`timsaya/openwrt-bandix`）。
- **内置/强制覆盖**：`adguardhome`、`luci-app-adguardhome`、`fullconenat-nft` 从 `vendor/` 复制；`luci-app-oaf`、`kmod-oaf`、`appfilter` 始终取 `small-package` 版本。
- **拉取方式**：`--depth=1 --filter=blob:none` + `sparse-checkout` 批量预拉，缺失目录差分补漏；校验仓库连通性、分支、`Makefile`、内核模块定义、`luci.mk` 与 `rust-values.mk`。
- 路径适配：Turbo ACC 位于 `small-package` 的 `other/lean/luci-app-turboacc`（脚本优先该路径）。

## 七、关键实现说明

- **严格编译与校验**：`06-build.sh` 不带 `-k`，任意包报错即终止；`07-verify.sh` 校验镜像存在、gzip/squashfs 完整性、分区与 rootfs ≥ 2G、全部 kmod 与内核匹配、`kmod-oaf` / `kmod-nft-fullcone` 在场，任一失败即终止。
- **全锥形 NAT**：`patches/fullcone/` 针对 libnftnl 1.3.1、nftables 1.1.6、firewall4 注入 fullcone 支持；`vendor/fullconenat-nft` 基于上游 `07d93b6` 并已适配 Linux 6.12 函数签名、端口范围/标志、去除 `-Werror`，同时修复单 conntrack notifier 槽位冲突（`nft_fullcone` 不再注册/注销 conntrack notifier，改用惰性回收）。
- **AdGuardHome**：`vendor/` 内置核心 1.0.3 与 kenzok8 面板；修复 `enable_switch.htm` 缺少 `cbi.cbe.*` 导致保存后删除 `enabled` 的问题（改用 `Value` 持久化 + reload trigger）；重定向模式合并为 `dnsmasq-upstream` / `exchange`，移除 iptables 劫持、`firewall.start` 与防火墙重载触发；默认前缀补丁见 `/usr/share/nftables.d/chain-post/dstnat/30-dns-hijack.nft`。
- **SmartDNS / Argon / DDNSTO**：SmartDNS 的 `smartdns` 打包定义与 `luci-app-smartdns` 面板均替换为作者版（`vendor/pymumu-smartdns/Makefile`、`vendor/pymumu-luci-app-smartdns/`，commit `8eaf422`），LuCI 中提供 Web UI 开关、端口与「打开 Web UI」入口；Argon 同步上游 3.2.3 并覆盖登录图标；DDNSTO 将 `.max-w-5xl` 宽度限制改为 `none`。
- **带宽监控**：`display.js` 的 `loadOUI()` 改为不再请求外网；`nlbwmon-action` 控制套接字无响应时自动重启 nlbwmon；nlbwmon init 自动追加 WAN IPv6 `/64` 子网；`91-lan-ipv6-prefix` 热插拔按默认路由前缀维护 `br-lan` 的 `/64` 地址并重载 nlbwmon。Bandix 默认 `offline_timeout=120s`、开启邻居表周期清理（`traffic_neighbor_flush_enable=1`、`traffic_neighbor_flush_interval=120s`），避免 STALE 邻居条目导致离线设备一直显示在线。注意 nlbwmon 只统计 WAN 侧会话，对比 Bandix 应看 `w_*` 而非含 LAN 的 `t_*`。
- **配置增删插件**：编辑 [config/X86_64.config](config/X86_64.config)（`CONFIG_PACKAGE_<包名>=y`）；非 Feeds 包需在 [scripts/02-fetch-plugins.sh](scripts/02-fetch-plugins.sh) 的 `ENTRIES` 中补充候选源。

## 八、注意事项

- 默认空密码且后台默认 `192.168.2.1`，公网使用前请首次登录后立即设置密码。
- 仅编译并上传 squashfs `img.gz`，ext4/iso/qcow2/vmdk/vdi/vhdx 均已关闭。
- `kmod-oaf` 与 `luci-app-oaf` / `appfilter` 必须使用 kenzok8 同一套源码；当前 25.12 内核为 6.12，不触发 6.15+/6.17+ 的定时器适配分支。
- `scripts/03-apply-defaults.sh` 包含大量基于上游文本锚点的修补；上游源码格式变化可能导致编译失败，需结合失败日志与离线模拟更新锚点。
- SmartDNS 采用 `pymumu/openwrt-smartdns` 打包定义（覆盖官方 feeds 的 `net/smartdns/Makefile`）与 `pymumu/luci-app-smartdns` 面板（覆盖官方 feeds 的 `luci/applications/luci-app-smartdns`）：构建需要 Rust（`rust/host` + `rust-package.mk`）、`libclang-dev` 与 Node.js 22/npm（`smartdns-webui` 使用 Next.js 16，要求 Node >= 20.9）；工作流已通过 `actions/setup-node@v4` 安装 Node 22。`smartdns-ui` 默认账号为 `admin / password`，且默认监听 `[::]:6080`，公网使用请修改密码或限制 WAN 访问。

## 九、许可证

本仓库原创内容（工作流、`scripts/`、`config/X86_64.config`、`patches/` 及文档）采用 **GNU General Public License v2.0（GPL-2.0）**，完整文本见根目录 [LICENSE](LICENSE)。`vendor/` 与构建过程中拉取的第三方组件仍遵循各自许可证（如 OpenWrt GPL-2.0、AdGuardHome GPL-3.0-only、`luci-app-adguardhome` Apache-2.0、`nft-fullcone` GPL-2.0-only）。

## 十、来源与致谢

本仓库不存放 OpenWrt 主源码：主源码与官方 Feeds 构建时拉取，部分第三方包以 `vendor/` 内置。以下按来源标注作者、链接与致谢；**无法确认的信息明确标注“待补充”，不作推测**。

### 1. OpenWrt 官方项目（构建时拉取）

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| OpenWrt 主源码（`openwrt-25.12`） | OpenWrt Project 及贡献者 | https://github.com/openwrt/openwrt | 固件基础系统、内核与构建框架，GPL-2.0。 |
| packages Feed（`openwrt-25.12`） | OpenWrt packages 维护者及贡献者 | https://github.com/openwrt/packages | 提供 `mwan3`、`nlbwmon` 等；具体作者：待补充。 |
| luci Feed（`openwrt-25.12`） | OpenWrt LuCI 维护者及贡献者 | https://github.com/openwrt/luci | LuCI 框架及 `nlbwmon`/`ttyd`/`wol`/`upnp` 页面；具体作者：待补充。 |
| routing Feed（`openwrt-25.12`） | OpenWrt routing 维护者及贡献者 | https://github.com/openwrt/routing | 官方路由软件包源；具体作者：待补充。 |
| odhcp6c（升级至上游 `3f07195`，2026-12-11） | OpenWrt odhcp6c 维护者及贡献者（该提交作者：待补充） | https://github.com/openwrt/odhcp6c | 修复仅 RA 上游的 RA 饥饿，保留 `-DUBUS=1`。 |

### 2. kenzok8 第三方插件源（构建时按需拉取）

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| kenzok8/small-package | kenzok8 及贡献者 | https://github.com/kenzok8/small-package | 主补充源（`main`）；提供 SmartDNS、Argon、autoreboot、wechatpush、DDNSTO、EasyTier、Turbo ACC、OAF 等。 |
| kenzok8/openwrt-packages | kenzok8 及贡献者 | https://github.com/kenzok8/openwrt-packages | 备选补漏源（`master`）。 |

### 3. 本仓库内置组件（`vendor/`）

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| AdGuardHome 包（`vendor/adguardhome`，1.0.3） | AdGuard Software Limited；OpenWrt 包维护者 Dobroslaw Kijowski、George Sapkin | https://github.com/AdguardTeam/AdGuardHome | DNS 广告拦截服务，GPL-3.0-only。 |
| luci-app-adguardhome（`vendor/luci-app-adguardhome`） | 原作者 rufengsuixing；维护 kenzok8 | https://github.com/rufengsuixing/luci-app-adguardhome ；https://github.com/kenzok78/luci-app-adguardhome | 面板，Apache-2.0；本仓库修复开关保存与重定向失效等问题。 |
| nft-fullcone（`vendor/fullconenat-nft`，基于上游 `07d93b6`） | Chion Tang（原 xt_FULLCONENAT）；llccd（IPv6/移植）；Syrone Wong（nftables fullcone） | https://github.com/fullcone-nat-nftables/nft-fullcone | GPL-2.0-only；预应用 Linux 6.12 适配与 conntrack notifier 修复。 |
| Argon 图标 `vendor/argon/argon.svg` | jerrykuku 及贡献者 | https://github.com/jerrykuku/luci-theme-argon | 图标取自 Argon 主题；主题本体由 kenzok8 源同步 3.2.3+。 |

### 4. 其他第三方插件（经 kenzok8 源拉取）

| 插件 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| SmartDNS（`smartdns`、`smartdns-ui`、`smartdns-webui`、`luci-app-smartdns`） | pymumu 及贡献者 | https://github.com/pymumu/smartdns ；https://github.com/pymumu/openwrt-smartdns ；https://github.com/pymumu/smartdns-webui ；https://github.com/pymumu/luci-app-smartdns | 核心与仪表盘打包定义来自 `pymumu/openwrt-smartdns`（`vendor/pymumu-smartdns/Makefile`，核心 48.5.20261230、webui commit 6760546）；LuCI 面板来自 `pymumu/luci-app-smartdns`（`vendor/pymumu-luci-app-smartdns/`，commit 8eaf422，替换官方 feeds 旧版 1.2023.42），提供 Web UI 开关、端口与打开入口；本仓库调整默认配置并将默认本地端口设为 6053。 |
| Bandix（`luci-app-bandix`、`bandix`） | timsaya | https://github.com/timsaya/luci-app-bandix ；https://github.com/timsaya/openwrt-bandix | 流量监控；用于与修复后的 nlbwmon 交叉验证。 |
| EasyTier（`luci-app-easytier`、`easytier`） | EasyTier 项目及贡献者（具体个人作者：待补充） | https://github.com/EasyTier/EasyTier ；https://github.com/EasyTier/luci-app-easytier | 异地组网。 |
| OpenAppFilter / OAF | 原作者 destan19 及贡献者；kenzok8 打包 | https://github.com/destan19/OpenAppFilter | 强制使用 kenzok8 完整版本以保证 ubus `fwx` 一致。 |
| Turbo ACC（`luci-app-turboacc`） | 原作者：待补充 | 原始仓库：待补充（当前来源：`kenzok8/small-package` 的 `other/lean/luci-app-turboacc`） | 精简为流量分载、全锥形 NAT 与 BBR。 |
| DDNSTO（`luci-app-ddnsto`、`ddnsto`） | 原作者：待补充 | 原始仓库：待补充（来源 kenzok8；二进制源 `fw.koolcenter.com`、`fw20.koolcenter.com`、`fw.d4ctech.com`、`fw0.koolcenter.com`） | 补充备用下载镜像并优化页面宽度。 |
| luci-app-wechatpush | 原作者：待补充 | 原始仓库：待补充（当前来源：kenzok8 插件源） | 微信推送通知。 |
| luci-app-autoreboot | 原作者：待补充 | 原始仓库：待补充（当前来源：`kenzok8/small-package` 的 `other/lean/luci-app-autoreboot`） | 定时重启。 |

### 5. 本仓库原创与适配内容

| 内容 | 作者 / 维护者 | 仓库链接 | 致谢说明 |
|---|---|---|---|
| 工作流、构建脚本、默认设置与配置 | GXLCLC | https://github.com/GXLCLC/WRT-X64 | GPL-2.0。 |
| 全锥形 NAT 适配补丁（`patches/fullcone/`） | GXLCLC 整理（思路源自上游 nft-fullcone） | https://github.com/GXLCLC/WRT-X64 | 针对 libnftnl 1.3.1、nftables 1.1.6、firewall4 `b6e5157`，GPL-2.0。 |

感谢 OpenWrt 社区、所有 Feeds 维护者、kenzok8 以及 AdGuard Team、rufengsuixing、Chion Tang、llccd、Syrone Wong、jerrykuku、pymumu、timsaya、destan19、EasyTier 项目等上游作者与贡献者。若署名或链接有遗漏、错误，或需补充“待补充”信息，欢迎 Issue / PR 指正。
