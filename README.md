# OpenWrt 25.12 X86_64 自动云编译工程

使用 **Ubuntu 24.04 LTS + GitHub Actions** 全自动编译 `openwrt/openwrt`（OpenWrt **25.12** 分支）**X86_64 Generic / squashfs** 固件。仅支持手动触发、全程无人值守、自动发布 Release。

## 一、固件规格

| 项目 | 值 |
|---|---|
| 源码 | `openwrt/openwrt` @ `openwrt-25.12`（固定分支） |
| 架构 | x86/64 Generic，squashfs-combined `img.gz`（BIOS + UEFI） |
| 内核 | **保留官方内核**（不强制切换版本），所有 kmod 与官方内核严格匹配 |
| 后台 IP | 默认 `192.168.2.1`（工作流可选输入 `lan_ip`，格式 `192.168.xx.xx`） |
| 默认密码 | 空（首次登录无需密码） |
| 主机名 | `OpenWrt` |
| 时区 | `Asia/Shanghai`（`CST-8`） |
| 默认主题 | Argon |
| 默认语言 | 简体中文 |
| 根分区 / Overlay | `2048 MiB`（2G） |
| 产物命名 | `时间戳-原镜像名.img.gz`（如 `20261220-213000-openwrt-x86-64-generic-squashfs-combined.img.gz`） |

## 二、仓库结构

```
.
├── .github/workflows/build-openwrt-x86-64.yml # 工作流（仅 workflow_dispatch，每步中文注释）
├── config/X86_64.config                      # 插件、驱动、镜像配置（增删插件改这里）
├── vendor/                                   # 内置软件包：adguardhome / luci-app-adguardhome / fullconenat-nft（含源码，不联网拉取）与 argon/argon.svg 登录页图标
├── patches/fullcone/                         # 官方 25.12 包全锥形 NAT 补丁（libnftnl / nftables / firewall4）
└── scripts/
    ├── lib/common.sh                         # 公共库：日志/错误上报/前置校验/稀疏克隆/包集成
    ├── 01-init-env.sh                        # OpenWrt 官方 Feeds 写入 → 批量更新 → 安装 → 扫描成果
    ├── 02-fetch-plugins.sh                   # 第三方插件：多级源优先级 + 批量预拉 + 后置差分补漏
    ├── 03-apply-defaults.sh                  # 独立默认设置脚本：IP/密码/主机名/时区/主题/中文
    ├── 04-oaf-compat.sh                      # 适配内核 6.15+/6.17+ 定时器 API，修复 kmod-oaf 编译
    ├── 04-turboacc.sh                        # Turbo ACC 精简：仅保留流量分载/全锥形 NAT/BBR
    ├── 05-configure.sh                       # 生成 .config + 冲突处理 + 自动中文包 + 严格校验
    ├── 06-build.sh                           # 严格模式编译 + 生成精简 ERROR 定位日志
    └── 07-verify.sh                          # 产物校验（文件/格式/容量/内核模块）+ 发布说明
```

## 三、使用方法

1. Fork 或使用本仓库；进入 **Actions → OpenWrt X86_64 固件自动编译 → Run workflow** 手动触发。
   - 可选输入 **LAN IP（`lan_ip`）**：填写固件默认后台地址，格式 `192.168.xx.xx`，留空使用默认 `192.168.2.1`；脚本会校验格式与主机位（不能为 `.0`/`.255`）。
2. 工作流固定拉取 `openwrt/openwrt` 的 `openwrt-25.12` 分支，全程无人值守。
3. 编译成功后：
   - **GitHub Release**：自动创建 `OpenWrt-x86_64-<时间戳>`，上传所有 `img.gz`（文件名前带时间戳），说明中包含内核版本、固件版本、默认 IP/密码/主题/时区、SHA256 及纯净插件清单（不展示 kmod）。
   - **Artifacts**：`OpenWrt-X86_64-固件`（仅 `img.gz`，其余产物全部过滤）。
4. 编译失败时只上传 `ERROR-失败日志`（`build-error.log`），包含缺失依赖、路径错误、分支异常、模块冲突等精准定位信息，不上传完整编译日志。

## 四、默认设置自定义

编辑 [scripts/03-apply-defaults.sh](scripts/03-apply-defaults.sh) 顶部变量即可修改：

```bash
LAN_IP="${LAN_IP:-192.168.2.1}"            # 默认后台 IP（工作流输入 lan_ip 时以 LAN_IP 环境变量传入）
ROOT_PASSWORD="${ROOT_PASSWORD:-}"         # 默认 root 密码（留空 = 无密码）
FW_HOSTNAME="${FW_HOSTNAME:-OpenWrt}"      # 默认主机名
TZ_NAME="${TZ_NAME:-Asia/Shanghai}"        # 时区名称
TZ_CODE="${TZ_CODE:-CST-8}"                # 时区代码
DEFAULT_THEME="${DEFAULT_THEME:-argon}"    # 默认 LuCI 主题
DEFAULT_LANG="${DEFAULT_LANG:-zh_cn}"      # 默认 LuCI 语言
```

脚本会在拉取源码后直接替换源码中的 `config_generate`、`etc/shadow`、LuCI 默认配置，并写入首启 `uci-defaults` 兜底；同时会：

- 将 `base-files` 的 `etc/shadow` 中 root 密码置空，确保首次登录空密码生效；
- 从 `include/target.mk` 默认包清单与最终 `.config` 移除 Design 主题、KMS 服务器（vlmcsd）、FTP 服务器（vsftpd）、IP/MAC 绑定（arpbind）、Bootstrap 主题（仅保留 Argon）与 DDNS（`luci-app-ddns` / `ddns-scripts*`）；
- 删除 `feeds/luci` 集合包（如 `luci-light`）Makefile 中对 `+luci-theme-bootstrap` 的强制依赖，避免仅设 `=n` 后被依赖重新拉起；
- 精简 MultiWAN3 默认配置：删除 `interface` / `member` / `policy` 段，仅保留 `rule`（及 `globals`）；
- 网络默认：LAN 接口不勾选“委派 IPv6 前缀”（`delegate='0'`）、禁用 IPv6 前缀分配长度（移除 `ip6assign`），IPv6 设置中 RA 服务与 NDP 代理设为中继模式（`relay`）、DHCPv6 服务设为关闭（`disabled`），并移除 `ra_flags`；WAN 接口网关跃点（`metric`）默认为 `1`；WAN 接口（X86 默认 `eth1`）持久开启 `accept_ra=2`（`/etc/sysctl.d/90-ipv6-wan-accept-ra.conf` 开机兜底 + `/etc/hotplug.d/iface/90-ipv6-wan-accept-ra` 在 wan/wan6 `ifup` 时对实际设备写入 + 首启 `99-custom-defaults` 写入一次），使转发模式下仍能接收上游 RA/SLAAC；WAN6 接口保持 `proto='dhcpv6'`（由 odhcp6c 接收上游 RA/SLAAC 并驱动 netifd 状态，写入 `reqaddress='try'`、`reqprefix='auto'`、`sourcefilter='0'`、`delegate='1'`，清理 `norelease` / `multipath`）；同时创建/设置 `dhcp.wan6`（`ignore='1'`、`master='1'`、`ra/dhcpv6/ndp='relay'`）作为 odhcpd relay 主接口；**并将 `odhcp6c` 由 OpenWrt 25.12 自带的 2026-06-27（`10a5222`）升级为上游 master（2026-12-11，`3f07195`，非阻塞 socket + `poll()` 主循环，保留官方 `-DUBUS=1` 构建选项）**——旧版在“上游只发 RA、无 DHCPv6 服务器”时会无限 SOLICIT 重传并阻塞在 `recvmsg`（musl `SA_RESTART` 下 SIGIO 无法中断），导致 RA 饥饿、`ra-updated` 永不触发、wan6 恒 pending、odhcpd relay 主接口失效（详见 [scripts/03-apply-defaults.sh](scripts/03-apply-defaults.sh) 中 `1a2` 小节注释）；
- 防火墙输入 / 出站 / 转发策略全部为 ACCEPT；全锥形 NAT 默认启用（`firewall.@defaults[0].fullcone='1'`，由 firewall4 补丁识别并在 nat 链生成 `fullcone` 规则，配合 `kmod-nft-fullcone` 内核模块实际生效），系统级 BBR 由 `/etc/sysctl.d/99-custom-bbr.conf` 与 Turbo ACC 保证生效；并写入 Turbo ACC 默认配置，保证系统级 TCP 拥塞控制默认为 BBR；
- 修复 Bandix 流量监控 IPv6 漏计：新增 `/etc/hotplug.d/iface/91-lan-ipv6-prefix`，按当前 IPv6 默认路由的 WAN `/64` 前缀（不限定接口名，兼容多 WAN/WAN6）在 LAN 网桥（`br-lan`）补齐同前缀 `prefix::1/64` 全局地址，前缀变化时替换旧地址并重载 nlbwmon，使 relay 模式下的 LAN IPv6 流量可被 Bandix 识别统计；
- 修复“网络带宽监控”页面报 `SyntaxError`：实测根因为页面初始化时 `loadOUI()` 请求外网 `raw.githubusercontent.com/.../oui.json`，在部分网络下返回 503 非 JSON 错误页触发未捕获 SyntaxError 导致整页停在“加载视图中…”；构建时修补 `display.js` 的 `loadOUI()` 不再依赖外部网络（仅影响 MAC 厂商名显示），并修补 `nlbwmon-action` 在控制套接字无响应时自动重启 `nlbwmon` 后重试；
- 修复网络带宽监控（nlbwmon）统计偏小：nlbwmon 只统计 `local_network` 内“本地子网↔远端”的会话，而原列表只有 IPv4 网段（`lan` 也仅解析到 IPv4），所有 IPv6 流量被整体忽略；构建时修补 nlbwmon init 自动追加当前 WAN IPv6 `/64` 前缀，并首启将刷新间隔设为 `30s`，使 IPv4/IPv6 统计与 Bandix 量级一致；
- 构建固件时写入 GitHub 用户名（`BUILD_OWNER`，默认 `GXLCLC`）与构建时间到 `/etc/openwrt_release` 及登录横幅 `/etc/banner`，并在固件版本描述（`DISTRIB_DESCRIPTION`）后追加 `by 作者 (Build: 时间)`，状态概览页面「固件版本」同步显示作者与构建时间；构建时间精确到分钟（`YYYY-MM-DD HH:MM TZ`，不再显示秒）；
- 状态概览页面增强：新增「温度」（显示 CPU 温度，位于「架构」下方、「目标平台」上方；优先读取 coretemp/k10temp/zenpower/cpu_thermal 等 hwmon，回退 `/sys/class/thermal/thermal_zone*/temp`，由 `/usr/libexec/cpu-temp` 输出毫摄氏度，前端显示为 `xx.x °C`）与「CPU 使用率（%）」（位于「平均负载」下方；读取 `/proc/stat` 两次采样差值计算，首次采样间隔 300ms，之后随状态轮询刷新，整数显示如 `3 %`）；同时在 `luci-mod-status-index` ACL 中放行 `/proc/stat` 读取与 `/usr/libexec/cpu-temp` 执行；
- AdGuardHome 默认配置与模板中的原有拦截清单已全部清空，预置 `https://github.com/GXLCLC/Ad-blocking-list` 推荐的 3 个拦截清单：anti-AD 命中率最高列表、海哥的清单、刘淳的拦截清单；默认 DNS 配置：不保留自定义域名（`rewrites: []`）、启用 EDNS 客户端子网、启用 DNSSEC、缓存大小 `7777777` 字节、覆盖最小 TTL `120` 秒 / 最大 TTL `3600` 秒、关闭乐观缓存；**默认开启私有反向 DNS 解析器（`use_private_ptr_resolvers: true`）与客户端 IP 地址反向查找（`resolve_clients: true`）**，`local_ptr_upstreams` 默认 `127.0.0.1:53`，并在 `luci-app-adguardhome` 模式切换/重载时自动同步为当前 dnsmasq 端口（`dnsmasq-upstream` 为 `127.0.0.1:53`，`exchange` 为 `127.0.0.1:<dnsmasq 实际端口>`，如 1745）；
- DNS 防绕过与 AdGuardHome 重定向模式：默认重定向模式为「作为 dnsmasq 上游服务器（含 53 端口全量劫持）」（dnsmasq 53 → AdGuardHome 5553）；fw4 nftables 规则 `/usr/share/nftables.d/chain-post/dstnat/30-dns-hijack.nft` 将 LAN 侧全部 53 端口 DNS 请求（IPv4/IPv6、UDP/TCP）透明重定向到本机 dnsmasq:53，使客户端使用外部 DNS（如 `180.76.76.76`）或上游 IPv6 RDNSS 也无法绕过过滤；DHCP option 6 显式通告 LAN IP；原「将 53 端口劫持到 AdGuardHome」已合并进该模式（旧配置 `redirect` 启动时自动迁移为 `dnsmasq-upstream`），并移除原 iptables 劫持函数、`firewall.AdGuardHome` include 与防火墙重载触发器；保留「使用 53 端口替代 dnsmasq」模式并自动补写 DHCP option 6；DoH/DoT/私人 DNS 不在拦截范围；
- 首启设置 `smartdns.@smartdns[0].auto_set_dnsmasq='0'`，SmartDNS 默认不勾选“自动代替 DNSMasq”；默认预置 4 个 UDP 上游服务器：阿里 DNS `223.5.5.5`、腾讯 DNS `119.29.29.29`、114 DNS `114.114.114.114`、**广西联通 DNS `221.7.128.68`**（已移除 Cloudflare `1.1.1.1`）；高级设置默认：勾选域名预加载（`prefetch_domain='1'`）、不勾选缓存过期服务（`serve_expired='0'`）、缓存大小 `7777777`、不勾选持久化缓存（`cache_persist='0'`）、域名 TTL 最小 `120` / 最大 `3600`；
- 修复 `luci-app-smartdns` 状态轮询把 `Promise.all` 数组当布尔值导致“未启用也显示运行中”的显示 Bug。

## 五、预装插件（16 项，完整依赖）

1. `luci-app-smartdns`（含核心 `smartdns`；默认不自动代替 DNSMasq；官方 25.12 feeds 不提供 `smartdns-ui` 仪表盘，已随切换上游移除）
2. `luci-app-ddnsto`（默认中文，含核心 `ddnsto`）
3. `luci-app-adguardhome`（**内置 kenzok8 版本**：面板 + 核心 `adguardhome` 1.0.3 + 完整依赖，构建时将默认 Go 指向 1.27（`golang1.27` = 1.27.5）以满足其 `go >= 1.27.5` 要求；修复保存基础设置时 `enabled` 选项被误删导致服务停用、重定向失效、无法写入 `127.0.0.1#端口` 及 3000 端口无法访问的问题；默认仅预置 `GXLCLC/Ad-blocking-list` 推荐的 3 个拦截清单）
4. `luci-app-oaf` 应用过滤（**使用 kenzok8 同一套版本**：`luci-app-oaf` + `appfilter` 服务 + `kmod-oaf` 内核模块，修复用户列表/状态加载失败）
5. `luci-app-turboacc`（**仅保留流量分载、全锥形 NAT、BBR，已移除 SFE/Shortcut-FE**；全锥形 NAT 由内置 `kmod-nft-fullcone` + 官方 nftables/libnftnl/firewall4 补丁实际支持，页面状态可正确显示运行中）
6. `luci-app-mwan3`（含核心 `mwan3`；默认仅保留规则配置）
7. `luci-theme-argon`（强制同步上游最新 **3.2.3**，配置页已内置，不再安装旧版独立 `luci-app-argon-config`）
9. `luci-app-bandix`（流量监控，前后端 `luci-app-bandix` + `bandix`）
10. `luci-app-easytier`（异地组网，含核心 `easytier` + `kmod-tun`）
11. `luci-app-wol`（预装后端 `etherwake` + `wakeonlan`；官方 25.12 feeds 不含 `wol` 命令包）
12. `luci-app-upnp`（含 `miniupnpd-nftables`）
13. `luci-app-ttyd`（含核心 `ttyd`）
14. `luci-app-autoreboot`
15. `luci-app-wechatpush`
16. `luci-app-nlbwmon`（带宽监控，含核心 `nlbwmon`）

**预装命令行排障工具**：`bind-dig`（`dig` 命令）、`tcpdump`（抓包）。

**依赖冲突策略**：保留官方内核，仅允许文档指定的 `kmod-oaf` 与全锥形 NAT 所需的 `kmod-nft-fullcone` 两个外部 kmod，禁止引入其他外部 kmod。常规插件优先使用官方 Feeds，仅移除与 Feeds 重名的第三方副本；其中 **AdGuardHome 直接使用本仓库 `vendor/` 内置的 kenzok8 版本**（不再从上游拉取），**全锥形 NAT 内核模块 `fullconenat-nft` 也内置在 `vendor/`**，**OAF（luci-app-oaf / appfilter / kmod-oaf）强制使用 kenzok8 完整版本**，并移除对应官方 Feeds 同名链接以避免版本混用。

**已按要求移除的默认组件**：Design 主题、KMS 服务器（vlmcsd）、FTP 服务器（vsftpd）、IP/MAC 绑定（arpbind）、Bootstrap 主题、DDNS（`luci-app-ddns` / `ddns-scripts` / 服务商脚本及中文语言包）。

**中文语言包**：[scripts/05-configure.sh](scripts/05-configure.sh) 会扫描所有启用的 `luci-app-*` / `luci-theme-*`，发现 `po/zh_Hans` 或 `po/zh-cn` 时自动追加 `CONFIG_PACKAGE_luci-i18n-<名称>-zh-cn=y`；内置中文或没有独立语言包的插件自动跳过。

## 六、Feeds 与第三方插件源规范

### 官方 Feeds

[scripts/01-init-env.sh](scripts/01-init-env.sh) 固定写入 OpenWrt 25.12 官方软件源：

```
src-git packages https://github.com/openwrt/packages.git;openwrt-25.12
src-git luci     https://github.com/openwrt/luci.git;openwrt-25.12
src-git routing  https://github.com/openwrt/routing.git;openwrt-25.12
```

> 说明：三个官方源统一使用 `openwrt-25.12` 分支，脚本写入前会逐一校验仓库连通性与分支存在性，任一失败即终止并输出定位信息。

### 第三方源优先级

1. 先批量执行官方 Feeds，扫描 `.feeds-available.list` 找出缺失项；
2. 只对缺失项启用第三方源：`kenzok8/small-package`（`main`，优先级更高）→ `kenzok8/openwrt-packages`（`master`）；
3. 仍未找到时回退到独立维护仓库：`destan19/OpenAppFilter`、`timsaya/luci-app-bandix`、`timsaya/openwrt-bandix`；
4. **内置/强制覆盖**：`adguardhome`、`luci-app-adguardhome`、`fullconenat-nft` 直接从本仓库 `vendor/` 复制（AdGuardHome 核心同步上游最新 1.0.3，构建前将默认 Go 版本 `GO_DEFAULT_VERSION` 指向 1.27 以满足依赖），不再联网拉取；`luci-app-oaf`、`kmod-oaf`、`appfilter` 始终使用 `small-package` 中 kenzok8 版本；同时移除 `package/feeds` 下冲突的官方同名包链接（`luci-app-adguardhome`、`adguardhome`、`open-app-filter`）。

### 拉取与校验策略

- **组合克隆**：`--depth=1` 裁剪提交历史 + `--filter=blob:none` 部分克隆 + `sparse-checkout` 按需检出指定目录；
- **批量预拉 + 后置差分补漏**：先批量稀疏预拉所需目录，落地失败时仅追加检出缺失目录，不整仓下载；
- **前置强制校验**：仓库连通性、分支存在、目录完整（必须有 `Makefile`）、依赖可用（内核模块定义、`luci.mk`、`rust-values.mk`），异常直接终止并输出修复建议；
- 实际路径适配：`small-package` 中 Turbo ACC 位于 `other/lean/luci-app-turboacc`，脚本优先使用该实际路径，并保留文档中的 `others/lean/luci-app-turboacc` 作为兜底。

## 七、关键实现说明

- **严格编译**：[scripts/06-build.sh](scripts/06-build.sh) 使用不带 `-k` 的严格模式，任意包报错立即终止，不做“跳过失败包继续”，不重试判定成功，杜绝假成功与缺插件。
- **DL 缓存**：工作流通过 `actions/cache` 缓存 OpenWrt 源码的 `dl/` 目录，加速重复编译。
- **默认设置独立脚本**：密码、IP、主机名、时区、主题等全部在 [scripts/03-apply-defaults.sh](scripts/03-apply-defaults.sh)，不耦合进工作流 YAML。
- **Turbo ACC 精简与全锥形 NAT 支持**：[scripts/04-turboacc.sh](scripts/04-turboacc.sh) 重写配置与启动脚本，删除 LuCI 页面 SFE 选项，并核查包内无 SFE/Shortcut-FE 残留；同时为官方 25.12 的 `libnftnl` 1.3.1、`nftables` 1.1.6、`firewall4`（b6e5157）注入全锥形 NAT 补丁（`patches/fullcone/`），配合 `vendor/fullconenat-nft` 提供的 `kmod-nft-fullcone` 在 `dstnat_<zone>` / `srcnat_<zone>`（仅 `masq` 的 WAN 等区域）生成 `meta nfproto ipv4 fullcone` 规则并跳过 IPv4 masquerade；fw4 启动时通过 `nft -c` 自动探测内核表达式是否可用，不可用时自动回退普通 masquerade（`vendor/fullconenat-nft/src` 内置上游 `nft-fullcone@07d93b6` 源码，已预应用 Linux 6.12 签名适配、端口范围/标志支持、去掉 `-Werror` 三处改动，随仓库内置不联网下载）。
- **Bandix IPv6 统计修复**：relay 模式下 LAN 终端沿用 WAN 的 /64 前缀，但 `br-lan` 只有 `fe80::`，Bandix 通过网卡地址识别本机 IPv6 网段时会把 IPv6 流量漏计。`/etc/hotplug.d/iface/91-lan-ipv6-prefix` 按当前 IPv6 默认路由的 `from <prefix>/64`（及默认路由设备全局 /64 兜底）动态维护 `br-lan` 上的 `prefix::1/64`，前缀变化时替换旧地址，并在变更后重载 nlbwmon；不依赖 `wan6`/`wan` 固定接口名，适配多 WAN、双栈（如 `wan2v6`）场景。
- **带宽监控（nlbwmon）修复**：页面报 `SyntaxError` 的根因是上游 `display.js` 的 `loadOUI()` 在页面加载时请求 `https://raw.githubusercontent.com/jow-/oui-database/master/oui.json`，国内网络返回 503 非 JSON 错误页（XML/HTML）时 `res.json()` 抛出未捕获异常并中断 `Promise.all`；构建时把 `loadOUI()` 改为直接 `Promise.resolve()`（OUI 仅用于显示 MAC 厂商名，空数据时 `oui()` 返回 `null` 不影响流量统计）；同时修补官方 `nlbwmon-action`，在 `commit/download/periods` 前执行 `nlbw -c list` 探测，控制套接字无响应时自动 `/etc/init.d/nlbwmon restart` 后重试。另有更深层根因（导致页面完全灰色、零数据）：Linux 6.12 每个 netns 仅有一个 conntrack 事件 notifier（`net->ct.nf_conntrack_event_cb`），ctnetlink 与 `nft_fullcone` 争用同一槽位；`nft_fullcone` 在槽位被 ctnetlink 占用时跳过注册却仍置 `ct_event_notifier_registered=1`，fw4 重载/销毁 fullcone 表达式时误调 `nf_conntrack_unregister_notifier()` 清掉 ctnetlink 的 notifier，导致所有 conntrack 事件投递中断（`conntrack -E` 0 事件、nlbwmon 收不到任何流，页面无数据呈灰色）。已在 `vendor/fullconenat-nft/src/nft_ext_fullcone.c` 中修正：单 notifier 内核（≥5.15 主线）下 `nft_fullcone` 完全不注册/注销 conntrack notifier（改用 `check_mapping()` 惰性回收），并去掉 Makefile 中无效的 `CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y`；同时 `config/X86_64.config` 已开启 `CONFIG_KERNEL_NF_CONNTRACK_EVENTS=y` 与 `CONFIG_KERNEL_NETFILTER_NETLINK=y`。统计不准确（明显小于 Bandix）的根因是 IPv6 漏计：nlbwmon 仅统计 `local_network` 内会话，原配置只有 IPv4 网段且 `lan` 解析不到 IPv6 前缀（relay 模式下 `br-lan` 只有 `fe80::`），IPv6 流量 100% 被忽略（实测仅 IPv4 下载时与 Bandix 一致，IPv6 下载时 nlbwmon 零记录、Bandix 正常计数）。已修补 nlbwmon init 在启动/重载时从 IPv6 默认路由提取 WAN `/64` 并追加 `-s` 本地子网，首启默认 `refresh_interval='30s'`；修复后 IPv6 下载 nlbwmon 与 Bandix 统计一致（差值 <1%）。注：nlbwmon 按设计只统计 WAN 侧会话，LAN 内终端互访流量不计入，对比 Bandix 的“总计”（含 LAN 内流量 `l_*`）时会有差异，应对比 Bandix 的 `w_*`（WAN）数值。
- **OAF 完整版本**：`luci-app-oaf` 调用 ubus `fwx` 接口，必须与 kenzok8 的 `appfilter` 服务（`oafd`）配套；脚本强制使用同一套版本并移除官方 Feeds 旧版 `open-app-filter`，避免“无法获取用户列表 / 状态不显示 / 加载失败”；行为管理默认关闭 TCP 连接重置、应用过滤、上网控制（`tcp_rst=0`、`appfilter enable=0`、`macfilter enable=0`），可在页面中按需开启。
- **DNS 防绕过与 AdGuardHome 重定向模式修复**：`fw4` 自动加载 `/usr/share/nftables.d/chain-post/dstnat/30-dns-hijack.nft`，在 `inet fw4 dstnat`（nat prerouting）对 `iifname "br-lan"` 且目的端口为 53 的 UDP/TCP（inet 表同时覆盖 IPv4 与 IPv6）执行 `redirect to :53`，统一交给本机 dnsmasq；dnsmasq 再按 AdGuardHome 模式转发（默认「作为 dnsmasq 上游服务器（含 53 端口全量劫持）」→ `127.0.0.1#5553`），既保留 `.lan` 本地域名解析，也覆盖 IPv4/IPv6 与手写外部 DNS 客户端。配套修复：① `luci-app-adguardhome` 默认 `redirect='dnsmasq-upstream'`，并将原 `redirect`（53 端口劫持到 AdGuardHome）与 `dnsmasq-upstream` 合并为同一模式，旧配置启动时自动迁移，面板不再提供重复的 `redirect` 选项；② `exchange` 模式切换时及首启脚本 `99-custom-defaults` 显式写入 `dhcp_option='6,<LAN_IP>'`（dnsmasq 改用非 53 端口后不再自动通告自身为 DNS，否则客户端拿不到 DNS 会回退到 `180.76.76.76` 等外部 DNS）；③ 移除原实现中依赖 `xt_REDIRECT` 内核模块的 `set_iptable`/`clear_iptable`、`firewall.start` 脚本与 `firewall` 重载触发器，避免模式重载时的无效清理与日志告警。限制：仅覆盖 UDP/TCP 53 端口，DoH/DoT/私人 DNS/VPN 不在拦截范围；依赖 `AdGuardHome` 服务正常运行，若其停止需确保 dnsmasq 回退上游；LAN 接口名默认 `br-lan`。
- **AdGuardHome 内置版本**：`vendor/adguardhome`（核心同步上游最新 1.0.3，构建前将默认 Go 指向 1.27 / `golang1.27` 1.27.5）与 `vendor/luci-app-adguardhome`（kenzok8 面板）随仓库一起维护，避免上游升级引入 ACL 冲突；已修复重定向保存后不生效的根因——自定义开关模板 `enable_switch.htm` 只输出 `cbid.*` 隐藏域、缺少标准 `Flag` 依赖的 `cbi.cbe.*` 存在标记，保存基础设置时 `Flag.parse` 会删除 UCI 的 `enabled` 选项，导致服务被停用（显示“未重定向”、dnsmasq 未写入 `127.0.0.1#端口`、Web 3000 端口无法访问）；现改用 `Value` + `rmempty=false/forcewrite=true` 持久化开关，并依赖 procd `procd_add_reload_trigger` 在 uci apply 后自动 reload 应用重定向，切换“作为 dnsmasq 上游服务器”会自动写入 `127.0.0.1#端口` 并设置 `noresolv=1`。
- **SmartDNS 状态修复**：上游 `smartdns.js` 将 `Promise.all([getServiceStatus()])` 的数组结果直接当布尔值判断（数组恒为真），导致未启用也显示 RUNNING；已在构建时修补为直接返回布尔值并加数组兼容兜底；同时移除「设置」分区下与标签页重复的“常规设置”说明行（`cbi-section-descr`）。
- **Argon 登录页图标与默认外观**：[vendor/argon/argon.svg](vendor/argon/argon.svg) 为 Argon 主题的 SVG 图标，构建时覆盖主题 `htdocs/luci-static/argon/img/argon.svg` 并在登录页左侧显示；同时修正 03 脚本的登录页品牌 CSS（此前隐藏图标并居中文字），保留 Argon 默认布局：左侧 `argon.svg` 图标 + 右侧主机名（TypoGraphica / 1.8rem）；默认外观为登录页样式「居中卡片」（`login_style=centered`）、界面圆角 `200%`（`radius_scale=2`）、壁纸来源 Bing。
- **DDNSTO 页面铺满宽度**：上游 `luci-app-ddnsto` 前端 bundle 的主容器带 `max-w-5xl`（64rem / 1024px）最大宽度限制，在大屏下内容居中且两侧留白，看起来像被缩放而未铺满页面；构建时将 `.max-w-5xl{max-width:var(--container-5xl)}` 改为 `.max-w-5xl{max-width:none}`，使 DDNSTO 远程控制页面铺满 LuCI 内容区。
- **默认配置精简**：[scripts/03-apply-defaults.sh](scripts/03-apply-defaults.sh) 负责移除 Design 主题、KMS、FTP、IP/MAC 绑定、Bootstrap 主题、DDNS 默认包及 LuCI 集合对 Bootstrap 的依赖，精简 mwan3 默认配置，并设置 SmartDNS 默认不自动代替 DNSMasq、LAN/WAN IPv6（LAN RA/NDP relay、DHCPv6 disabled；WAN6 保持 `proto='dhcpv6'` + `reqaddress='try'`/`reqprefix='auto'`/`sourcefilter='0'`/`delegate='1'`，配合升级后的非阻塞 `odhcp6c` 处理仅 RA/SLAAC 上游）与网关跃点、WAN 口 `accept_ra=2` 持久化、防火墙 FullCone NAT 与 TCP CCA=BBR、系统默认 BBR。
- **AdGuardHome 默认配置**：[AdGuardHome.yaml](vendor/luci-app-adguardhome/root/etc/AdGuardHome.yaml) 与 [AdGuardHome_template.yaml](vendor/luci-app-adguardhome/root/usr/share/AdGuardHome/AdGuardHome_template.yaml) 已删除原有全部拦截清单，仅保留 3 个推荐清单：`anti-ad.net/adguard.txt`、海哥的清单（`2771936993/HG/main/hg1.txt`）、刘淳的拦截清单（`GXLCLC/Ad-blocking-list/main/adlist`）；默认不保留自定义域名（`rewrites: []`）、自定义规则为空（`user_rules: []`，不预置任何白名单/黑名单规则），仅保留上述 3 个拦截清单；DNS 配置为：启用 EDNS 客户端子网（`edns_client_subnet: true`）、启用 DNSSEC（`enable_dnssec: true`）、缓存大小 `cache_size: 7777777`、覆盖最小 TTL `cache_ttl_min: 120` / 最大 `cache_ttl_max: 3600`、关闭乐观缓存（`cache_optimistic: false`）；默认重定向模式为「作为 dnsmasq 上游服务器」（`redirect='dnsmasq-upstream'`），由 LAN 全量 53 端口 nftables 重定向兜底。
- **产物校验**：[scripts/07-verify.sh](scripts/07-verify.sh) 依次校验目标镜像存在、gzip 完整性、squashfs 标识、MBR/GPT 分区容量 ≥ 2G、rootfs 镜像实际容量 ≥ 2G、全部 kmod 版本与官方内核一致、关键内核模块包齐全（含 `kmod-oaf`、`kmod-nft-fullcone`）且 `kmod-nft-fullcone` 已进入固件 manifest；任一不达标直接终止。
- **配置增删插件**：编辑 [config/X86_64.config](config/X86_64.config)，新增 `CONFIG_PACKAGE_<包名>=y` 即启用，删除对应行即不打包；若新增插件不在 Feeds 中，需要在 [scripts/02-fetch-plugins.sh](scripts/02-fetch-plugins.sh) 的 `ENTRIES` 数组中补充候选源。

## 八、注意事项

- 首次完整编译（含 AdGuardHome / SmartDNS / EasyTier 等）耗时较长；已开启 DL 缓存，二次编译显著加快；工作流超时上限 360 分钟。
- 默认密码为空、后台 IP 默认 `192.168.2.1`（可由工作流 `lan_ip` 输入自定义为任意 `192.168.xx.xx`），公网使用请首次登录后立即设置密码。
- `kmod-oaf` 与 `luci-app-oaf` / `appfilter` 使用 kenzok8 同一套源码；脚本仅在官方内核为 6.15+/6.17+ 时自动适配定时器 API（openwrt-25.12 内核为 6.12，无需适配）；若上游接口变更导致编译失败，严格编译会直接输出定位日志，不会产出缺插件的固件。
- 仅编译并上传 squashfs 格式 `img.gz`，ext4/iso/qcow2/vmdk/vdi/vhdx 均已关闭。

## 九、许可证

本仓库原创内容（包括 GitHub Actions 工作流、`scripts/` 构建脚本、`config/X86_64.config`、`patches/` 适配补丁及文档）采用 **GNU General Public License v2.0（GPL-2.0）** 授权，完整许可证文本见仓库根目录 [LICENSE](LICENSE)。

构建过程中拉取或通过 `vendor/` 内置的第三方源码、软件包与二进制文件仍归各自原作者所有，并遵循其原有许可证（例如 OpenWrt 为 GPL-2.0、AdGuardHome 为 GPL-3.0-only、`luci-app-adguardhome` 为 Apache-2.0、`nft-fullcone` 为 GPL-2.0-only）。本仓库的 LICENSE 不改变上述第三方组件的授权条款，分发固件时请同时遵守各组件的许可证要求。

## 十、来源与致谢

本仓库是面向 OpenWrt 25.12 的自动化集成与云编译工程，不重复存放 OpenWrt 主源码：主源码与官方 Feeds 在构建时由工作流拉取，部分第三方软件包以 `vendor/` 形式随仓库内置。以下按来源整理已拉取或已纳入的源码与组件，标注原作者（或维护者）、原始项目或源码链接并致谢。**凡无法根据仓库内容或公开仓库信息确认的作者、链接，均明确标注为“待补充”，不作推测。**

### 1. OpenWrt 官方项目（构建时拉取）

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| OpenWrt 主源码（`openwrt-25.12` 分支） | OpenWrt Project 及社区贡献者 | https://github.com/openwrt/openwrt | 固件基础系统、Linux 内核与构建框架，GPL-2.0。 |
| packages Feed（`openwrt-25.12`） | OpenWrt packages 维护者及贡献者 | https://github.com/openwrt/packages | 官方软件包源，提供 `mwan3`、`nlbwmon` 等包及其依赖；各包作者见包内元数据（具体作者名单：待补充）。 |
| luci Feed（`openwrt-25.12`） | OpenWrt LuCI 维护者及贡献者 | https://github.com/openwrt/luci | LuCI 框架及 `luci-app-nlbwmon`、`luci-app-ttyd`、`luci-app-wol`、`luci-app-upnp` 等官方页面组件；具体作者名单：待补充。 |
| routing Feed（`openwrt-25.12`） | OpenWrt routing 维护者及贡献者 | https://github.com/openwrt/routing | 官方路由相关软件包源；具体作者名单：待补充。 |
| odhcp6c（升级至上游 master `3f07195`，2026-12-11） | OpenWrt 项目 odhcp6c 维护者及贡献者（该提交作者：待补充） | https://github.com/openwrt/odhcp6c | 构建时由 `scripts/03-apply-defaults.sh` 升级，修复仅 RA 上游场景下的 RA 饥饿问题，并保留 `-DUBUS=1` 构建选项。 |

### 2. kenzok8 第三方插件源（构建时按需拉取）

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| kenzok8/small-package | kenzok8 及贡献者 | https://github.com/kenzok8/small-package | 第三方插件主补充源（`main` 分支）。用于拉取 `luci-app-smartdns`、`smartdns`、`luci-theme-argon`、`luci-app-autoreboot`、`luci-app-wechatpush`、`luci-app-ddnsto`、`ddnsto`、`luci-app-easytier`/`easytier`、`luci-app-turboacc`、`luci-app-oaf`/`kmod-oaf`/`appfilter` 等；其中 `luci-app-oaf`、`kmod-oaf`、`appfilter`、`luci-theme-argon` 为强制覆盖源。 |
| kenzok8/openwrt-packages | kenzok8 及贡献者 | https://github.com/kenzok8/openwrt-packages | 第三方备选源（`master` 分支），当 `small-package` 未提供对应包时用于补漏。 |

### 3. 本仓库内置组件（`vendor/`）及其上游

| 源码 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| AdGuardHome 核心程序包（`vendor/adguardhome`，版本 1.0.3） | 程序作者：AdGuard Software Limited（AdGuard Team）；OpenWrt 包维护者：Dobroslaw Kijowski、George Sapkin | https://github.com/AdguardTeam/AdGuardHome | 网络级广告与跟踪器拦截 DNS 服务，GPL-3.0-only；构建时下载 1.0.3 源码与前端资源。 |
| luci-app-adguardhome（`vendor/luci-app-adguardhome`） | 原作者：rufengsuixing；当前维护与二次开发：kenzok8 | https://github.com/rufengsuixing/luci-app-adguardhome ；https://github.com/kenzok78/luci-app-adguardhome | 依据包内 README，许可证为 Apache-2.0；本仓库内置该面板并修复开关保存、重定向失效等问题。 |
| nft-fullcone 全锥形 NAT 内核模块（`vendor/fullconenat-nft`，源码在 `src/`，基于上游 `07d93b6`） | Chion Tang（原 `xt_FULLCONENAT` 作者）；llccd（IPv6 支持与内核移植）；Syrone Wong（nftables `fullcone` 表达式重构，`PKG_MAINTAINER`） | https://github.com/fullcone-nat-nftables/nft-fullcone | GPL-2.0-only；本仓库预应用 Linux 6.12 函数签名适配、端口范围与 NAT 标志支持、去除 `-Werror` 等改动，并修正 Linux 6.12 单一 conntrack notifier 槽位冲突问题。 |
| Argon 主题图标 `vendor/argon/argon.svg` | 作者 / 维护者：jerrykuku 及贡献者 | https://github.com/jerrykuku/luci-theme-argon | 图标取自 Argon 主题内置登录页图标（与上游一致）；主题本体由 `kenzok8/small-package` 强制同步最新 3.2.3+。 |

### 4. 其他第三方插件（通过 kenzok8 插件源拉取并按原始项目整理）

| 插件 / 组件 | 原作者 / 维护者 | 原始项目或源码链接 | 致谢说明 |
|---|---|---|---|
| SmartDNS（`smartdns`、`luci-app-smartdns`） | pymumu 及贡献者 | https://github.com/pymumu/smartdns ；https://github.com/pymumu/luci-app-smartdns | 官方 Feeds 已提供时优先使用官方源，缺失时经 kenzok8 源补漏；本仓库修复其状态轮询误判并调整默认配置。 |
| Bandix（`luci-app-bandix`、`bandix`） | timsaya | https://github.com/timsaya/luci-app-bandix ；https://github.com/timsaya/openwrt-bandix | 流量监控前后端；用于与本仓库修复后的 `nlbwmon` 统计交叉验证。 |
| EasyTier（`luci-app-easytier`、`easytier`） | EasyTier 项目及贡献者（具体个人作者：待补充） | https://github.com/EasyTier/EasyTier ；https://github.com/EasyTier/luci-app-easytier | 异地组网；经 `kenzok8/small-package` 拉取。 |
| OpenAppFilter / OAF（`luci-app-oaf`、`kmod-oaf`、`appfilter`） | 原作者：destan19 及 OpenAppFilter 贡献者；kenzok8 打包维护 | https://github.com/destan19/OpenAppFilter | 本仓库强制使用 kenzok8 完整版本以保证 ubus `fwx` 接口一致；感谢原作者的 OAF 内核模块与过滤服务实现。 |
| Turbo ACC（`luci-app-turboacc`） | 原作者：待补充 | 原始仓库：待补充（当前来源：https://github.com/kenzok8/small-package 中 `other/lean/luci-app-turboacc`） | 本仓库精简为流量分载、全锥形 NAT 与 BBR。 |
| DDNSTO（`luci-app-ddnsto`、`ddnsto`） | 原作者：待补充 | 原始仓库：待补充（当前来源：kenzok8 插件源；二进制下载源为 `fw.koolcenter.com`、`fw20.koolcenter.com`、`fw.d4ctech.com`、`fw0.koolcenter.com`） | 本仓库为其补充备用下载镜像地址，并优化其 LuCI 页面宽度。 |
| luci-app-wechatpush | 原作者：待补充 | 原始仓库：待补充（当前来源：kenzok8 插件源） | 微信推送通知插件。 |
| luci-app-autoreboot | 原作者：待补充 | 原始仓库：待补充（当前来源：https://github.com/kenzok8/small-package 中 `other/lean/luci-app-autoreboot`） | 定时重启插件。 |

### 5. 本仓库原创与适配内容

| 内容 | 作者 / 维护者 | 仓库链接 | 致谢说明 |
|---|---|---|---|
| 工作流、构建脚本、默认设置与配置（`.github/workflows/`、`scripts/`、`config/`） | GXLCLC | https://github.com/GXLCLC/WRT-X64 | GPL-2.0；基于上述开源项目完成 OpenWrt 25.12 适配与集成。 |
| 全锥形 NAT 适配补丁（`patches/fullcone/`） | GXLCLC 整理（属性定义与实现思路源自上游 nft-fullcone） | https://github.com/GXLCLC/WRT-X64 | 针对 libnftnl 1.3.1、nftables 1.1.6、firewall4 `b6e5157` 生成，GPL-2.0。 |

### 6. 致谢

感谢 OpenWrt 社区及所有 Feeds 维护者提供稳定、开放的路由器系统基础；感谢 kenzok8 长期维护第三方插件源；感谢 AdGuard Team、rufengsuixing、Chion Tang、llccd、Syrone Wong、jerrykuku、pymumu、timsaya、destan19、EasyTier 项目等所有上游作者与贡献者。没有这些开源工作，本仓库无法完成集成与验证。若您发现署名、链接有遗漏或错误，或希望补充上述“待补充”信息，欢迎通过 Issue / PR 指正。
