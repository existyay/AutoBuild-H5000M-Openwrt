# 工程记录

本文件保存 README 精简后移出的技术内容：上游选型论证、组件集成细节、实机反馈的
逐条根因分析、参考工程软件包审计、以及仿真测试的实测结论。

面向使用者请读 [README](../README.md)；代理相关内核模块的逐包证据见
[proxy-kmod-audit.md](proxy-kmod-audit.md)。

---

## 一、为什么上游选 `openwrt/openwrt` main（SNAPSHOT）

这是本工程最关键的一个结论，已逐条核对官方发布产物：

1. **H5000M 设备支持是 2026-01-09 才进上游的**：

   ```
   6487cc9a1f  mediatek: add support for Hiveton H5000M
   ```

   落在 `target/linux/mediatek/image/filogic.mk` 的 `Device/hiveton_h5000m`
   （DTS 为 `target/linux/mediatek/dts/mt7987a-hiveton-h5000m.dts`）。

2. **它不在任何已发布的 25.12.x 里**。逐个核对
   `https://downloads.openwrt.org/releases/<ver>/targets/mediatek/filogic/profiles.json`：

   | 版本 | profiles.json 是否含 `hiveton_h5000m` |
   | --- | --- |
   | 25.12.0 / 25.12.1 / 25.12.2 / 25.12.3 / 25.12.4 / 25.12.5 | **否** |
   | snapshots（`r36216-f0d3e332e5`） | **是** |

   `openwrt-25.12` **分支** HEAD 上确实有该设备（在 25.12.5 tag 之后被 cherry-pick），
   但还没有任何一个 25.12.x 发布镜像带着它。

3. 因此 **SNAPSHOT `main` 既是“最新的”、也是当前唯一真正发布 H5000M 镜像的主线上游**。

4. 上游 H5000M 的 `DEVICE_PACKAGES` 已经包含风扇所需的一切：

   ```
   kmod-hwmon-pwmfan kmod-usb3 mt7987-2p5g-phy-firmware kmod-mt7996e kmod-mt7992-23-firmware
   ```

   也就是说 `pwm-fan` 驱动和 MT7992 固件由官方 target 提供，本工程不需要碰内核。

5. 这也正是各插件维护者验证过的基线：

   * `luci-app-h5000m-fancontrol` README：兼容 `OpenWrt SNAPSHOT`；
   * `ddimension` 二进制源同时发布 `stable/snapshot/` 与 `stable/openwrt-25.12/`，
     两者都有 `aarch64_cortex-a53`；
   * `FAN789/openwrt-H5000M` 钉住的回退基线是 snapshot `r35844`。

> 上游 revision、kernel 版本与 **kernel ABI** 会随 snapshot 变化。本工程把它们写进产物
> 的 `BUILD-INFO.txt` —— 预编译插件的 `.apk` 必须与该 ABI 匹配才能装到这块固件上。

参数集中在 `configs/upstream.env`：

```sh
OPENWRT_REPO_URL=https://github.com/openwrt/openwrt.git
OPENWRT_REPO_BRANCH=main
OPENWRT_PINNED_REVISION=${OPENWRT_PINNED_REVISION:-7e7770d865450d7d4124e4599eefae9231ca62e1}
OPENWRT_PINNED_SNAPSHOT=${OPENWRT_PINNED_SNAPSHOT:-r0-7e7770d}
OPENWRT_TRACK=latest          # latest 跟随分支头；pinned 复现指定 revision
OPENWRT_TARGET=mediatek
OPENWRT_SUBTARGET=filogic
OPENWRT_PROFILE=hiveton_h5000m
```

等 25.12.6 带上该设备后，把 `OPENWRT_REPO_BRANCH` 改成 `openwrt-25.12` 即可切到稳定分支。

**候选 pin 的验证顺序（不必先改文件）**：`OPENWRT_PINNED_REVISION` 与
`OPENWRT_PINNED_SNAPSHOT` 都写成 `${VAR:-默认值}`，所以一个候选 commit 可以在
不改仓库的前提下被完整编译验证：

```sh
# 本地：直接编译指定 commit
scripts/local-build.sh --revision 14a07b78e9ac9d604547533550e6aa41955ac588
# CI：把候选 sha 写进仓库变量 OPENWRT_PINNED_REVISION，然后 workflow_dispatch 勾 pinned
```

只有“镜像 + apk 仓库 + publish”都过的那次构建，才允许把候选 sha 写回
`configs/upstream.env`。`build.yml` 把这个变量当数据传给脚本（不做文本插值，避免
template-injection），并在使用前校验“40 位小写 hex”。CI 的 Build 步骤还会把 Resolve
步骤算出的 revision 通过 `OPENWRT_REVISION` 交给 `local-build.sh`，保证**缓存键描述的
那棵树就是真正编译的树** —— 否则 `git ls-remote` 与 clone 之间分支头移动，缓存就指向了
一个没被用过的 revision（BUILD-INFO 里 `openwrt_revision_source` 记录它是
`latest`/`pinned`/`caller`）。

`OPENWRT_PINNED_SNAPSHOT` 必须描述同一个 commit（其尾部七位等于该 revision 的前七位）；
`write_build_info()` 在两者对不上时会丢弃这个标签、退回树内推导的 `r0-<sha>`，
所以升级 pin 要同时改这两行。

---

---

## 二、三个 H5000M 组件

### 1. 风扇管理 — `luci-app-h5000m-fancontrol`

* 来源：<https://github.com/FAN789/luci-app-h5000m-fancontrol>（当前 2.1.0）
* 提供：静音/均衡/性能/自定义四条温度曲线、手动 PWM、滞回、降速延迟、启动助推、
  传感器故障安全模式，简体中文界面。
* 依赖 `kmod-hwmon-pwmfan` —— 官方 H5000M profile 已经带上。

**必须同时打设备树补丁**：`mt7987.dtsi` 给 `cpu-thermal` 定义了四张 cooling map，
其中三张会与用户态控制器抢同一个 PWM 通道。`patches/0001-h5000m-userspace-fan-control.patch`
（从该插件 2.1.0 的 `openwrt-patches/` 原样导入）删掉 `cpu-active-high` / `cpu-active-low` /
`cpu-passive`，**保留 `cpu-active-hot`**，所以内核的 CPU 降频、高温与临界关机保护不受影响。

该补丁由 `scripts/verify-upstream-integration.sh` 对 mainline 当前 head 的树
`git apply --check` 验证（该脚本同时是 `checks.yml::upstream` 门禁）。注意
`mt7987.dtsi` 里那四个 cooling-map 节点必须仍然存在，否则 `/delete-node/` 会
找不到目标——这正是"上游漂移"的一种，脚本会报出来。

### 2. 出口优先级 — `luci-app-h5000m-netmode`

* 来源：<https://github.com/FAN789/luci-app-h5000m-netmode>（当前 1.3.1）
* 提供：有线 WAN 优先 / 5G 优先 / 仅有线 / 仅 5G 四种策略，接口 hotplug 自动重算，
  切换出口时自动重载已安装的代理服务，并约束 IPv6 出口。
* 状态：只读查询与策略写入分权（普通监控账号改不了出口策略）。

### 3. 5G 拨号 — `ddimension/wwand`

* 来源：<https://github.com/ddimension/wwand>，OpenWrt 包定义在
  [`ddimension/openwrt-repo`](https://github.com/ddimension/openwrt-repo) feed（本工程已作为
  `src-git wwand` 引入）。
* H5000M 内置模组是 **TD Tech MT5700M**（USB `3466:3301`），以 **cdc_ncm** 枚举并带 AT 侧信道
  —— 正好由 `wwand` 的 **NCM 后端**原生驱动，不需要 `comgt-ncm`、`ModemManager` 或 `uqmi`。
* 同时启用 `wwand-qmi` / `wwand-mbim`，覆盖 USB 与 M.2 位的 QMI / MBIM 模组；
  `wwand-mhi` 未默认开启（PCIe/MHI 模组才需要）。
* 约 3 MB RSS、正常运行时零进程派生；配置全部在 `/etc/config/network`（WireGuard 风格）。

---

---

## 三、集成缝：wwand ↔ netmode

两个组件默认互不认识，本工程用一个极小的板级胶水包把它们接起来，**不改任何一方源码**：

```
local-packages/h5000m-integration/
├── Makefile
└── files/
    ├── usr/sbin/h5000m-wwan-provision          # 幂等配置器
    ├── etc/uci-defaults/91-h5000m-wwan         # 首启调用
    └── etc/hotplug.d/usb/50-h5000m-wwan        # 模组后枚举时调用
```

冲突点在于 **netmode 靠“名字”找 5G 接口**：它的 `discover_modem_interfaces()` 读
`network.MT5700M.device` / `.ifname`，否则回退到名为 `MT5700M` 或 `USB` 的 section；
而它的 `iface` hotplug 守卫只处理带 `modem_config` 或 `managed_by mt5700m` 的接口。
wwand 那一侧则是 `config wwand_modem` + `option proto 'wwand'`。

因此 `h5000m-wwan-provision` 在首启（或模组后枚举）时写入正好满足双方约定的一小段配置：

```uci
config wwand_modem 'm0'
	option device 'wwan0'      # 实际探测到的 MT5700M 数据 netdev
	option path '1-1'          # 稳定 sysfs 锚点，L3 改名后仍可绑定

config interface 'MT5700M'
	option proto 'wwand'
	option modem 'm0'
	option pdp_type 'ipv4v6'
	option metric '50'
	option defaultroute '1'
	option auto '1'
	option managed_by 'wwand'
	option modem_config 'wwand'   # netmode hotplug 守卫标记
```

结果：wwand 掌管数据面，netmode 看到一个一等公民的 modem 接口，两个上游包都可以原样跟进。
脚本幂等——`network.MT5700M` 一旦存在就完全不动它。若模组尚未枚举，脚本什么都不做，
交给 wwand 自己的 autosetup 建默认 `wwan0`。

#### 谁负责让配置生效（首启 vs 运行期）

这两个脚本各有两条调用路径，**只有运行期那条需要主动生效**：

| 调用路径 | 时机 | 生效方式 |
| --- | --- | --- |
| `/etc/uci-defaults/91-h5000m-wwan` | S10boot，netifd 尚未启动 | netifd 在 S20network 自己读配置，`auto '1'` 的接口自动起，**不需要** reload |
| `/etc/hotplug.d/usb/50-h5000m-wwan` | 运行期，模组后枚举 | netifd 已在跑，`uci commit` 不会通知它；脚本创建后补一次 `ubus call network reload` |

运行期那条曾经是个真 bug：provisioner 写完 `network.MT5700M` 就把 wwand 的
`autosetup` 关掉，而 hotplug 更本不通知 netifd，于是后枚举的模组永远不会起接口，
直到重启或手动 `ifup`。现在由 hook 判断"本次是否新建了 section"，只在新建时
reload一次（模组反复重枚举不会反复重载网络）。首启那条故意不加 reload：S10boot 时
连 netifd 进程都没有，只会白报错。

### wwand 与 luci-app-mt5700m 互斥

两者都会驱动同一个 cdc_ncm 数据面、都想拥有 `network.MT5700M`。默认取 **wwand**；
若同时打开，`resolve_modem_stack()` 会大声提示并自动关掉 `luci-app-mt5700m`
（沿用参考工程处理 QModem / 原版 modem 互斥的同一套做法）。

需要哪个由用途决定：

| 想要 | 选择 |
| --- | --- |
| 原生 QMI/MBIM/NCM 拨号、eSIM、多模组、~3 MB 内存占用 | `ENABLE_WWAND=true`（默认） |
| 模组温度进风扇曲线（fancontrol 读 mt5700m 的温度缓存）、MT5700M 专用面板 | `ENABLE_MT5700M=true ENABLE_WWAND=false` |

互斥不只是"两个开关不同时打开"，而是三条独立机制各自保证的：

1. `resolve_modem_stack()` 在配置生成前就把两者掰开，wwand 胜出并打印警告。
2. `h5000m-integration` **不硬依赖** wwand，而是写成
   `DEPENDS:=+PACKAGE_wwand:wwand +PACKAGE_wwand:luci-proto-wwand`：只有 wwand 已被选中时
   才要求它。写成 `+wwand` 会把整个 wwand 栈拖进每一个镜像，包括 mt5700m 那条路径。
3. 首启 provisioner 开头就检查 `/lib/netifd/proto/wwand.sh`，不存在直接退出。否则在
   mt5700m 镜像上它会写一个 `proto wwand` 的接口，而那个 proto 根本没装。

另外，`luci-app-mt5700m` 硬依赖 `ubus-at-daemon` 与 `sms-tool_q`，这两个包**只**存在于
[FUjr/QModem](https://github.com/FUjr/QModem) feed 里。所以 `write_feeds_conf()` 只在
`ENABLE_MT5700M=true` 时把它追加进 `feeds.conf.default`——wwand 构建完全看不到 QModem，
因为后者是一整套竞争性的 modem 栈（自带驱动和自带 LuCI 面板）。切换开关后 feeds 集合变了，
`feed_tree_is_complete()` 会忽略 `--skip-feeds-update` 强制更新一次，`prune_stale_feeds()`
则清掉上一次留下的 `package/feeds/<feed>` 软链。

---

---

## 四、目录结构

```
.
├── .github/workflows/build.yml             云编译（周更 + 手动 + tag）
├── configs/
│   ├── upstream.env                        上游仓库/分支/钉住 revision/目标三元组
│   ├── h5000m.config                       .config 基线（target、LuCI、中文、工具、IPv6）
│   ├── pins.env                            版本钉（sing-box），构建与门禁共读
│   └── apk-repo-manifest.sh                apk 仓库必须能装的包清单（脚本与 CI 共读）
├── feeds.conf.default                      OpenWrt 官方 feeds + ddimension(wwand) feed
├── patches/
│   ├── 0001-h5000m-userspace-fan-control.patch   设备树风扇策略补丁
│   └── 0002-h5000m-mt76-txwi-fix.patch           mt76 TXWI 缺陷修复（上游未合并）
├── mt76-patches/
│   └── 100-mt7996-always-fill-txwi.patch    0002 的原始内容（供单独取用/提交上游）
├── local-packages/
│   └── h5000m-integration/                 wwand ↔ netmode 板级胶水
└── scripts/
    ├── local-build.sh                      唯一构建入口（本地与 CI 共用）
    ├── check-deps.sh                       主机依赖与资源检查
    ├── check-workflow-contracts.sh         工作流契约门禁（可本地跑）
    ├── check-action-inputs.sh              核对 action 输入声明
    ├── check-build-info-comments.sh        BUILD-INFO 注释不会被 heredoc 吃掉
    ├── fetch-cache.sh                      分块并并发拉取构建缓存（绕开 16 GB 单流）
    ├── coverage-test.sh                    配置覆盖测试（不完整编译）
    ├── rootfs-script-test.sh               根文件系统脚本回归（chroot + qemu，跑首启脚本）
    ├── verify-apk-repo.sh                  本地校验 apk 仓库能装上每个前端
    ├── verify-upstream-integration.sh      上游漂移与补丁链自检
    ├── ci-status.sh                        查询当前分支的门禁状态
    └── serve-apk-repo.sh                   本地起一个 apk 仓库用于真机/模拟器联调
```

---

---

## 五、本地编译

需要 x86_64 Linux。先看主机是否就绪：

```sh
./scripts/check-deps.sh
```

配置阶段（拉源码 + feeds + 打补丁 + defconfig + 校验包集合，**不编译**）：

```sh
./scripts/local-build.sh --config-only
```

完整编译：

```sh
./scripts/local-build.sh                      # 首次会自动装依赖？不会——先跑下面这条
./scripts/local-build.sh --install-deps       # Debian/Ubuntu 用 apt，Arch 用 pacman
./scripts/local-build.sh
```

常用参数：

| 参数 | 说明 |
| --- | --- |
| `--install-deps` | 安装编译依赖（apt-get 或 pacman） |
| `--prepare-only` | 拉到源码/feeds/补丁/本地包后停止 |
| `--config-only` | 再跑 defconfig 与包校验后停止 |
| `--pinned` | 编译 `OPENWRT_PINNED_REVISION` 而不是分支头 |
| `--revision <sha>` | 编译指定的 40 位 commit（覆盖面比 `--pinned` 大，用于验证候选 pin） |
| `--skip-toolchain` | 跳过显式 `make toolchain/install` |
| `--skip-download` | 跳过 `make download` |
| `--skip-feeds-update` | 复用已有 feeds（本地迭代提速） |

功能开关（环境变量，沿用参考工程命名）：

```sh
# 板级功能栈
ENABLE_FANCONTROL=true    # luci-app-h5000m-fancontrol + 设备树补丁
ENABLE_NETMODE=true       # luci-app-h5000m-netmode
ENABLE_WWAND=true         # ddimension/wwand 拨号
ENABLE_MT5700M=false      # luci-app-mt5700m（与 wwand 互斥）

# 可选服务
ENABLE_UPNP=true ENABLE_ADBLOCK=false
ENABLE_DOCKERMAN=false
ENABLE_NIKKI=false ENABLE_OPENCLASH=false ENABLE_MOSDNS=true
ENABLE_HOMEPROXY=false ENABLE_ADGUARDHOME=false
```

三个板级插件（`luci-app-h5000m-fancontrol` / `-netmode` / `-mt5700m`）不在任何 feed 里，
构建脚本会把它们从各自上游仓库克隆到 `package/`；**克隆失败会直接中止构建**，不会产出一个
没有风扇控制或没有出口仲裁的固件。其余第三方组件（Nikki-RS / OpenClash / MosDNS / HomeProxy）
同样是克隆，但失败只告警。AdGuardHome 走官方 feeds，不需要克隆。

例：用 mt5700m 面板 + 打开 Nikki-RS：

```sh
ENABLE_WWAND=false ENABLE_MT5700M=true ENABLE_NIKKI=true THREADS=8 ./scripts/local-build.sh
```

配置覆盖测试（每个开关组合都要能生成合法 `.config`，不编译固件）：

```sh
./scripts/coverage-test.sh quick
./scripts/coverage-test.sh full
```

产物在 `artifacts/`：

| 文件 | 说明 |
| --- | --- |
| `openwrt-mediatek-filogic-hiveton_h5000m-squashfs-sysupgrade.bin` | **刷机镜像** |
| `openwrt-mediatek-filogic-hiveton_h5000m-initramfs-kernel.bin` | initramfs 恢复镜像 |
| `*-targz-rootfs.tar.gz` / `*-rootfs.tar.gz` | rootfs 压缩包（本配置 `CONFIG_TARGET_ROOTFS_TARGZ=y`） |
| `*.manifest` | 镜像内实际安装的包清单（约 274 个） |
| `BUILD-INFO.txt` | 本次上游 revision、kernel 版本与 **kernel ABI**，以及全部功能开关（`enable_fancontrol`…`enable_dockerman`，2026-10-24 起补上 `enable_nikki`/`enable_openclash`/`enable_mosdns`/`enable_homeproxy`/`enable_adguardhome`/`enable_ebpf_proxy_kernel` —— 在此之前从产物里看不出这个镜像带的是哪套代理前端） |
| `profiles.json` | 上游生成的版本/内核元数据（ABI 的权威来源） |
| `sha256sums` | 校验和 |
| `enabled-packages.txt` | 进入最终 `.config` 的符号清单（约 297 个），见下方说明 |
| `packages/` | 本 target 专有的 `.apk` —— **kmod 都在这里**（含 `kmod-mt7996e`） |
| `apk-repo/` | **与本镜像 ABI 匹配的 apk 仓库**，保留 OpenWrt 原生 `<arch>/<feed>/` 布局（含 `packages.adb` 与 `index.json`），可直接给 apk 用 |

两者不要混淆：**kmod 是 target 专有的**，落在 `packages/`；`apk-repo/` 装的是架构级
feed（base/luci/packages/routing/telephony/video/wwand），没有 kmod。

`apk-repo/` 是刻意收集的：官方 snapshot 仓库的 `vermagic` 与本镜像不同，从那里装的
kmod 会因 ABI 不匹配被拒绝；同一轮构建产出的仓库才是配套的。

### 关于镜像大小

本机实测：sysupgrade **18.3 MB**，而官方 snapshot 同型号是
**11.0 MB** —— 我们比官方**大 66%**，不是小。差别来自本工程在官方最小镜像之上加了
LuCI 全套、中文语言包、argon 主题、三个
板级组件、wwand、AdBlock、UPnP 以及一批诊断工具（htop / nano / ttyd / iperf3 / tmux /
usbutils / pciutils）。

rootfs 解压后 36.5 MB（argon 主题只增加了约 0.5 MB），构成如下：

| 目录 | 占用 |
| --- | --- |
| `usr/lib` | 11.6 MB |
| `lib/modules` | 4.7 MB |
| `usr/bin` | 4.0 MB |
| `usr/share` | 3.6 MB |
| `usr/sbin` | 3.3 MB |
| `lib/firmware`（MT7992 无线固件等） | 2.3 MB |

kmod 并没有缺失：`.config` 里启用的 **94 个 kmod 与镜像内实装的 94 个双向差集为空**。
设备关键的 17 个（`kmod-mt7996e`、`kmod-mt7992-23-firmware`、`kmod-cfg80211`、
`kmod-mac80211`、`kmod-hwmon-pwmfan`、`kmod-usb-net-cdc-ncm/mbim/qmi-wwan`、`kmod-rmnet`、
`kmod-usb3` 等）全部在内。

> 注意不要拿 `enabled-packages.txt` 和 `.manifest` 直接相减。前者是 **`.config` 符号**，
> 后者是**实际包名**：ABI 版本化的库在两边名字不同（`libubox` ↔ `libubox20260721`、
> `libgcc` ↔ `libgcc1`、`jansson` ↔ `jansson4`），而且前者还含 `MAC80211_DEBUGFS`、
> `TAR_GZIP`、`trusted-firmware-a-*` 这类**构建期开关，根本不是包**。判断"镜像里有什么"
> 请只以 `.manifest` 为准。

---

---

## 六、云编译

`.github/workflows/build.yml`：

* **定时**：每周一 04:00 UTC（北京 12:00）自动构建并上传 artifact。
* **手动**：`workflow_dispatch`，所有 `ENABLE_*` 与 `publish_release`、`pinned`、
  `runner_type`（github-hosted / self-hosted）都是输入项。
* **tag**：推送 `openwrt-*` 或 `v*` 触发并发布 Release。

`check` job 在主机构建之前做四件便宜的事，避免跑到一半才发现问题：

1. `check-deps.sh` 主机依赖检查；
2. 所有 `scripts/*.sh` 语法检查，外加 `shellcheck -S error`（只拦真实缺陷，不管风格）；
3. 拉一次上游 `filogic.mk` 确认 `Device/hiveton_h5000m` 仍然存在，
   并对 `patches/*.patch` 做 `git apply --check`；
4. 通过 GitHub API 确认三个板级插件仓库与 ddimension feed 仍然存在 ——
   它们是在构建时才克隆的，被改名或删除不该等到编译中途才暴露。

`coverage` job 与固件编译**并行**跑配置覆盖，配置回归不会卡住发版。

### action 版本与 Node 运行时

action 主版本是**刻意固定**的，不要往下调：

| action | 版本 | 运行时 |
| --- | --- | --- |
| `actions/checkout` | `v7` | node24 |
| `actions/upload-artifact` | `v7` | node24 |
| `actions/cache` | `v6` | node24 |
| `jlumbroso/free-disk-space` | `v1.3.1`（原来跟 `main`） | — |

原先用的是 `checkout@v4` / `upload-artifact@v4` / `cache@v4`，它们声明的是 **node20**，
而 node20 已被 GitHub 弃用。当时靠 workflow 顶层的
`FORCE_JAVASCRIPT_ACTIONS_TO_NODE24: true` 压过去 —— 那是个过渡期的逃生舱，会把只为
node20 测试过的 action 硬塞到 node24 上跑。**升级主版本才是正解，该环境变量已删除，
不要加回来。**

---

---

## 七、实机测试反馈与修复

固件刷入真机后确认可以正常进系统，同时暴露出四个问题。逐条记录现象、查证过程和结论，
把"已修复"和"仅定位到候选原因"分开写清楚。

### 1. 主题没有更新 —— 已修复

参考工程配置了 `luci-theme-argon` + `luci-app-argon-config`，本工程此前完全没处理，
刷出来是主线的默认 `luci-theme-bootstrap`。

两个包都**不在任何主线 feed** 里（`luci-theme-bootstrap` / `footstrap` / `material` /
`openwrt` / `openwrt-2020` 是可选的，argon 不是），所以和板级插件一样从上游仓库克隆：

| 包 | 仓库 | 版本 |
| --- | --- | --- |
| `luci-theme-argon` | `jerrykuku/luci-theme-argon` @ `master` | 2.4.7 |
| `luci-app-argon-config` | `jerrykuku/luci-app-argon-config` @ `master` | 1.0 |

**装上就会生效**，不需要额外写 uci-defaults：主题包自带
`/etc/uci-defaults/30_luci-theme-argon`，它把 `luci.main.mediaurlbase` 指到
`/luci-static/argon`。开关是 `ENABLE_THEME_ARGON`（默认 `true`）。

主题包依赖里有 `+USE_APK:wget-any`，而主线包索引里只有 `wget-ssl` / `wget-nossl`，
看起来像会失败；实测 `--config-only` 全程**没有任何 `wget-any` 警告**，两个符号都正常
进入 `.config`，19 个必需包校验通过。这个依赖由 `wget` 的 `PROVIDES` 解析掉了。

### 2. 无线无法开启 —— 已定位到上游未修复的 mt76 缺陷，已内置修复

先把"不是本工程造成的"证清楚：

| 检查 | 结果 |
| --- | --- |
| 驱动支持 MT7992 | 是，`MT7992_DEVICE_ID` 就在 `mt7996/mac.c` 的 PCI ID 表里 |
| 固件是否齐全 | 齐，`mt7992_{wm,wa,rom_patch,eeprom,dsp}_23.bin` 6 个 + `mt7996e.ko` |
| 无线包集 | 与官方 snapshot **完全一致**（官方 profile 用的也是 `wpad-basic-mbedtls`） |
| DTS 是否被迁移改动 | 否，与 `immortalwrt/immortalwrt` master **逐字节相同** |
| pin 之后上游是否修过该 DTS | 否，`git log` 显示该文件只有添加它的那一条 commit |
| EEPROM nvmem 布局 | `eeprom@0 reg = <0x0 0x1e00>`，与 `gl-be10000`/`gl-mt3600be`/`routerich-be7200`/`tenda-be12-pro` 完全一致；`0x1e00 = 7680 = MT7996_EEPROM_SIZE`，是驱动期望值 |
| wpad 是否缺 11be | 不缺，镜像里的 wpad 二进制含 `ieee80211be` / `eht_bw320_offset` |

所以这不是迁移缺陷，而是主线 H5000M 支持本身的问题。

#### 根因：mt76 的 TXWI 缺陷（已内置修复）

`openwrt/mt76` 的 issue [#1043](https://github.com/openwrt/mt76/issues/1043)
（"NAT performance degradation on WiFi IPv4 download with MT7987A+MT7991A
platform"，至今 **open**）里，**把 H5000M 加进 OpenWrt 的那位开发者 fildunsky**
在 2026-07-02 写道：

> This patch for `mt76` **also fixed my Hiveton H5000M**.

2026-08 他又确认 2.4G "started to work fine after patching mt76 #1043"；
另一位开发者 akorshun 在 2026-08-23 同样确认 "also fixes hiveton h5000m wifi
issue"。同一 issue 里还有 H5000M 用户报告 "working but dmesg shows some panic
message on WiFi driver"。

缺陷本体是 `mt7996/mac.c` 里两处条件判断——主机在 802.3 帧上把 TXWI 留空，
固件就会错误解析：

```c
	/* Transmit non qos data by 802.11 header and need to fill txd by host*/
	if (!is_8023 || pid >= MT_PACKET_ID_FIRST)
		mt7996_mac_write_txwi(dev, txwi_ptr, tx_info->skb, wcid, key,
				      pid, qid, 0, link_id);
```

本工程已把修复作为**默认补丁**内置：`patches/0002-h5000m-mt76-txwi-fix.patch`，
它落到 `package/kernel/mt76/patches/100-mt7996-always-fill-txwi.patch`
（OpenWrt 的 `PATCH_DIR` 机制，`include/quilt.mk:37`）。

补丁的手法在 2026-12-09 改过一次，原因值得记：**它只插入一行 `host_txd = true;`**
（在 `pid = mt76_tx_status_skb_add()` 之后、第一个 `if (host_txd)` 之前），
而不是像 2026-10-30 那版去删掉 `host_txd` 的计算、把两处调用改成无条件。

两者语义等价 —— `host_txd` 同时门控 `mt7996_mac_write_txwi()` 与
`MT_CT_INFO_APPLY_TXD`，强制为真即两处都无条件执行。区别在于**补丁的寿命**：
被删的那几行（声明、`host_txd = …`、带 `fixed_link` 参数的调用）全在上游
正在持续重写的 `mt7996_tx_prepare_skb()` 里，2026-10-30 到 2026-12-09 之间
它们就又变了一次；而插入点所在的那 6 行在所有已发布的 mt76 里一字不差。
于是同一个补丁对 `0936617`（pin 构建用）与 `e64dbfa6`（当时的上游 main）
两个版本都 `git apply --check` 通过 —— 这正是治“每次 mt76 一动就要重做补丁”的药。

三点已验证：

* 我们构建用的 mt76（`2026.09.01~be5ce791`）里 bug 代码**一字不差**存在
* 补丁在该 revision 上 `patch -p1` **干净应用**（无 offset、无 fuzz）
* `openwrt/mt76` master **至今仍带这段 bug 代码**（`mt7996/mac.c:1136` 与 `:1188`），
  即修复没有上游化，只能自己带

#### 另外两件与真机状态有关的事

**(a) factory 分区内容 —— 让它是空的。** 上游合并 commit `6487cc9a1f` 的正文
自己写明：

> Factory `mmcblk0p2` partition is empty... Flashing this eeprom before flashing
> OpenWrt will make OpenWrt read eeprom ... **But it will have wifi issues for
> now. It's better to use OpenWrt fallback eeprom for now.**

作者贴出的**正常工作**日志里就有 `eeprom load fail, use default bin` ——
在这一块板子上**这是正常的**，不是故障。驱动回退链是：nvmem 读到全 0 →
`mt7996_check_eeprom()` 拒绝 → 转 efuse → 再失败才用
`/lib/firmware/mediatek/mt7996/mt7992_eeprom_23.bin`（或 FEM 为 INT 时的
`_23_2i5i.bin`）——**两个文件镜像里都有**，所以空分区本身不会导致起不来。
反过来，刷了 vendor 的 `MT7991_MT7976_EEPROM_BE5040_iPAiLNA.bin` 才会有问题。

所以：**不要刷任何 vendor eeprom**。若曾被刷过，清空即可：

```sh
dd if=/dev/mmcblk0p2 bs=4 count=1 2>/dev/null | od -A n -t x1   # 先看
dd if=/dev/zero of=/dev/mmcblk0p2 bs=1 count=7680 conv=fsync
sync
```

**(b) 若 dmesg 里完全没有固件版本行，则是 MT7992 variant 不匹配。**
`mt7996_variant_type_init()`（`init.c:1208`）按 `MT_PAD_GPIO` strap 决定
`VAR_TYPE_23/44/24`。24 型会请求 `mt7992_*_24.bin`，而这类文件在 mt76
`be5ce791` 的 firmware 目录里**不存在**，OpenWrt 也没有任何包提供。
此项为**基于源码的推断，无第二方证据**，且 strap 由硬件决定，无法从源码判定。

#### 真机诊断顺序

```sh
dmesg | grep -E "mt7996e|mt76"        # ① 有没有 WM/DSP/WA Firmware Version 行
dmesg | grep -i eeprom                # ② "use default bin" 是正常的
lspci -nn                             # ③ 能不能看到 MediaTek 无线设备
iw dev ; ls /sys/class/ieee80211/     # ④ radio 有没有被创建
logread | grep -i hostapd             # ⑤ hostapd 拒绝原因
```

判读：①无固件版本行 → (b)；③看不到设备 → PCIe 枚举问题；④有 phy 无 wlan →
mt76 绑定问题；⑤ 才是配置/加密选项问题。

> 有一类说法**不适用于本固件**：参考工程文档里"无线客户端侧的网络加速把本地流量
> 误卸载导致无线异常"出自 **ImmortalWrt + MTK HNAT** 的语境，而主线**没有 HNAT**
> （见下一节），所以那句话描述的是另一套软件栈的现象。

### 3. 无线网络加速 —— 根因明确：主线这个 SoC 上做不了

参考工程里的 `luci-app-turboacc-mtk` 是 **MTK 私有分支**的面板，它开关的是
`/sys/kernel/debug/hnat/` 下的 HNAT。主线**没有 `mtk_hnat` 驱动**——整个
`target/linux/mediatek` 树里搜不到，所有 feed 里也没有 `luci-app-turboacc` /
`turboacc-mtk`。面板即使硬塞进去也只是个写不存在 sysfs 的死 UI，所以本工程不带它。

参考工程配置里的 `# CONFIG_PACKAGE_kmod-mtk_wed is not set` 同样要说明：那是
**MTK 私有 SDK 的符号**，在 mainline 上既不存在、也不生效。主线对应的开关是
`CONFIG_NET_MEDIATEK_SOC_WED`，它是 `def_bool NET_MEDIATEK_SOC != n`，即随
以太网驱动自动 `=y`，不需要也不应该手动设置。

那主线自己的硬件加速 **WED**（Wireless Ethernet Dispatch）呢？分两层看：

* **以太网侧**有：`mt7987.dtsi` 定义了 `wed0: wed@15010000`，以太网节点引用
  `mediatek,wed = <&wed0>`。
* **PCIe 侧没有**：`mt7987.dtsi` **没有 `wed_pcie` 节点**，也没有
  `mediatek,wed-pcie` phandle。对比 MT7986 的 `mt7986a.dtsi`：那里有
  `wed_pcie: wed-pcie@10003000` 和 `mediatek,wed-pcie = <&wed_pcie>`。
  而 WED 要卸载**无线**流量必须走 PCIe 那条通路。

所以 **MT7987 在设备树层面就无法做 PCIe-WED**，这不是配置能补的。

WED 也不是无线起不来的原因：mt7996e **不依赖** WED——`mmio.c:17`
`static bool wed_enable;`（无初值 → false），`:490` `if (!wed_enable) return 0;`；
即便打开，`:621` `mtk_wed_device_attach()` 失败也只是返回 0 降级，所有 WED 使用点
都被 `mtk_wed_device_active()` 包住。

**结论**：本固件上可用的"网络加速"只有 nftables flowtable 的**软件 offload**，
它的 UI 已经在随固件安装的 `luci-app-firewall` 里（网络 → 防火墙 → 常规设置 →
软件流量分载），默认关闭。

> 网上流传的 `options mt7996e wed_enable=1` 写进 `/etc/modules.conf` 是合法参数
> （不会导致模块加载失败），但在 H5000M 上因为没有 PCIe-WED 通路，**不会有实际
> 效果**。

### 4. IPv6 不太对 —— 本工程的真实 bug，已修复

这个是自己写错了。`h5000m-wwan-provision` 原先额外创建了一个伴生接口：

```
config interface 'MT5700Mv6'    proto dhcpv6, device '@MT5700M', extendprefix 1
```

wwand 自己的文档 `docs/reference.md`（"RNDIS IPv6 — the dhcpv6 subinterface"一节）
把它否掉了，而且是连着三条：

* `<parent>_6` 形式的 dhcpv6 子接口属于 **rndis_host** 数据面；MT5700M 是 **cdc_ncm**。
* `extendprefix '1'` **只能用于 `pdp_type 'ipv6'`**；本工程配的是 `ipv4v6` 双栈。
* 原文："the `proto wwand` path needs no equivalent — the shim already shares its own /64"。

最隐蔽的是第四条：文档说明**用户自己定义的** `option device '@<parent>'` + `proto dhcpv6`
的 section 会让 wwand "writes nothing"——即 wwand 认为 IPv6 已由用户接管。所以我那段代码
不只是多余，它还**把 IPv6 从 wwand 手里拿走了**。

修复：删掉整个 `MT5700Mv6`，只保留单个双栈 wwand 接口，IPv6 交给 `proto wwand` 的 shim。
`IFACE6` 变量、Makefile 描述和 provisioner 头注释里的相关说法一并清理。

### 5. 烧录重启后无线默认关闭 —— 已修复

OpenWrt 出厂把所有 radio 设为 `disabled`，要登录并选国家才启用。在一台 5G CPE 上，
这个默认行为会被理解成"无线坏了"。

新增 `/usr/sbin/h5000m-firstboot`，写入两个入口、共用同一份实现：

| 入口 | 时机 |
| --- | --- |
| `/etc/uci-defaults/92-h5000m-defaults` | 首次启动 |
| `/etc/hotplug.d/ieee80211/20-h5000m-defaults` | 无线 PHY 出现时 |

**为什么是两个入口**：`/etc/config/wireless` **不在镜像里**，它由 `/sbin/wifi config`
生成，而触发它的是镜像自带的 `/etc/hotplug.d/ieee80211/10-wifi-detect`。只写
uci-defaults 有可能在任何 radio 段存在之前就运行、什么都没配上。把 hotplug 脚本编到
`20`（在 `10-wifi-detect` 之后）才能保证顺序。

应用一次后写两个独立标记 `/etc/h5000m-wifi-applied` 与 `/etc/h5000m-offload-applied`，并由
`lib/upgrade/keep.d/h5000m-defaults` 让 sysupgrade 保留它们，所以后续刷机
**不会重置用户改过的设置**。两个标记是分开的：`/etc/config/wireless` 在镜像里**存在但为空**，
写一个"看到该文件就记完成"的标记会让首启那次空跑把标记烧掉，之后补上 radio 的 ieee80211
hotplug 永远跳过。判断条件也很保守：只要任一 AP 的 SSID 既不是上游默认值、也不是**构建时
写进镜像的那个** `H5000M_WIFI_SSID`，就完全不碰。

**为什么两个入口都不调 `wifi reload`**：uci-defaults 那条跑在 S10boot，而 wpad 到
S19wpad 才启动，`uci commit` 写下的配置就是 wpad 启动时读到的内容，reload 无从谈起；
hotplug 那条更危险——它本身就在 wifi 启动路径里（`10-wifi-detect` 生成
`/etc/config/wireless` 时 wpad 正在起），`wifi reload` 会重启 wpad、重放同一个 `add`
事件，形成自我循环。所以生效靠的是"时机对"，不是靠 reload。

hotplug 那条跑完会补一句 `ubus -S call network.wireless retry`：它**不是** reload，只让
netifd 对尚未起来的设备重跑一次 setup，也正是上游 `10-wifi-detect` 自己用的手段。理由很实在：
`10-wifi-detect` 在本脚本之前已经 retry 过一次，那时 `/etc/config/wireless` 还是上游默认值，
hostapd 可能就是拿着那份配置起来的；只 commit 不 retry 的话，首启结束时不发 beacon，要等
手动 reload 或下次重启。netifd 尚未启动（uci-defaults 路径）时该调用失败并被忽略。

默认值（构建时可覆盖，见下表）：

```
SSID       openwrt
密码       无                ← 默认开放网络，请自行加密
国家/加密  CN / none
信道       2.4G=1  5G=149
htmode     2.4G=EHT40  5G=EHT80
```

**为什么信道要写死**：上游 `wifi-detect.uc` 把 `nl80211` 报的第一个未禁用频率当作
`default_channel` 写给 uci，而 mt7996 的 5 GHz 第一个频率是 **36**。`wireless-regdb`
里 `country CN: DFS-FCC` 的规则是 `(5150 - 5350 @ 80), (20), DFS, AUTO-BW` 与
`(5725 - 5850 @ 80), (33)` —— 也就是 **36–64 在 DFS 带内、149–165 不在**。5 GHz 又会
被 `hostapd.sh` 无条件加上 `ieee80211h=1`，于是 hostapd 判定需要 DFS，先跑
`hostapd_dfs_start_cac()` 的 **60 秒 CAC**，这段时间**一个 beacon 都不发**，表现为
「每次开机 WiFi 都要等很久才出来」。把信道钉在 1 与 149 就没有 CAC 了。

宽度是被信道决定的：160 MHz 只存在于 36–64（全 DFS）与 100–128（也是 DFS），
雷达-free 的信道放不下 160，所以 5 GHz 的 htmode 默认是 **EHT80**（149–161 恰好一个
80 MHz 块）。原先是 EHT160 —— 既是慢因，也是个自相矛盾的配置。需要更宽就在构建时覆盖
`H5000M_WIFI_CHANNEL_5G` / `H5000M_WIFI_HTMODE_5G`。

**默认是开放网络**：`encryption=none` 且不写 `key`。这样一台刚刷好的设备无需任何凭据即可
连上，凭据不会被印在某个没人看的地方。首启脚本在无密码时**删除** `key` 选项而不是写入
空值，并且**不设置** `ieee80211w` —— 在未加密接口上要求 PMF 会让 hostapd 拒绝整份 AP
配置。构建日志会明确写出 `OPEN NETWORK`。

加密模式与密码是**一起**决定的，不是先无条件写 `encryption` 再决定要不要 key：
`H5000M_WIFI_ENCRYPTION=psk2` 配空 `H5000M_WIFI_KEY` 是构建允许的组合（两个变量的兜底值都
不校验），而 hostapd 对"没有 key 的 PSK"不是降级成开放网络，而是**整份 AP 配置拒绝**——
没有 SSID、只有日志噪声。所以这种情况按开放网络处理，并在日志里写明「请求了 psk2 但没有
密码，改为开放网络」。

另外**不写** `bss_transition` —— 官方紧凑版 wpad 不认识该 hostapd 选项，会导致
**整个 AP 配置被拒绝**。

**写完之后要读回来验证**：`uci -q commit` 的退出码被丢弃时，只读 overlay（或写满的
文件系统）会让写入失败而函数照样返回成功，标记随即被烧掉，这台设备就再也拿不到它被刷机时
想要的默认值。所以两个配置函数在 commit 之后都读回一个代表性值（`ssid`、
`flow_offloading*`），不一致就记日志并返回非 0，让 `main()` 不写标记、下一次事件重试；
`touch` 与 `chmod` 标记也改成 `touch ... && chmod ...`，只读 `/etc` 上不再往启动日志里
扔 chmod 的错误。

### 6. 硬件加速不能用 —— 根因是控制面不同，已启用主线那条

这里要说清楚一件事：**你要的 TurboACC 面板在主线上一行代码都没有**。

| 检查 | 结果 |
| --- | --- |
| 主线是否有 `mtk_hnat` | 否 |
| 主线是否有 `luci-app-turboacc` / `turboacc-mtk` | 否 |
| 主线是否有 `shortcut-fe` / `fast-classifier` | 否 |

TurboACC 面板开关的是 `/sys/kernel/debug/hnat/` 下的 **厂商 out-of-tree HNAT 驱动**，
主线没有这个驱动，所以那个面板即使硬塞进来也是个写不存在 sysfs 的死 UI。

**但同一块硬件在主线上是有的，只是换了个控制面。** 主线把 HNAT 的能力吸收进了
`mtk_ppe_offload.c`，通过**标准 netfilter flowtable 卸载 API**（`flow_cls_offload`）
暴露，也就是 fw4 的 `flow_offloading_hw`。MT7987 的接线是完整的：

* `mtk_eth_soc.c` 的 `mt7987_data` 声明 `.offload_version = 2`、`.ppe_num = 2`
* `mtk_ppe_init()` 对两个 PPE 都被调用（`mtk_eth_soc.c:5816`）
* `nf_flow_table.ko`、`nf_flow_table_inet.ko`、`nft_flow_offload.ko` 都在镜像里
* 内核 `CONFIG_NFT_FLOW_OFFLOAD=m`、`CONFIG_NF_FLOW_TABLE=m`

**所以它只是没打开**：fw4 把 `flow_offloading` 与 `flow_offloading_hw` 都默认成 `"0"`，
而 stock 的 `/etc/config/firewall` 两个都不写。首启脚本现在把两者都设为 `1`，
并且它们在 LuCI（网络 → 防火墙 → 常规设置）里**依旧可见可改**。

> 也就是说：**同一块 PPE，"硬件加速"在主线上叫 `flow_offloading_hw`，不叫 TurboACC。**

### 7. 代理软件包的源与 kmod 依赖 —— 已修复

两个独立问题：

**(a) 固件里没有任何指向本工程的源。** `distfeeds.list` 全部指向
`downloads.openwrt.org`，而**官方 kmod 与本镜像的 vermagic 不同**，从那里装任何带 kmod
依赖的包都会被拒；同时没有任何一条指向我们自己产出的仓库。

现在 `collect_artifacts` 会装配一个**扁平单索引仓库**，同时收录两处产物：

```
bin/packages/<arch>/<feed>/            架构级包
bin/targets/<board>/<subtarget>/packages/   全部 kmod   ← 别的仓库给不了
```

做成扁平而非 OpenWrt 的 `<arch>/<feed>/` 树，是因为固件必须在**任何东西被编译之前**
（`install_local_packages` 阶段）就知道源地址，那时无法判断哪些 feed 目录最终非空。
单索引只需要一条 URL，从根上消掉了这个顺序问题和空 feed 问题。

**(b) 代理的 kmod 依赖没有完整进入仓库。** 代理栈的 kmod 依赖——
`kmod-tun`、`kmod-nft-tproxy`、`kmod-inet-diag`——**已经编译出来了**，但此前它们只是
散落在 `artifacts/packages/` 里，**没有索引**，所以不是可安装的仓库。现在它们和架构级
包一起进了同一个带索引的仓库。

固件侧：`H5000M_APK_REPO_URL` 会被烘焙成
`/etc/apk/repositories.d/50-h5000m.list`（OpenWrt 为此保留的文件，且 sysupgrade 会保留）。
CI 会自动按运行它的仓库推导地址，并有独立 job 把仓库发布到 Pages。

| 构建变量 | 默认 | 说明 |
| --- | --- | --- |
| `H5000M_APK_REPO_URL` | 空 | 仓库基址；**留空则固件不带额外源**（指向不存在的托管会让 `apk update` 报错） |
| `H5000M_WIFI_SSID` / `_KEY` / `_COUNTRY` / `_ENCRYPTION` | `openwrt` / 空 / `CN` / `none` | 首启无线默认值；默认无密码 |
| `H5000M_FLOW_OFFLOAD` / `_HW` | `1` / `1` | 软件 / PPE 硬件卸载 |

### 8. 调制解调器重复 —— 已修复（只剩一个 wwand）

镜像里只有**一个拨号器**（`wwand` + 它的 3 个后端），没有 `luci-app-mt5700m`、
`comgt`、`ModemManager`、`uqmi`/`umbim`。但存在一条真实的重复路径：

`wwand` 的**零配置 autosetup** 在"完全没有 wwand 配置"时会自建
`config wwand_modem 'wwmodem_auto'` + `config interface 'wwan0'`
（`docs/reference.md`：*"Autosetup never runs when any wwand config exists"*）。
而本工程的 provisioner 建的是 `network.m0` + `network.MT5700M`，**原来的守卫只查
`MT5700M`，检测不到 autosetup 建的那一套**。

启动顺序让这个竞态真实存在：`S10boot`（跑 uci-defaults，provisioner 首次执行）→
`S19wwand`。如果首次执行时 MT5700M 还没枚举完，provisioner 会提前退出；
随后 wwand autosetup 建好配置；等 USB 热插拔再次调用 provisioner 时，它会在
autosetup 的配置**之上**再加一套 —— 一个模组两个拨号接口。

修复两处：

* 守卫改为"**只要存在任何 wwand 配置就不动手**"，匹配 `wwand_modem` 段或任何
  `proto 'wwand'` 接口，因此 autosetup 的命名也能识别
* 成功建立自己的配置**之后**，写
  `config wwand_globals 'globals'` + `option autosetup '0'`，让 wwand 不会再补第二套

"之后才关"是刻意的：如果 provisioner 因为换了 USB ID 不同的模组而无法配置，
autosetup 仍是开启的，机器能自己起来。

### 9. 代理软件的 kmod 依赖 —— 已补齐

代理插件（PassWall / PassWall2 / SSR-Plus / HomeProxy / OpenClash / Nikki-RS / Momo /
FullCombo Shark! / luci-xray / NeKoBox / Daed / HiJpass / v2rayA）重定向流量依赖的是
同一批内核设施：nftables 的 tproxy/socket、对应的 iptables 老接口、用户态隧道用的
tun 与 inet-diag，以及 NAT helper 与流量控制模块。Nikki-RS 与 Daed 还额外使用
TC eBPF（`kmod-sched-core` 的 clsact + `kmod-sched-bpf` 的 cls_bpf/act_bpf）。

盘点后发现**基础集已经齐备**（`kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-nft-nat`、
`kmod-nf-tproxy`、`kmod-nf-socket`、`kmod-nf-nat`、`kmod-nf-conntrack`、`kmod-tun`、
`kmod-inet-diag`、`kmod-nf-nathelper-extra`、`kmod-veth`、`kmod-dummy`、
`kmod-br-netfilter` 等），缺的是这 6 个，已补为 `=m` 进入仓库：

```
kmod-netlink-diag  kmod-nf-nathelper  kmod-macvlan
kmod-sched-core    kmod-ifb           kmod-tcp-bbr
```

> **只补"完全没构建"的模块，这是有意的。** 对已经是 `=y` 的模块写 `=m` 不是空操作：
> 它可能把已安装的模块降级成"仅仓库"，从而**从镜像里移除**，把防火墙弄坏。所以
> 基础系统已经需要的那批（`kmod-nft-*`、`kmod-nf-conntrack`、`kmod-nf-nat`、
> `kmod-ipt-*` …）**刻意不列入** —— 它们本来就在镜像里，比"可安装"更好。
>
> `kmod-xdp-sockets-diag` **刻意不加**：它依赖 `KERNEL_XDP_SOCKETS`，而本内核没有开启
> 该选项，符号会被 defconfig 丢掉；代理栈里没有任何东西需要它（那是 `ss` 工具的可选
> 视图），为它打开内核选项会变更 ABI、触发全量重编却不带来收益。

`kmod-tcp-bbr` 顺带把 BBR 拥塞控制也带进了仓库——这在主线上是**真实可用**的加速手段
之一（见 [七.6](#6-硬件加速不能用--根因是控制面不同已启用主线那条)）。

#### 代理前端：本体 + LuCI + 中文翻译，三者缺一不可

只编本体是不够的。`apk add luci-app-passwall` 之后界面没有中文，正是因为**上游把中文
翻译做成独立的包**（`luci-i18n-passwall-zh-cn`），而没有任何东西会自动把它拉进来。
所以下面每个代理都按**三件套**编入仓库：

| 代理 | 本体 / LuCI / 中文包 | 上游仓库 |
| --- | --- | --- |
| PassWall | `luci-app-passwall` + `luci-i18n-passwall-zh-cn` | `Openwrt-Passwall/openwrt-passwall` @ `main` |
| PassWall2 | `luci-app-passwall2` + `luci-i18n-passwall2-zh-cn` | `Openwrt-Passwall/openwrt-passwall2` @ `main` |
| Nikki-RS | `clash-rs` + `nikki-rs` + `luci-app-nikki-rs` + `luci-i18n-nikki-rs-zh-cn` | `CHKayanami/OpenWrt-nikki-rs` @ `main`（Rust clash-rs 内核 + eBPF） |
| Momo | `momo` + `luci-app-momo` + `luci-i18n-momo-zh-cn` | `nikkinikki-org/OpenWrt-momo` @ `main` |
| fcshark | `mihomo` + `luci-app-fchomo` + `luci-i18n-fchomo-zh-cn` | `fcshark-org/openwrt-fchomo` @ `master` |
| NeKoBox | `luci-app-nekobox`（无中文 po） | `Thaolga/openwrt-nekobox` @ `main` |
| luci-xray | `luci-app-xray` + `-geodata` + `-status`（无中文 po） | `yichya/luci-app-xray` @ `master` |
| Daed | `daed` + `luci-app-daed` + `luci-i18n-daed-zh-cn` | `QiuSimons/luci-app-daed` @ `kix` |
| HiJpass | `luci-app-hijpass` + `luci-i18n-hijpass-zh-cn` | `WROIATE/luci-app-hijpass` @ `main` |
| v2rayA | `v2raya` + `luci-app-v2raya` | **主线 feeds，无需克隆** |
| PassWall 核心群 | `chinadns-ng` `dns2socks` `geoview` `hysteria` `ipt2socks` `naiveproxy` `shadow-tls` `tcping` `v2ray-plugin` `xray-plugin` `shadowsocks-rust-*` `shadowsocksr-libev-*` `simple-obfs-*` | `Openwrt-Passwall/openwrt-passwall-packages` @ `main`（**已裁剪**） |

> **包名取自构建系统自己的 `tmp/.packageinfo`，不是 grep Makefile 猜的。** 这些是 LuCI
> 应用，包名等于目录名，`define Package/` 一个都找不到；猜错的名字会被 `defconfig`
> **一声不响地丢掉**。

**同名冲突用裁剪解决，而不是容忍。** `openwrt-passwall-packages` 自带 `xray-core`、
`sing-box`、`microsocks`；`openwrt-nekobox` 自带 `sing-box` 和 `mihomo`；`fcshark` 也定义
`mihomo`。整仓克隆会让同一个包名出现多个定义——而本工程的树目前 **12757 个包零同名
冲突**，这个性质值得保住。做法是签出后删掉重复目录，让每个名字只剩一个定义，前端从
feeds 解析其余依赖。

**审计覆盖的软件包**：PassWall、PassWall2、SSR-Plus、HomeProxy（`immortalwrt` 与
`VIKINGYFY` 两个变体）、OpenClash、Nikki-RS、Momo、FullCombo Shark!（fchomo）、
luci-xray（`yichya` 与 `ttimasdf`）、NeKoBox、Daed（`QiuSimons` 与 `kenzok8`）、
HiJpass、v2rayA。逐包的 Makefile 路径、行号与审计 commit 见
[`proxy-kmod-audit.md`](proxy-kmod-audit.md)。

**审计顺带查出的、与 kmod 无关但会绊住你的事**：

* **流传的仓库地址大多已失效。** `xiaorouji/openwrt-passwall` 与
  `xiaorouji/openwrt-passwall2` 现在都是 **404**，已转移到
  `Openwrt-Passwall/` 组织；`v2rayA/openwrt` 是 **404**，实为
  `v2rayA/v2raya-openwrt`；**`QiuSimons/openwrt-xray` 根本不存在**
  （该用户下没有任何 xray 仓库）。照抄旧地址的脚本会静默抓不到东西。
* **PassWall / PassWall2 仓库里只有 LuCI 前端**，核心守护进程包在**独立的
  `openwrt-passwall-packages`** 仓库，三个都要加。
* **v2rayA 有两个来源、kmod 结论相反**：`v2rayA/v2raya-openwrt` 的包
  **不声明任何 kmod**（只在 README 里要求手动装 `kmod-nft-tproxy`），会让
  `apk add v2raya` 后 tproxy **静默失败**；`openwrt/packages` 官方 feed 版才有
  硬依赖。
* **代理的非 kmod 依赖大面积缺失。** 例如 `chinadns-ng`、`dns2socks`、`tcping`、
  `geoview`、`shadowsocks-rust-*`、`shadowsocksr-libev-*`、`naiveproxy`、
  `hysteria`、`shadow-tls` 等 14 个包不在本工程的任何 feed 里。
  **本次只解决了 kmod 部分**；要真正 `apk add` 装上这些代理，还需要为它们补第三方
  feed 或把它们一并编进仓库。
* **`xray-core` 会同名冲突**：`openwrt/packages` 与 `openwrt-passwall-packages`
  都提供 `xray-core`，只能留一个。
* **Daed 需要内核选项，不只是 kmod**：`CONFIG_KERNEL_XDP_SOCKETS`、
  `CONFIG_KERNEL_DEBUG_INFO_BTF`、`CONFIG_KERNEL_BPF_EVENTS/CGROUPS/CGROUP_BPF`、
  `CONFIG_BPF_TOOLCHAIN_HOST`。这些**不是包而是内核配置**，开启会变更内核 ABI 并
  触发全量重编，且 BTF 会明显增大镜像。**本次未开启**，因此 Daed 目前装不上；
  需要的话告诉我，我加一个独立开关。

#### Nikki-RS 与 Daed 的 eBPF 不是同一条路线

把代理前端从 `nikkinikki-org/OpenWrt-nikki`（mihomo）换成
`CHKayanami/OpenWrt-nikki-rs`（Rust `clash-rs`）之后，eBPF 支持也一并进来了，
但它需要的**内核选项与 Daed 并不相同**，不要照抄上一条：

| | Nikki-RS（clash-rs） | Daed |
| --- | --- | --- |
| eBPF 字节码 | 上游 release workflow 用 nightly + `bpf-linker` 编译，**嵌进预编译二进制**（`clash-ebpf-bpf`） | 运行时用 BTF/CO-RE 加载 |
| 需要 BTF | 内核侧需要（本工程**已开启** `CONFIG_DEBUG_INFO_BTF`；同时把 `DEBUG_INFO_REDUCED=n`，否则 BTF 会被默认值静默挡掉） | 需要 |
| 需要 XDP sockets | **不需要** | 需要 |
| TC 程序 | `CONFIG_NET_SCH_INGRESS` + `CONFIG_NET_CLS_ACT` + `CONFIG_NET_CLS_BPF` + `CONFIG_NET_ACT_BPF`，全部由 `kmod-sched-core` / `kmod-sched-bpf` 的 KCONFIG 带出 | 同左（也依赖 `kmod-sched-*`） |
| cgroup / host 分流 | `CONFIG_CGROUPS` + `CONFIG_CGROUP_BPF` | 同左 |

所以本工程只新增了两个内核符号，由 `ENABLE_EBPF_PROXY_KERNEL`（默认 true）控制：

```
CONFIG_KERNEL_CGROUPS=y
CONFIG_KERNEL_CGROUP_BPF=y
```

它们写在 `.config` 里，`include/kernel-defaults.mk` 会把 `CONFIG_KERNEL_` 前缀去掉后
转给内核构建；`verify_config()` 与发布前的 `Verify the proxy stack dependencies are in
the image` 都会检查它们真的进了 `.config` 与内核 `.config`。TC 那一半不写符号，
而是依靠已经 `=y` 的 `kmod-sched-core` / `kmod-sched-bpf`。

**还有一条不在内核选项里、但会让 eBPF 直接起不来：`kmod-veth` 必须在镜像里。**
实机上打开 Nikki-RS 的 eBPF 后报：

```
ERROR .../ebpf/runner.rs:52: failed to initialize eBPF inbound: IO error: Not supported (os error 95)
```

`os error 95` 是 `EOPNOTSUPP`。`clash-ebpf/src/manager.rs` 在加载任何 BPF 程序**之前**
先建 `dae0 <-> dae0peer` 链路对，`netlink.rs::add_link_pair()` 优先用 L2 `netkit`，
拿到 `EOPNOTSUPP` 就回退 `veth`：

```rust
match self.add_netkit_pair(name, peer) {
    Ok(()) => Ok(LinkPairKind::Netkit),
    Err(e) => { /* fallback */ self.add_veth_pair(name, peer)?; ... }
}
```

本内核 `CONFIG_NETKIT` 没开，所以只剩 veth 一条路；而本工程原来只把 `kmod-veth` 放在
仓库（`=m`），镜像里没有这个模块，`RTM_NEWLINK kind=veth` 便返回 `EOPNOTSUPP`，整个
eBPF inbound 在初始化阶段就退出。修法是把 `kmod-veth` 加进 `emit_service true` 的镜像
清单并纳入 `REQUIRED_PACKAGES`/发布检查；「网络加速」页的就绪判定与 `apply` 预加载也
一并覆盖 veth。

顺序上值得记一笔：`load_and_attach()` 的失败只 `warn!`，不会中断启动；真正 `init()`
返回错误的是它前面的链路对创建。所以“eBPF 报错但 TC/cgroup 都已就绪”这种组合，指向的
是 veth，而不是 BPF 本身。

`luci-app-h5000m-accel` 的「网络加速」页会读内核状态并报告 eBPF 是否就绪，
另有一个默认「不管理」的三态开关，避免保存加速页时覆盖 Nikki-RS 自己 eBPF 页面的设置。

**eBPF 是独立入站，不在 TCP/UDP 模式里选，也不需要装 `dae`。**
clash-rs 的 eBPF 入站在 LAN ingress / WAN egress 上挂 TC 程序，由内核钩子决定拦截还是
放行，替代 nftables/iptables 的转发规则。它的实现思路（见上游 `clash-rs` 与作者在
V2EX 的说明）是：劫持 DNS → 对域名预选路 → 直连的域名解析出的 IP 动态下发到 eBPF map
→ 这些目标的后续流量在内核层直接放行，也就是把 dae 的内核选路简化成「只做直连流量的
动态绕过」。因此：

* 上游 `ebpf.js` 的开关说明就是 *"When enabled, the Proxy Config will be ineffective."*；
  `nikki-rs.init` 里 `ebpf_enabled=1` 时直接 `return`，跳过 tproxy/redirect/tun 的检查与
  nftables/策略路由。**TCP/UDP 模式显示 TPROXY 只是残留值，不生效**，也没有「eBPF 模式」
  这个取值。eBPF 同时接管 TCP 与 UDP，透明代理端口用它自己的 `tproxy-port`（默认 12345）。
* **不需要先装 `dae` 补依赖。** 社区里"装 dae 会自动装依赖"的说法，是因为那些固件没有把
  TC BPF（`cls_bpf`/`act_bpf`）、cgroup BPF 与 veth 编进内核。本工程用
  `ENABLE_EBPF_PROXY_KERNEL` 写 `CONFIG_KERNEL_CGROUPS/CGROUP_BPF`，`kmod-sched-core` /
  `kmod-sched-bpf` 带出 TC 那半，`kmod-veth` 固定进镜像；`dae` 在这里可有可无。
* clash-rs 的 eBPF 字节码嵌在预编译二进制里、不走 CO-RE，也不用 AF_XDP，所以
  `CONFIG_KERNEL_BPF_EVENTS` / `CONFIG_XDP_SOCKETS` 没有为它打开。**BTF 则是打开的**：
  `CONFIG_KERNEL_DEBUG_INFO_BTF=y`（配合 `DEBUG_INFO=y`、`DEBUG_INFO_REDUCED=n`），
  因为内核需要携带 BTF 类型信息；代价是完整 DWARF + `pahole` 这一步会让 vmlinux 变大、
  内核编译变慢，属于本工程有意接受的权衡。
* **安全边界**：`bypass-dst-ips` 必须含路由器自己的内网网段（默认含 `192.168.0.0/16`），
  否则连管理页面都进不去；第一次调试**不要打开开机自启**（`boot_start`），确认策略无误后
  再开。eBPF 是内核钩子，错误策略不像 nftables reload 那样会随防火墙重启自动回滚。
  **IPv6 侧属于同一条边界，而上游默认没有覆盖它** —— 见下面「eBPF 模式下的 IPv6」。

预编译的 `clash-rs` 二进制自 v0.20.0-alpha 起，aarch64-musl 的 minimal 包就带
`ebpf` feature（release workflow 的 `features: minimal,jemallocator,ebpf`），
所以本工程不需要在固件构建里引入 Rust / LLVM / bpf-linker 工具链，只是下载并打包。

#### eBPF 模式下的 IPv6（已修：默认值 + 设备侧补齐）

eBPF 打开后 IPv6 会坏，而这个失败很难从页面看出来，因为**看起来管 IPv6 的开关全部失效了**：

* `ebpf_enabled=1` 时 `nikki-rs.init` 直接 `return`（见上），所以 TCP/UDP 页的
  `ipv4/ipv6_dns_hijack`、`ipv4/ipv6_proxy` 属于 nftables 路径，**此时一个都不生效**。
* 真正决定 IPv6 的是核心自己的 `mixin.ipv6` 与 `mixin.dns_ipv6`。出厂 `nikki-rs.conf`
  两者都是 `1`，但 `mixin.uc` 经 `uci_bool()` 读它们：键不存在时返回 `null`，该键
  **整个不出现在生成的 `config.yaml` 里**，于是由 clash-rs 自己的默认值决定 —— `ipv6`
  默认关闭。`migrate.sh` 从不补这两个键，所以**从旧配置升上来的设备**会静默落到
  「核心不处理 IPv6、内核钩子却把 IPv6 全抓走」这个组合上，表现为 **AAAA 解析返回空**。
  现场核对：`uci -q get nikki-rs.mixin.ipv6`（空 = 会踩这条）。
* 另一半是绕过清单。eBPF 只放行 `bypass-dst-ips` 里的目的地，而「目的地是路由器自己」的流量
  必须本地投递。上游默认 IPv4 给了 `192.168.0.0/16`，IPv6 只给了 `::1/128`（回环）、
  `fe80::/10`（链路本地）、`ff00::/8`（组播）——**本固件必然生成的 ULA 不在其中**
  （`base-files/files/bin/config_generate` 设 `ula_prefix 'auto'`，
  `etc/uci-defaults/12_network-generate-ula` 由此生成 `fdXX:XXXX:XXXX::/48`，
  odhcpd 以 ULA 宣告 DNS）。结果：局域网客户端到路由器 IPv6 地址的 DNS 查询被内核钩子抓走，
  同一查询走 IPv4 却被 `192.168.0.0/16` 放行 —— **IPv6 解析失败、IPv4 正常**。
  真实设备上报告为「开启 eBPF 后 IPv6 地址相关的解析出问题」。

修法分两半，都要求幂等、只增不删：

| 位置 | 做什么 | 谁做 |
| --- | --- | --- |
| `nikki-rs.conf` / `migrate.sh` / `ebpf.js` 里的默认值 | 补 `fc00::/7`（整个 ULA 段，永远不是公网目的地）；`ebpf.js` 还补回它丢失的 `192.168.0.0/16` | 构建期 `patch_nikki_ebpf_bypass_defaults`，锚点找不到就 `die`，编辑器不生效也 `die` |
| 设备上实际生效的那份清单 | 按 `/proc/net/if_inet6` 取 `lan_interface` 上的全局地址（ULA 与委派来的前缀都算），掩码成 on-link 前缀后追加 | 运行期 `luci-app-h5000m-accel` 的 `apply_ebpf_bypass_ips`（开机、以及「保存并应用」时；改动了才重启 Nikki-RS） |

构建期那半**只写静态默认值**：每台设备真实的 LAN 前缀不同，由设备侧算。设备侧用
`/proc/net/if_inet6` 而不是 `ip -6 addr`，是为了不依赖镜像里装的是哪个 `ip`；掩码按"四位一个
十六进制数字"直接取前 `prefixlen/4` 位，非 4 倍数时**向下取整**（更宽的前缀只会多放行自己的
内网，而更窄会把路由器的流量继续留在钩子里，正是要修的那个失败）。`h5000m-accel-status`
把两件事分开报出来（`ebpf_core_ipv6`/`ebpf_core_dns_ipv6` 与 `ebpf_bypass_ipv6` +
`ebpf_bypass_ipv6_missing`），显示在「加速」页；命令行等价的读取是
`/usr/sbin/h5000m-accel check-bypass`（无输出=没有缺失项）。

#### eBPF 配置的 schema 由两个独立版本的项目共同决定（已修：`pin_clash_rs`）

eBPF 的 YAML 字段表有两端，而它们**各自独立发版**：

| | 谁生成 | 谁消费 |
| --- | --- | --- |
| `/etc/nikki-rs/run/config.yaml` 的 `ebpf:` 段 | feed 的 `nikki-rs/files/ucode/mixin.uc`（UCI → YAML） | 预编译的 `clash-rs` 二进制 |

本工程从 `OpenWrt-nikki-rs` 的 **`main` 分支**克隆前端，但它的
`clash-rs/Makefile` 把核心钉在 `v0.20.0-alpha` —— 上游加字段时并不会同步升这个
pin。实测到的一次真实错配：

* feed `main` 的 commit `424abb38`（2026-09-26）开始输出 `ebpf.lan.proxy-src-macs`；
* 核心直到 `v0.20.10-alpha` 才认识这个字段（`0.20.1`～`0.20.9` 都不认，已逐个
  下载二进制核对）。

用 `--strict-config` 可以直接看见它：

```
$ clash-rs -t -f config.yaml --strict-config
configuration file ... test failed: invalid config: unknown field(s) in config:
    ebpf.?.lan.proxy-src-macs; omit --strict-config to suppress this error
```

**但它不会崩，这才是真正的问题。** feed 的 `nikki-rs.init` 启动核心时**没有**
`--strict-config`（实测 procd 命令就是 `exec $PROG -d $RUN_DIR`），而 clash-rs
的默认行为是静默忽略未知字段。于是链路变成：用户在 eBPF 页勾选「Proxy Client
MACs」→ UCI 存下来 → 生成的配置里带着这个键 → 核心把它丢掉 → **所有局域网设备
都被代理**，而不是只有列出的那些。一个上报成功、实际什么都没做的安全控制。

修法是 `pin_clash_rs()`：把核心钉到认识该字段的版本，而不是去补丁 feed 的
`mixin.uc`。理由是字段表会持续增长，本地补丁每来一次上游提交就得重新同步；钉住
核心则让两端**由构造保持同步**。

实现上有三个坑，都已在脚本里断言：

1. 上游把哈希写成 `$(CLASH_HASH)` 间接层，且是**每架构一行**的
   `  CLASH_HASH:=`。对 `PKG_HASH:=` 直接 `sed` 只会改到间接层，等于什么都没钉；
   必须按相邻的 `CLASH_TARGET` 逐块替换（`i686` 在上游出现两次，两个块都要覆盖）。
2. 源码包名 `clash-rs-minimal-<target>.tar.gz` **不含版本号**，所以旧的
   v0.20.0-alpha 会以**同一个文件名**留在 `dl/` 里。OpenWrt 的
   `check_download_integrity` 会在 `HASH` 与缓存不符时加 FORCE 规则重新下载 ——
   但这正是「哈希必须写对」的原因：一个错误但稳定的哈希会让旧二进制一直留下来，
   而每一步检查都是绿的。
3. 校验只要求「文件里出现的已知架构都拿到了新哈希」，不要求五个架构都在。
   上游增删架构不应让本次构建失败；真正不能放过的是**已知架构仍留着旧哈希**，
   那意味着发出去的是旧核心。另外若一个块都没匹配上（Makefile 布局变了），也
   直接报错，而不是静默地什么都没钉。

`checks.yml` 里的「Verify the clash-rs pin covers the eBPF fields the feed emits」
把这些约束变成门禁：pin 函数存在且由 `main` 调用、`want_v` 与 `want_url` 指向**同一个**
版本、该版本不低于 `0.20.10-alpha`（第一个认识 `proxy-src-macs` 的 release）、feed 仍从
移动分支克隆、五个架构哈希都是完整 sha256。这是文本级断言 —— 能在 PR 阶段抓住「pin 被
回退」，而不需要下载二进制。

断言刻意**不**写死版本号：最初那版断言的是 `want_v="0.20.10_alpha"` 这个字面量，于是
2026-10-24 把 pin 升到 `0.20.23-alpha` 时，一次例行升级就把必需检查变红 —— 而那段断言
自己的注释正写着"bumping this is fine"。要抓的是**回退**（低于下限、或 URL 与版本不
一致），不是版本号本身动了。三种情形都用改后的判定跑过：当前版本通过、降到 `0.20.9`
报错、`want_v` 与 URL 不一致报错。

#### adblock-fast 的两类提示：一类是缺包，一类是缺 DNS 后端

实机上安装 `adblock-fast` 后会出现两种看起来相似、成因完全不同的提示。

**（一）"无 gawk, grep, sed, coreutils-sort" 是推荐包提示，不是安装失败。**
`adblock-fast` 用 `_check_recommended_packages()` 探测的是 **GNU 工具的固定路径**：

```
gawk  -> /usr/sbin/gawk 或 /usr/bin/gawk
grep  -> /usr/libexec/grep-gnu
sed   -> /usr/libexec/sed-gnu
sort  -> /usr/libexec/sort-coreutils
```

busybox 提供 `awk`/`grep`/`sed`/`sort`，但不会出现在这些路径上，所以**即使功能可用，
提示也会出现**，并附一条 `apk add gawk grep sed coreutils-sort`。本工程原来的仓库里只有
经典 `adblock` 硬依赖带进来的 `gawk` 与 `coreutils-sort`，没有 `grep`/`sed`，那条建议
执行不下去。现在四个都按 `=m` 编进仓库，建议命令可以直接执行；`gawk`/`coreutils-sort`
因此同时被两条路径引用，不再依赖经典 `adblock` 是否被选中。

**（二）"此系统不支持 dnsmasq.ipset" 是缺后端，不是缺工具。**
`adblock-fast.uc` 的判定是：

```
dnsmasq.ipset  = is_present('ipset') && ipset help hash:net && dnsmasq 带 ipset 特性
dnsmasq.nftset = is_present('nft')   && dnsmasq 带 nftset 特性
```

基础镜像里的 `dnsmasq` 变体**既没有 ipset 也没有 nftset**；`dnsmasq-full` 才有，并且
`PROVIDES:=dnsmasq` 会顶替它。`nft` 工具由 `nftables-json` 提供（已在），所以缺的通常只是
`ipset` 用户态工具与 `kmod-ipt-ipset` 内核模块。现在 `append_board_stack_config()` 固定写入：

```
CONFIG_PACKAGE_dnsmasq-full=y
CONFIG_PACKAGE_ipset=y
CONFIG_PACKAGE_kmod-ipt-ipset=y
```

`ipset` 会带出 `libmnl`、`libipset` 与 `kmod-ipt-ipset`；kmod 显式列出，因为它只能与
同一次构建的内核配对。`verify_config()` 会断言这三个符号在 `.config` 里，发布前的
`Verify the proxy stack dependencies are in the image` 与 `verify-apk-repo.sh` 也会同时检查
用户态与内核模块。

**`smartdns.domainset` / `unbound.adb_list` 两条不需要处理。** 它们分别是
"smartdns 未安装" 与 "unbound 未安装" 的同义提示——这两个是 adblock-fast 支持的**另一种
DNS 服务**，本固件用 dnsmasq，不会同时装三个 DNS 服务去绑 53 端口。装上对应服务后提示
自然消失，与 adblock 能否工作无关。

> 提醒：`gawk` / `grep` / `sed` / `coreutils-sort` / `ipset` 是**架构相关**包，必须与本固件
> 同一次构建。跨固件或从官方快照装可能因 libc/ABI 不同而失败，这正是它们进本仓库、
> `ipset` 进一步进镜像的原因。

---

### 10. 「依赖进仓库」不够：kmod 与钉版本的包必须进镜像

第一轮实机反馈后又改了默认策略。设备上装 `luci-app-ssr-plus` 之后再装任何包都失败：

```
Main node:Xray 和 Mihomo 内核均不存在，无法启动。
dns2tcp tunnel error.restart!
...
ERROR: wget: exited with error 4
ERROR: kmod-tun-6.18.44-r1: unexpected end of file
```

**两件事，第二件解释了第一件。**

**（一）SSR-Plus 装上了却没有内核。** SSR-Plus 的核是通过 `INCLUDE_*` 选项用 `select`
拉的，而这些核在 `LUCI_DEPENDS` 里全都写成条件依赖
`+PACKAGE_$(PKG_NAME)_INCLUDE_Xray:xray-core`。为了不让 xray/mihomo/3proxy 被
`select` 顶进镜像（实测 `select` 的源是那个 bool，而 bool 只能是 `y`，所以目标必然是
`y`），这些 bool 被关掉了 —— **关掉的同时也把核从依赖里删掉了**。于是应用装上了、
启动、没有核可跑，而它的 DNS 处理把整机解析弄坏，之后所有下载都挂。修法是补一条真正的
依赖：在 `include $(TOPDIR)/feeds/luci/luci.mk`（`luci.mk:184` 正是
`DEPENDS:=$(LUCI_DEPENDS)`）之前追加 `LUCI_DEPENDS+=+xray-core +mihomo
+coreutils-timeout`。普通 `+dep` 从 `=m` 的包出发会把目标保持在 `=m`，所以核仍在仓库、
不进镜像，但 `apk add luci-app-ssr-plus` 会拉它们。

**（二）「只放仓库」对两类包是无效的。** 对比两版固件的 `.manifest` 一目了然 ——
旧版 36 MB，新版 25 MB（用户说"感觉不如之前的固件"就是这 11 MB）：

| 包 | 旧固件（在镜像里） | 新固件（只在仓库） |
| --- | --- | --- |
| `sing-box` | `1.12.25-r1` | — |
| `luci-app-homeproxy` | `26.223.23928~edece28` | — |
| `kmod-tun` | `6.18.44-r1` | — |
| `ip-full` | `6.18.0-r2` | — |
| `ucode-mod-math` | `2026.07.09~b885dd0f-r1` | — |

- **kmod 只能来自与本内核匹配的仓库。** 镜像里配置的另一个源是
  `downloads.openwrt.org/snapshots`，它的 kmod vermagic 不同，而且**文件会随 snapshot
  推进而消失** —— 那个下载注定失败，用户日志里的 `unexpected end of file` 就是它。
- **钉版本的包不能只放仓库。** `sing-box` 是本工程唯一钉版本的包
  （由 `scripts/local-build.sh` 的 `pin_sing_box` 直接改写 feed Makefile 钉在
  1.12.25，因为 1.13 删掉了 legacy inbound 字段而 HomeProxy 还在写；曾是
  `patches/0003`，但上下文补丁会被上游例行的版本 bump 打失效，故改为脚本改写）。
  而 apk 解析依赖时**在所有源之间取最高版本**，所以只放仓库会让它去官方镜像取
  1.14.0 —— 正是这个钉要防的崩溃。**版本钉住的前提是我们能决定装哪个版本。**
  这个钉的数值只有一处来源：`configs/pins.env` 的 `SINGBOX_PIN_VERSION` /
  `SINGBOX_PIN_RELEASE` / `SINGBOX_PIN_HASH`。读它的是三个互不相干的程序 ——
  `scripts/local-build.sh` 的 `pin_sing_box()`（改写 feed 的 Makefile）、
  `scripts/verify-apk-repo.sh` 的 `PINNED_VERSION`（断言仓库里能装到的是哪个）、以及
  `build.yml` 的发布池校验（断言 pool 里只有那个名字）。此前这三处各写一个 `1.12.25`
  字面量：改一处忘另一处不会报错，只会留下一个“校验着构建早已不再钉的版本”的门禁。

结论：**kmod 一律进镜像**（每个只有几十 KB，`=y` 只会提升符号、不会降级，因此没有"把
基础系统已 `=y` 的模块降成仓库包"的风险），**钉版本的核（sing-box）也进镜像**；
**前端应用本身仍留在仓库**。发布前门禁新增
`Verify the proxy stack dependencies are in the image`，断言这些符号是 `=y`、kmod 真的在
rootfs 里（`tun.ko`/`dummy.ko`/`inet_diag.ko`）、`sing-box` 二进制在、以及
`luci-app-ssr-plus` 确实带上了核依赖 —— 否则拒绝发布。

> 仍然存在的边界：镜像里保留了官方 snapshot 源，所以用户**自行**安装本仓库没有的包时，
> 仍可能拿到与内核不匹配的 kmod。要彻底消除，需要把官方源从镜像里去掉（只留本仓库）。
> 那是一个策略选择，没有默认做。

### 11. `select` 不会变成安装依赖：三个前端都装不上核

包进仓库还不够，**还要有人真的依赖它**。这一条是用真机 + apk 自己复现出来的。

把发布出去的 `packages.adb` 当成一个真实仓库，配上一台设备会有的全部源（本仓库 +
`distfeeds.list` 里那 7 条官方 snapshot 源），用本机编译出的 `staging_dir/host/bin/apk`
去问：

```
apk add --simulate luci-app-ssr-plus      # 89 个包，里面没有 xray-core、没有 mihomo
apk add --simulate luci-app-homeproxy     # sing-box 解析到 1.14.0-r1（官方快照）
```

两条都复现了用户报的现象，而且原因是同一个机制的两种表现：

**（一）`select` 不是 `depends`。** SSR-Plus / PassWall / PassWall2 的核都挂在
`INCLUDE_*` 这类开关上，写法是

```
config PACKAGE_luci-app-ssr-plus_INCLUDE_Xray
        bool "Xray-core"
        select PACKAGE_xray-core
```

`select` 只在 Kconfig 里把一个符号推上去，**不会变成该包的运行时依赖**。前端本身是
`=m`（进仓库、不进镜像），于是装完前端，核一个都不会被拉进来 —— 面板能打开，节点起不来。

**（二）apk 在多个源之间取最高版本。** 上游快照里的 `sing-box` 是 1.14.0，本仓库钉的是
1.12.25，`apk` 选了 1.14.0 —— 于是 HomeProxy 又回到"legacy inbound fields removed"的
崩溃上。三处证据放在一起看，`apk policy` 把这一条写得很直白：

```
sing-box policy:
  1.12.25-r1:  https://existyay.github.io/AutoBuild-H5000M-Openwrt/packages.adb
  1.14.0-r1:   https://downloads.openwrt.org/snapshots/.../packages.adb   ← 会被选中
```

修法是给每个前端补一条**真实依赖**（`LUCI_DEPENDS+=`，插在 `include .../luci.mk`
之前，`luci.mk:184` 的 `DEPENDS:=$(LUCI_DEPENDS)` 就会看到它）。`=m` 的包写 `+dep`
只把目标保持在 `=m`，所以核仍然留在仓库里、不进镜像：

| 前端 | 补的依赖 | 装完会拉进来 |
| --- | --- | --- |
| `luci-app-ssr-plus` | `+xray-core +mihomo +coreutils-timeout` | xray-core、mihomo |
| `luci-app-passwall` | `+xray-core +sing-box` | xray-core、sing-box |
| `luci-app-passwall2` | `+xray-core +sing-box` | xray-core、sing-box |

实测（对本机编译出的 495 个包建索引，再 `apk query --recursive`）：

```
luci-app-ssr-plus   → mihomo xray-core        luci-app-passwall  → sing-box xray-core
luci-app-passwall2  → sing-box xray-core      luci-app-nikki-rs  → clash-rs nikki-rs
luci-app-momo       → momo sing-box
```

修之前 passwall / passwall2 这两行是**空的**：`INCLUDE_Xray=y` 在 `.config` 里明明开着，
依赖里却什么都没有。

> 顺带一个 apk 行为，写在这里免得下次再踩：`apk list <不存在的包>` **退出码是 0**，
> `apk query --recursive <解析不了的包>` 也**退出码 0**，失败信息只在 stderr。
> 所以门禁既不能只看退出码，也不能只看 stdout —— 本工程的门禁因此把"stderr 必须为空
> 且 stdout 非空"当作通过条件，并且逐条断言"某个前端确实拉到了某个核"。

发布前门禁新增 `Verify the built repository can satisfy every frontend on its own`：
只配置本仓库（不配官方源），用本机 apk 读**将被发布的** `artifacts/apk-repo/packages.adb`，
断言 15 个前端、12 个核/守护进程、20 个 kmod、12 个中文语言包都在索引里，
`sing-box` 是 1.12.25，并且 10 个前端各自都能**解析出它需要的核**。

---

## 八、已知限制


* **已完成验证的范围 —— 完整固件已在本机编译成功**（`BUILD_EXIT=0`，6 核，含工具链）：

  | 项目 | 结果 |
  | --- | --- |
  | 上游 revision | `d0d8c40b678c8326551ad37fc8bbecc53cb33217`（`OPENWRT_TRACK=latest`；`--pinned` 可回到固定的 `f0d3e332e5`） |
  | kernel | `6.18.44`，ABI `949e3839f10545b1b342c4acf59c6ba6` |
  | 刷机镜像 | `…-squashfs-sysupgrade.bin`，18,288,902 字节（约 18 MB） |
  | initramfs | `…-initramfs-kernel.bin`，17,248,520 字节 |
  | 镜像内包数 | 274（`manifest`；服务类包为 `=m`，不在其中） |
  | 收集的 apk | target 专有 168 个 + 仓库 221 个（含 16 个服务类包） |

  三个 H5000M 组件确实进入了镜像（取自 `manifest`，非推测）：

  ```
  luci-app-h5000m-fancontrol - 2.1.0-r1
  luci-app-h5000m-netmode    - 1.3.1-r2
  wwand                      - 1.6.6_p22-r1   (+ wwand-ncm, luci-app-wwand, luci-proto-wwand)
  h5000m-integration         - 1.0.0-r1
  kmod-hwmon-pwmfan          - 6.18.44-r1
  kmod-mt7996e               - 6.18.44.2026.09.01~be5ce791-r1
  kmod-mt7992-23-firmware    - 6.18.44.2026.09.01~be5ce791-r1
  ```

  配置覆盖测试三条 profile 全部 PASS：

  | profile | 开关 | 结果 |
  | --- | --- | --- |
  | `default` | 默认（wwand） | PASS，17 个必需包 |
  | `mt5700m` | `ENABLE_WWAND=false ENABLE_MT5700M=true` | PASS，14 个必需包，`.config` 中**无任何 wwand 包** |
  | `minimal` | 关掉 upnp / adblock / fancontrol / netmode | PASS |

  注：本次构建走的是默认的 `OPENWRT_TRACK=latest`，落到当时的 main head
  `d0d8c40`——**已经不是所固定的 `f0d3e332e5` 了**，上游在此期间前进了。这一点顺带验证了
  两件事：两个树补丁（风扇策略、mt76 TXWI）在移动后的 head 上**仍然干净适用**，
  `defconfig` 与全量编译都通过。要构建与文档快照 `r36216-f0d3e332e5` 完全对应的版本，
  用 `scripts/local-build.sh --pinned`。

  另：`--pinned` 之外的构建会得到 `r0-<sha>` 形式的 `openwrt_version_code`，因为浅克隆
  没有 tag、`scripts/getver.sh` 算不出真实计数；脚本只在 revision 正好等于固定值时替换为
  已知的 snapshot id（见下方说明）。
* **实机验证状态**：已刷机，可正常进系统。实测暴露的主题、无线、加速、IPv6 四项见
  [七、实机测试反馈与修复](#七实机测试反馈与修复)。其中**风扇曲线、5G 附着与出口切换
  仍未验证**，需要真机确认。
* `BUILD-INFO.txt` 里的 `openwrt_version_code` 在构建树于 shallow clone 中时会是 `r0-<sha>`
  （`scripts/getver.sh` 需要 tag 才能算出真实计数）。当 revision 正好等于本工程固定值时，
  脚本会改用官方已发布的 snapshot id（如 `r36216-f0d3e332e5`）；其他 revision 则保留
  构建树给出的值，不臆造。
* `wwand` 对 MT5700M 的驱动依赖其 NCM 后端对这颗模组的兼容性。若现场发现 wwand 无法
  附着，`ENABLE_MT5700M=true ENABLE_WWAND=false` 可切回 FAN789 的 NCM/DHCP 拨号路径；
  两条路径不会同时进入固件（`resolve_modem_stack()` 强制互斥）。
* 可选的第三方代理组件（Nikki-RS / OpenClash / MosDNS / HomeProxy）全部默认关闭，且是从
  各自上游仓库直接克隆进 `package/` 的，**不保证**与当前 snapshot 兼容；打开它们属于
  自行承担风险，`coverage-test.sh full` 会校验其配置符号。
* `luci-app-h5000m-*` 与 wwand 的版本会各自前进。插件是源码随固件编译的，所以在
  `package/` 里改一次 commit 或 tag 就等于换版本;二进制单装才需要匹配 kernel ABI。
* 官方 H5000M 端口定义为 `eth0` = LAN、`eth1` = 有线 WAN，MAC / WiFi EEPROM / LED /
  sysupgrade 布局全部沿用 OpenWrt 官方实现。
* **补丁依赖 `git reset --hard`，这是隐式约束，现已改为显式断言。** `patches/0001`
  （风扇策略）是"纯插入"型补丁：它在一段不会被改动的上下文之间插进一个块，所以
  `git apply` **无法**检测出它已应用过——再应用一次会插入第二份 `delete-node`，
  `dtc` 会因此报错。`apply_patches` 里的 `--reverse --check` 对这类补丁是失效的；
  真正保证只应用一次的是 `prepare_source` 的 `git reset --hard`。脚本现在会在应用
  每个补丁前**断言**该补丁触及的文件在树中尚未被修改，否则直接失败而不是默默写坏，
  以免哪天 `prepare_source` 被改动后这个隐式前提悄悄失效。

---

## 九、迁移参考

迁移期间查阅的上游与参考仓库：

| 用途 | 仓库 |
| --- | --- |
| 被迁移的参考脚手架 | `existyay/Auto-H5000M-BIN` |
| 官方 H5000M 基础固件（ImageBuilder 路线，作为交叉参考） | `FAN789/openwrt-H5000M` |
| 风扇管理 | `FAN789/luci-app-h5000m-fancontrol` |
| 出口优先级 | `FAN789/luci-app-h5000m-netmode` |
| MT5700M 面板（可选、与 wwand 互斥） | `FAN789/luci-app-mt5700m` |
| 5G 拨号守护进程 | `ddimension/wwand` |
| 5G 拨号 OpenWrt 包定义 | `ddimension/openwrt-repo` |

---

---

## 十、参考工程软件包可集成性审计

把 `existyay/Auto-H5000M-BIN` 工作流里出现的**每一个**软件包拿来，逐项在主线核对。方法：
从它的 `h5000m.extra.config` 与 `scripts/local-build.sh` 提取全部符号，与主线
`tmp/.config-package.in`（12735 个可选符号）做集合运算，再对每个"主线没有"的项
去上游确认归属。

根因先说清楚：**参考工程用的是 ImmortalWrt feeds**
（`immortalwrt/packages` + `immortalwrt/luci` @ `openwrt-24.10`），本工程用**主线**
（`openwrt/packages` + `openwrt/luci` @ `master`）。大部分差异由此而来，不是"忘了搬"。

### 统计结果

| | 数量 |
| --- | --- |
| 参考工程包总数（去重） | **82** |
| 主线可直接集成 | **52** |
| 主线没有 | **30** |

### 主线没有的 30 个，按原因分类

| 类别 | 数量 | 包 | 说明 |
| --- | --- | --- | --- |
| MTK 私有 `mtwifi` 驱动 | 11 | `kmod-connac_if` `kmod-mt7992` `kmod-mt799a` `kmod-mt_hwifi` `kmod-mtk_pci` `kmod-mtk_wed` `kmod-mt_wifi7` `kmod-mt_wifi_cmn` `mtwifi-cfg` `luci-app-mtwifi-cfg` `luci-i18n-mtwifi-cfg-zh-cn` | MTK 闭源驱动。主线用开源 `mt76`（本工程装 `kmod-mt7996e`），这些符号**在主线根本不存在** |
| HNAT 加速面板 | 1 | `luci-app-turboacc-mtk` | 开关 `/sys/kernel/debug/hnat/`，主线无 `mtk_hnat` 驱动。见 [七.3](#3-无线网络加速--根因明确主线这个-soc-上做不了) |
| 已从主线移除 | 3 | `vlmcsd` `luci-app-vlmcsd` `luci-i18n-vlmcsd-zh-cn` | 主线 `packages`/`luci` 上游 **404 已确认**；ImmortalWrt 仍有 |
| ImmortalWrt 独有 | 1 | `luci-app-ramfree` | 主线 `openwrt/luci` 404，`immortalwrt/luci` 200 |
| 旧 LuCI 遗留 | 3 | `luci-cbi` `luci-lib-cbi` `luci-lib-docker` | 现代 LuCI 已删（改为客户端 JS）。注意主线版 `luci-app-dockerman` 依赖 `luci-base + docker + ttyd + dockerd + docker-compose + ucode-mod-socket`，**不需要** `luci-lib-docker` |
| 已改名换代 | 1 | `luci-app-Airpifanctrl` | → `luci-app-h5000m-fancontrol` |
| 第三方，可克隆集成 | 10 | `luci-app-homeproxy` `luci-i18n-homeproxy-zh-cn` `luci-app-mosdns` `luci-i18n-mosdns-zh-cn` `mosdns` `luci-app-nikki-rs` `luci-i18n-nikki-rs-zh-cn` `nikki-rs` `clash-rs` `luci-app-openclash` | 本工程已作为**可选开关**从各自上游克隆，默认关 |

主线可直接集成的 52 个里，有 2 个（`luci-theme-argon`、`luci-app-argon-config`）其实是
**我们自己的克隆**而不是主线原生包，核对时已扣除。

### 实测：照搬参考工程的包列表会怎样

这是本节最重要的结论。把上述 30 个符号直接追加进 `.config` 后跑 `make defconfig`：

```
EXIT=0                          ← 不报错
30 个符号中只有 10 个活下来      ← 其余 20 个被静默丢弃
没有任何警告点名这 20 个符号      ← 日志里那些 WARNING 说的是别的包缺依赖
```

那 10 个"活下来"的是因为我们的克隆恰好提供了它们；真正被丢掉的 20 个正是上表里
私有/已移除的那批。

**也就是说：`defconfig` 对不存在的包名既不失败也不提示，固件能正常编译，
只是静默缺少你自以为启用了的功能。** 这是照搬参考工程配置最容易踩的坑。

针对这一点，本工程加了防线：`build_required_packages()` 现在会把**每个已启用的
可选开关**对应的包也列入必需校验，缺任何一个就直接失败而不是默默出货。全部可选
开关打开时有 **37 个必需包**接受校验（默认配置 23 个）。

### 审计中发现并修复的 3 个 bug

**(1) `ENABLE_ADGUARDHOME=true` 会中止整个构建。** `install_external_packages`
里有一行克隆 `https://github.com/ruigvis/luci-app-adguardhome.git` —— **该仓库
不存在（HTTP 404）**。`set -Eeuo pipefail` 生效时，`is_true X && clone_external ...`
中后者失败会触发 `set -e`，脚本带着一句 git 的 "Repository not found" 直接退出。

而且这个克隆**根本不需要**：`adguardhome`、`luci-app-adguardhome`、
`luci-i18n-adguardhome-zh-cn` 三个包**主线 feeds 都有**。参考工程当年用
`sirpdboy/luci-app-adguardhome` 的预编译 ipk，那是另一条已经过时的路径。
修复：删掉该克隆；同时把可选克隆改为经由 `install_optional_external()`，
失败时报出**是哪个 `ENABLE_*` 开关**和哪个 URL，而不是一句裸的 git 错误。

**(2) `set -e` × `is_true X && ...` 的函数末尾陷阱。** 修复 (1) 时我给
`build_required_packages()` 追加了若干 `is_true "$ENABLE_X" && REQUIRED_PACKAGES+=(...)`
行，最后一行的开关是 `ENABLE_ADBLOCK`。当它为 false 时，函数**最后一条语句返回 1**，
而该函数是在 `set -e` 下作为普通语句调用的 → 整个构建**无任何输出地中止**。
原先最后一行是无条件数组追加（永远返回 0），把这个陷阱掩盖了。

它由覆盖测试抓出来：`minimal` profile（唯一设置 `ENABLE_ADBLOCK=false` 的）
在第二次 defconfig 之后日志突然截断。修复：加显式 `return 0`，并排查了脚本里
所有函数，确认没有同类结尾。

**(3) CI 的默认覆盖档位盖不到可选开关。** 上面两个 bug 都出自可选开关的代码路径，
而 CI 在 push/定时触发时跑的是 `coverage-test.sh quick`，其三个 profile
（default / mt5700m / minimal）**没有一个打开 ADGUARDHOME**；能覆盖到它的
`services` / `proxy-stack` 在 `full` 档里，而 `full` 只在手动触发时才跑。
修复：把 `all-optional`（一次性打开全部可选开关）加进 `quick`，并给 `full`
补了 `no-argon`。

修复后 `quick` 的 4 个 profile 全部 PASS。

### 与厂商 defconfig 的差异对照

参考工程的基线源码是 `padavanonly/immortalwrt-mt798x-24.10`，其默认配置取自
`mt798x-mt799x-6.6-mtwifi` 分支的 `defconfig/mt7987_mt7992.config`（7905 行，
启用 330 个包）。拿它和本工程对照，可以找出"厂商有、主线也有、但我们没装"的项——**91 个**。
逐个核对后只有一项属于真正的缺陷：

| 项 | 状态 | 结论 |
| --- | --- | --- |
| **`luci-app-ttyd`** | **缺陷，已修复** | 本工程装了 `ttyd` 守护进程却**没装它的 LuCI 页面**，Web 终端在界面上根本进不去。FAN789 的构建器与厂商 defconfig **都装了这一对**。已补 `luci-app-ttyd` + `luci-i18n-ttyd-zh-cn` |
| `iwinfo` | 非缺口 | 无线状态页要的是 `rpcd-mod-iwinfo`（`luci-mod-network` 的直接依赖），它和 `libiwinfo` 都已在镜像里。`iwinfo` 只是独立的命令行工具 |
| `dnsmasq-full` | 可选增强 | 厂商用 `dnsmasq-full`（含 `dnsmasq_full_dhcpv6`）。本工程用主线默认的 `dnsmasq` + `odhcpd-ipv6only`，LAN 侧 IPv6 由 odhcpd 负责。换 `dnsmasq-full` 还能带来 DNSSEC 与 nftset（Adblock 的最佳后端） |
| `kmod-tcp-bbr` | 可选增强 | BBR 拥塞控制。这是主线上**真实可用**的加速手段之一（HNAT/WED 都不可用，见 [七.3](#3-无线网络加速--根因明确主线这个-soc-上做不了)） |
| `kmod-nf-nathelper-extra` | 可选增强 | NAT 助手（FTP/SIP/PPTP 等）与全锥形 NAT |
| `kmod-usb-serial-option` `kmod-usb-acm` | 可选增强 | 模组 AT 串口。wwand 走 cdc-wdm 控制通道，不依赖它们；装了便于手工调试 |
| `kmod-usb2` `kmod-usb-ehci` `kmod-usb-ohci` | 一般不需要 | 上游 `DEVICE_PACKAGES` 给的是 `kmod-usb3`；xHCI 本身向下兼容 USB 2.0 设备 |
| `luci-compat` `luci-lib-*` `lua*` `ucode-mod-lua` | 不需要 | Lua 版 LuCI 应用运行时。本工程的应用栈是 JS，用不到 |
| `libqmi` `libmbim` `libqrtr-glib` `kmod-pcie_mhi` `sms-tool` | 不需要 | 私有 mtwifi/ModemManager 栈的配套。wwand 自己实现 QMI/MBIM/AT |
| `opkg` | 不适用 | 主线自 25.12 起用 apk |
| `jq` `bc` `coremark` `mhz` `tc-tiny` `kmod-macvlan` `kmod-ifb` `kmod-usb-storage-extras` 等 | 中性 | 纯工具/功能包，按需加即可 |

### 第三方仓库与主线的冲突分析

这是迁移里最需要证伪的一件事。做了两类检查：

**① 包名碰撞 —— 没有。** 解析 `tmp/.packageinfo` 得到 **12757 个包**，按
`Package:` → `Source-Makefile:` 归并后统计"同名包被多个源定义"：

```
包总数: 12757
同名包（多源）: 0
```

`luci-theme-argon`、`luci-app-argon-config`、`luci-app-h5000m-fancontrol`、
`luci-app-h5000m-netmode`、`luci-app-mt5700m`、`OpenClash`、`OpenWrt-nikki-rs`、
`homeproxy`、`luci-app-mosdns`、`h5000m-integration` 这些克隆进来的目录，
**没有一个与主线 feed 里的包重名**，因此不存在静默覆盖。

**② Kconfig 循环依赖 —— 有 7 处，其中 5 处由第三方引入。** `defconfig` 因此打印
`recursive dependency detected!`，但**仍然 `EXIT=0` 并写出配置**，不影响构建成败。

| 循环链 | 来源 |
| --- | --- |
| `luci-app-homeproxy` → `sing-box-tiny` → `sing-box` → (selected by) `luci-app-homeproxy` | 第三方 `homeproxy` + 主线 `sing-box` 变体机制 |
| `luci-app-wwand` ↔ `luci-proto-wwand` ↔ `wwand` | 第三方 wwand feed |
| `wwand-esim` depends on **itself** | 第三方 wwand feed（该包定义的明显缺陷） |
| `mihomo-alpha` ↔ `mihomo-meta` | **旧的第三方 `OpenWrt-nikki`**；换成 `OpenWrt-nikki-rs`（clash-rs）后该树不再定义这两个 mihomo 变体，这条循环应当消失（待下一次实测量确认，本行保留自替换前的记录） |
| `libubus-lua`（主线核心）↔ `libubus-lua-async`（wwand feed） | 第三方 wwand feed |
| `librespeed-cli-rust` → `librespeed-cli` → `librespeed-common` | **主线自身**（与本工程无关） |
| `luci-app-librespeed` depends on **itself** | **主线自身**（与本工程无关） |

实际影响评估：唯一可能咬人的是 homeproxy 那条，因为本工程会显式启用 `sing-box`。
核对 `.packageinfo` 里**解析后**的元数据，`luci-app-homeproxy` 的依赖是
`+sing-box +firewall4 +kmod-nft-tproxy +ucode-mod-digest`，**没有 `Conflicts`**，
与显式启用的 `sing-box` 一致，所以循环只停留在变体符号层面，不产生实际冲突。
另两处 wwand 的"依赖自己"是上游包定义的毛病，不影响 `wwand` 本身工作。

**结论：可以集成，无需为冲突做任何规避。**

### 服务类包：编译进仓库，但不装进镜像

按"能后续安装的就先不烧进固件"的原则，Docker 栈、代理栈（nikki-rs / OpenClash /
MosDNS / HomeProxy）与 AdGuardHome **默认不进入镜像**，改为 `=m`：

```
CONFIG_PACKAGE_docker=m
CONFIG_PACKAGE_dockerd=m
CONFIG_PACKAGE_luci-app-dockerman=m
```

`=m` 是 OpenWrt 的标准机制：**编译该包并把 .apk 放进 `bin/packages/`，但不安装进
rootfs**；其运行时依赖同样以 `=m` 产出，所以仓库自洽，用户可以直接
`apk add luci-app-dockerman`。已在本树实测：`CONFIG_PACKAGE_jq=m` 在 defconfig 后
保留，`make .../jq/compile` 产出
`bin/packages/aarch64_cortex-a53/packages/jq-1.8.2-r1.apk`，且没有任何模块进入镜像。

打开对应的 `ENABLE_*` 开关会把该组升级为 `=y`（装进固件），留给确实想烧进去的人。

| 开关 | 默认 | 镜像内 | apk-repo |
| --- | --- | --- | --- |
| `ENABLE_DOCKERMAN` | false | ✗ | ✓（docker/dockerd/containerd/runc/docker-compose + LuCI） |
| `ENABLE_NIKKI` | false | ✗ | ✓（clash-rs/nikki-rs + LuCI；打开即构建 Nikki-RS） |
| `ENABLE_OPENCLASH` | false | ✗ | ✓ |
| `ENABLE_MOSDNS` | false | ✗ | ✓（mosdns + LuCI） |
| `ENABLE_HOMEPROXY` | false | ✗ | ✓（+ sing-box、kmod-nft-tproxy） |
| `ENABLE_ADGUARDHOME` | false | ✗ | ✓（+ 中文语言包） |
| `ENABLE_REPO_PACKAGES` | **true** | — | 关掉可跳过上述编译以加快迭代 |

代价要讲清楚：这会显著拉长构建时间，Docker 与代理栈都是大型 Go 程序。
只想快速验证固件本身时，用 `ENABLE_REPO_PACKAGES=false` 跳过。

---

## 十一、仿真测试

没有真机时能验证到什么程度，实测结论如下。**两条路径的边界完全不同**，值得分开记。

### Renode：能建出平台，但无法引导到用户态

Renode 装在本机（`/opt/renode`），但缺 `dotnet` 运行时。**这一点可以免 root 解决**：
官方 `dotnet-install.sh` 把 .NET 8 装到 `~/.dotnet` 即可，之后 `renode --version`
正常输出 `v1.17.0 / .NET 8.0.31`。

平台也不是死路。Renode 自带 229 个 `.repl` 里**没有任何 MediaTek 平台**，但它配套的
`dts2repl` 可以把设备树转成平台描述。该工具的安装方式被它自己的
`tools/dts2repl-version.sh` 钉死了（且钉死了兼容 commit）：

```
pip install "git+https://github.com/antmicro/dts2repl@<version.sh 给出的 commit>"
```

把已构建的 DTB 反编译后喂给它，**确实生成了一个可用的 MT7987 平台**：4 个
Cortex-A53、GICv3（含 redistributor）、ARM 通用定时器（62.5 MHz）、
256 MB DRAM @ `0x40000000`。再补一个 `UART.NS16550`（`wideRegisters: true`，
对应 MTK 的 32 位寄存器间隔，IRQ 123）就能加载内核：

```
sysbus: Loading block of 17273604 bytes length at 0x40080000.
sysbus: Loading block of 27762 bytes length at 0x4F000000.
```

**但引导到此为止。** 要让 cpu0 从内核入口而不是复位向量 0x0 开始执行，必须先
`cpu0 IsHalted true` → 设 PC → 再解除 halt；即便如此，内核会**立即触发同步异常**
跳到 `0x200`（未初始化的异常向量表）。原因不是配置问题，而是模型缺口：

* MT7987 的**时钟控制器**（`topckgen` / `infracfg` / `apmixedsys`）、pinctrl、
  reset、watchdog 在 Renode 里**没有模型**，而 Linux 的 MTK 平台代码必须先让这些
  驱动 probe 成功，才能建立定时器和串口
* 更根本的是：**MT7992 无线、5G 模组、风扇 PWM、以太网交换芯片在 Renode 里完全
  不存在**。哪怕把平台补到能进用户态，**也无法验证这台机器上真正要验证的任何东西**

要往下走是一个平台开发项目（为 MTK 外设写 Renode 模型），不是配置调整。已探明边界，
没有继续投入。

### qemu-user + 真实 uci：这条路径有效，并且抓到了一个会出货的 bug

`qemu-aarch64-static` 可以预编译二进制取得（无需 root），配合 `-L <rootfs>` 能直接执行
固件里的 aarch64 程序。关键点是 **uci 支持 `-c <path>` 指定配置目录**，所以**根本不需要
proot/chroot/root** —— 而且实测确认它只读写指定目录，**不会碰宿主机的 `/etc/config`**。

`scripts/rootfs-script-test.sh` 就是这条路：解出 rootfs → 用**固件自带的那个 uci 二进制**
跑首启脚本 → 断言配置结果。

**它立刻抓到了一个我和静态审查都没发现的 bug：**

```sh
uci -q set "wireless.radio0.disabled='0'"     # 引号在双引号内 → 值是字面的 '0'
```

`uci` 存进去的是 `'0'` 而不是 `0`。而 OpenWrt 的 `config_get_bool` **不认识** `'0'`，
会回落到默认值 —— 也就是说**无线仍然是关闭的**，而 `/etc/config/wireless` 看起来
完全正常。同样受影响的还有 SSID（客户端会看到一个名字带引号的网络）、国家码、
htmode，以及两个 flow offload 开关（**硬件卸载根本没打开**）。

也就是说：**我上一轮声称"已修复"的无线默认开启与硬件加速，实际都会静默失效。**

`uci batch` **会**剥掉引号，所以用 batch 的 `h5000m-wwan-provision` 本来就是对的；
错的只有命令行 `uci set` 这一种形式。

**为什么之前没抓到**：此前我用 shell mock 验证过同一段逻辑并通过了 —— 但 mock 会把
传进来的字符串原样存下，`'0'` 和 `0` 都能"通过"。**只有真实解析器会拒绝它。**

> 测试脚本还会额外断言配置**原始文件**内容，因为带引号的值读回来仍是"非空"，
> 单看取值会显得合理。
>
> 注意：该脚本验证的是 `artifacts/` 里的 rootfs 打包，所以**在重新构建固件之前，
> 它会对已出货的镜像持续报这个 bug** —— 这正是它应有的行为。

**同一个路径又抓到第二个同类 bug（eBPF 绕过清单的去重）：**

```sh
uci -q get nikki-rs.ebpf.bypass_dst_ips | grep -qxF "$cidr"   # 永远不匹配
```

这个固件的 uci 把**列表打印成单行、空格分隔**（`cli.c` 的 `uci_show_value()`，
`UCI_TYPE_LIST` 分支把所有值连在一行、末尾一个换行，分隔符由 `-d` 决定、默认是空格），
**不是一行一个**。于是"这条已经在清单里吗"用整行比较**永远为假**，每次 apply 都会再追加
一份：7 条上游默认值，两次 apply 之后变成 17 条，**每次开机涨 5 条**。

我此前用 shell 桩验证过这段逻辑并通过 —— 桩按"一行一条"打印，所以它说没问题。
**桩不只是漏掉引号问题：任何依赖 uci 输出格式的判断它都测不出来。**

> 修法是不依赖分隔符：把取值里的空白统一成空格、两端补空格，再用 `case` 做 token 匹配。
>
> `scripts/rootfs-script-test.sh` 现在除了首启脚本，还跑一遍加速器的 apply 路径
> （`/etc/config/`、`/proc/net/if_inet6` 和两个 init 路径重定向到临时目录，
> `sysctl`/`modprobe`/`logger` 三处对外副作用桩住 —— `apply_settings` 真的会写
> `net.ipv4.tcp_congestion_control`），断言：第一次 apply 后清单为 7 + 3 条、
> **第二次 apply 不再增加**、`check-bypass` 不再报缺、`enabled=0` 时一条都不写。
> 反向验证过：把去重改回整行比较，这个场景立刻在"第二次 apply 不再增加"上失败。

### 四层 fullcone 链路：静态审查全部通过，运行时验证抓出 5 个缺陷

nftables 时代实现 fullcone 需要四层同时正确，缺任何一层都不是"编译失败"，而是**静默
不生效**或**规则集加载失败**：

| 层 | 作用 | 载体 |
| --- | --- | --- |
| ① 内核模块 | 注册 `fullcone` 表达式 | `local-packages/nft-fullcone/`（`nft_fullcone.ko`） |
| ② libnftnl | 常量 `NFTNL_EXPR_FULLCONE_*` + 序列化 | `libnftnl-patches/` |
| ③ nftables | `fullcone` 关键字、语法、netlink 编解码 | `nftables-patches/` |
| ④ firewall4 | 真正把 `masquerade` 换成 `fullcone` | `firewall4-patches/` |

**静态证据一开始全部"通过"**：三份补丁 `patch --dry-run` 干净、`nftables` 编译通过、
`parser_bison.c`（bison 生成物）里确实有 `fullcone` 规则、`config` 校验 37 个符号全绿。
看起来可以出货了。

**运行时验证推翻了其中的两项，并顺带发现了另外三处。** 五处缺陷里**只有一处会导致
编译失败**，其余四处都会安静地做出一个"看起来装好了、实际不工作"的固件：

1. **libnftnl 补丁的新文件块缺 `@@` 头**（`--- /dev/null` 后直接就是内容）。
   `patch` 会**只检查两个已有文件、完全跳过新文件**，并以 `exit 0` 报告成功 —— 所以
   `src/expr/fullcone.c` 从未被创建，而 `--dry-run` 说"通过"。
   *修*：补上 `@@ -0,0 +1,167 @@`。

2. **新文件没有接进构建系统**。*修*：给 `src/Makefile.am` / `src/Makefile.in` 的
   `libnftnl_la_SOURCES` 加项，并给 `am_libnftnl_la_OBJECTS` 加 `expr/fullcone.lo`
   （automake 的对象列表不派生自 SOURCES，缺它就不会编译），再补 dirstamp 依赖行。

3. **`.set` 回调是旧签名**。`fullcone.c` 写的是 5 参数
   `(e, type, data, data_len, byteorder)`，libnftnl 1.3.1 是 4 参数。
   *修*：去掉 `byteorder`。

4. **firewall4 的 `parse_defaults()` 是白名单**。它只拷贝 `spec` 里列出的键，
   其它键仅打印 `specifies unknown option 'fullcone'` 就丢弃。所以
   `fw4.default_option("fullcone")` 恒为 `null`，两个模板**一条规则都不会生成**。
   *修*：在 `fw4.uc` 的 `parse_defaults` 里加 `fullcone: [ "bool", "0" ]`。

5. **`{% else: %}` 是语法错误**。ucode 模板的 `else` **不带冒号**（同目录
   `zone-verdict.uc` / `redirect.uc` 都是 `{% else -%}`）。这一处是唯一会炸的：
   模板编译失败 → `fw4` 起不来 → **整个防火墙不加载**（连带 NAT）。
   *修*：改成 `{% else %}`。

**验证手段与边界**（都无需 root，也无需真机）：

* **①**：`make package/nft-fullcone/compile` → `nft_fullcone.ko`（229 KB），
  `modinfo` 显示 `alias: nft-expr-fullcone`。
* **②**：交叉编译一个探针，**静态**链接目标 `libnftnl.a`，在 `qemu-aarch64-static`
  下跑真实 aarch64 代码：

  ```
  OK    nftnl_expr_alloc("fullcone") succeeded
  OK    NFTNL_EXPR_FULLCONE_FLAGS accepted
  OK    bogus expression name rejected      ← 证明查表是真的，不是恒返回
  ```

  这一步是错误的补丁**唯一**会露馅的地方：修复前后 `libnftables.so` 都能链接成功，
  只是链接时留下一个未定义的 `expr_ops_fullcone`。

* **③**：`nftables` 全量重建通过、`nm -D` 无 `fullcone` 未定义引用、
  库中存在 `fullcone` 字节。**没能做到运行时语法探针** —— 见下面的 qemu 限制。
* **④**：用构建出来的**宿主机 ucode**（`staging_dir/hostpkg/bin/ucode`，注意需要
  `-T` 才是模板模式）直接渲染被补丁改过的模板：

  ```
  fullcone=0 → meta nfproto ip masquerade comment "!fw4: Masquerade ip wan traffic"
  fullcone=1 → meta nfproto ip fullcone    comment "!fw4: Fullcone NAT ip wan traffic"
  ```

  并且断言**关闭态与原模板输出逐字节一致** —— 这排除了补丁引入多余/缺失换行、
  破坏既有规则串接的可能（模板的空格控制 `{%-` `-%}` 很容易在这一步出错）。
  `fw4.uc` 另用 `ucode -c` 做语法编译检查。

**真机上又抓出第 6 个缺陷：`kmod-nft-fullcone` 是个空包。** 设备上
`apk list -I kmod-nft-fullcone` 显示已安装、`.config` 里 `=y`、build_dir 里也有
229 KB 的 `nft_fullcone.ko`，但 `modprobe nft_fullcone` 报
`failed to find a module named nft_fullcone`，`find /lib/modules -name '*fullcone*'`
为空——包本身只有 **1066 字节**，除元数据外什么都没有。

根因是 out-of-tree 模块的 Kconfig 符号被 `syncconfig` 丢掉：

```
src/Kconfig 从未被内核树 source  ->  NFT_FULLCONE 不是内核已知符号
scripts/package-metadata.pl kconfig 写入 CONFIG_NFT_FULLCONE=m
  -> make syncconfig 从 $(LINUX_DIR)/.config 里删掉这个未知符号
  -> include/kernel.mk 的 $(filter m y,$(CONFIG_NFT_FULLCONE)) 为空
  -> 走 "not available in the kernel config - generating empty package" 分支
  -> Package/kmod-nft-fullcone/install 被定义成 `true`
```

`Build/Compile` 里显式传的 `CONFIG_NFT_FULLCONE=m` 只保证 `.ko` 被编出来，**管不到
打包判定**，所以「编译成功」与「模块进包」是两件事。*修*：在
`local-packages/nft-fullcone/Makefile` 的 `$(eval $(call KernelPackage,…))` 之前补一行
`CONFIG_NFT_FULLCONE=m`，让打包判定也看到该符号。修复后 `.apk` 从 1066 B 变成 10 KB，
`.pkgdir`、rootfs 与 `.list` 里都出现 `lib/modules/6.18.52/nft_fullcone.ko` 与
`/etc/modules.d/nft-fullcone`。

发布门禁也一起改了：旧断言只看「`bin/.../kmod-nft-fullcone*.apk` 是否存在」，空包
照样通过；现在断言 **`.pkgdir` 与 rootfs 里真的有 `nft_fullcone.ko`**。这类「包在、
文件不在」的缺陷只有看文件才能抓出来，配置符号和包名都是对的。

**qemu-user 的两条硬边界**（踩到就会浪费很多时间，记下来）：

* **开了 `pack-relative-relocs` 的动态链接目标程序跑不起来**。OpenWrt 的
  `TARGET_LDFLAGS` 默认带 `-z pack-relative-relocs`，产物里有 `DT_RELR` 段，
  qemu-user 下 musl 的加载器报
  `Error relocating /lib/libxxx.so: unsupported relocation type 6`。
  **静态链接可以绕过**（`-static` 后 `qemu-aarch64-static` 直接能跑）；
  此前 `strings src/nft | grep fullcone` 得到 0 也是因为看错了文件 ——
  `src/nft` 只是 libtool 包装脚本，解析器在 `libnftables.so` 里，而那时它是**旧产物**。
* **qemu-user 建不出 `NETLINK_NETFILTER` 套接字**（`socket()` 直接 `EPROTONOSUPPORT`）。
  所以 `libnftables` 的完整路径（parse → evaluate → netlink）无法在仿真下走通，
  ③ 只能停在"语法表里确实有、链接无缺失"这一层。

### 为什么"failed to build"能连着三次都没有原因

同样的 `shadowsocks-libev` 连续失败三次，日志里永远只有一行：

```
ERROR: package/luci-app-ssr-plus/shadowsocks-libev failed to build.
```

根因不是构建本身，而是**三个诊断通路同时断掉**。修的过程比修 bug 本身更值得记：

1. **`build.log` 里没有 make 的输出。** 它只收集脚本自己 `log()` 的行；
   而 `ERROR: ... failed to build.` 是 **make** 打的。诊断步骤 grep 这个文件，
   自然永远找不到 —— 而那一行就明晃晃地印在它上面的控制台里。
   *修*：`compile_firmware` 用 `> >(tee -a "$LOG_FILE") 2>&1` 把 make 输出也接进去。
   用进程替换而不是管道是必须的：`make ... | tee` 会让 `$!` 变成 tee 的 PID，
   `wait` 就会返回 tee 的状态，**失败的构建会被当成成功**。

2. **OpenWrt 本来就有每包日志，但开关被 Kconfig 静默丢掉了。**
   `include/subdir.mk` 会把每个包的完整构建输出 tee 到
   `$(BUILD_LOG_DIR)/<包>/<步骤>.txt`，并把失败目标写进同级的 `error.txt`。
   开关是 `CONFIG_BUILD_LOG`，但它在 `config/Config-devel.in` 里声明为
   `bool "..." if DEVEL` —— 没有 `CONFIG_DEVEL` 时该符号不可见，defconfig 直接丢弃。
   **实测**：种子里写着 `CONFIG_BUILD_LOG=y`，生成的 `.config` 里却只有
   `CONFIG_BUILD_LOG_DIR=""`，没有 `CONFIG_BUILD_LOG`。也就是说这个功能从来没生效过。
   *修*：`scripts/local-build.sh` 直接给 make 传 `BUILD_LOG=1 BUILD_LOG_DIR=...`，
   绕开可见性规则（**不要**用 `CONFIG_DEVEL=y` 去修：它会连带打开整个构建的调试信息）。
   副作用是好的：同一个包的**控制台**输出从 1.9 MB 降到 3.9 KB，而完整的 277 KB
   落进每包日志文件。

3. **诊断步骤在猜包。** 它硬编码 `package/feeds/packages/rust/host/compile` ——
   那是本工程遇到的第一个失败，此后就不是了；于是整个预算都用来反复证明 rust 能编译。
   *修*：先读 `logs/`（`error.txt` 给出失败目标，`<目标>/compile.txt` 给出原因），
   只有拿不到时才重跑，并加了"最后一个被 make 启动的包"作为兜底。

现在的行为：失败当场打印失败包与它的日志尾部；CI 另外把 `logs/` 作为 artifact 上传
（7 天保留）。**再出现失败，原因会直接出现在日志里，而不是再花三小时去猜。**

顺带记两条排查中的教训：

* `make package/X/compile` 在 `CONFIG_PACKAGE_X*` 全都没开时是**静默空转**（0.14 秒，
  exit 0）。我据此一度得出"本地编译通过"，其实什么都没编译 —— 要验证一个包真的能编，
  必须先把它的 config 符号打开，并清掉 `build_dir` 与 `staging_dir/stamp`。
* `nullglob` 只丢弃**匹配不到的模式**，不丢弃**不存在的字面路径**。
  把 `"$DIR"/error.txt` 这种字面量放进数组，即使文件不在也会留在数组里，
  后面的 `read` 就会炸。要么用 `*` 通配，要么显式判存在。

### 那三次失败的真正原因：`PKG_MIRROR_HASH:=skip` 是一个会伪装成成功的值

诊断通路修好之后，**一次 42 分钟的运行**就给出了答案（用 `PREBUILD_PACKAGES` 把
shadowsocks-libev 提到最前面编，不必等到第 160 分钟）：

```
--- last 60 lines of logs/package/luci-app-ssr-plus/shadowsocks-libev/compile.txt ---
xzcat: /o/openwrt/dl/shadowsocks-libev-3.3.5.tar.xz: File format not recognized
tar: This does not look like a tar archive
tar: Exiting with failure status due to previous errors
make[2]: *** [Makefile:134: .../.prepared_a98f21d3020cd8...] Error 1
```

`dl/shadowsocks-libev-3.3.5.tar.xz` 里装的**不是归档，而是某个镜像 404 的响应体**。
一切的起点是我为修 `PKG_MIRROR_HASH` 不匹配而写的那行 `PKG_MIRROR_HASH:=skip`。

`skip` 在 OpenWrt 里是个**半成品值**。`scripts/download.pl` 开头是：

```perl
my $hash_cmd = hash_cmd();                        # 长度 4 → 返回 undef
$hash_cmd or ($file_hash eq "skip") or die ...    # 不 die，继续往下走
```

长度不是 32/64 的哈希拿不到 `hash_cmd`，而 `skip` 被特批放行。于是 download.pl
带着**空的 `hash_cmd`** 继续执行，后果有两层：

1. `if (-f $target/$filename) { $hash_cmd and do { ... exit 0 ... } }`
   —— "文件已存在且可用"这个**短路分支整个被跳过**，所以一个坏文件永远不会被换掉；
2. 它转去 OpenWrt 源码镜像找这个归档，而镜像上不可能有由第三方 git commit 生成的
   tarball：

   ```
   curl ... https://mirrors.tuna.../shadowsocks-libev-3.3.5.tar.xz
   curl: (22) The requested URL returned error: 404
   Download failed.
   ```

   404 的响应体被当成归档写进 `dl/`，下载阶段**报告成功**（download.pl 退出 0），
   `||` 后面的 git 回退链路根本没有机会运行。构建于是带着一个假归档继续走，
   直到 `Build/Prepare` 解包时才炸 —— 而那里只会说 "failed to build"。

**正确的修法是删掉整行，而不是改成 `skip`。** MIRROR_HASH 于是退回默认的 `x`，
download.pl 执行到那句守卫时**立刻 die**（`Cannot find appropriate hash command`），
回退链路这才真正生效：

```
download.pl ... "x" || ( dl_github_archive.py ... || ( git clone 固定 commit 并本地打包 ) )
```

用真实 `make download V=s` 验证过：删掉本地归档后重新下载，日志显示
`Checking out files from the git repository...` → `Packing checkout...`，
产出 1544928 字节、`tar -tf` 可读的归档；**没有任何镜像请求，也没有 404 响应体**。

`wrap_mirror` 的选择条件是
`$(if $(MIRROR),$(filter-out x,$(MIRROR_HASH)))` —— `x` 让它走纯 git 分支，
任何别的值（包括 `skip`）都会把它推到 download.pl 那条路上。

配套加了 `verify_cached_sources()`：对"git 源且没有任何可用哈希"的包，用 `tar -tf`
证明 `dl/` 里同名归档至少可读，读不了的直接删除（那个 153 字节的 404 响应体就是这么
清掉的）。它排在 `fix_mirror_hashes` 之后、`prefetch_and_toolchain` 之前，正是为了
赶在下载阶段之前把坏文件清干净。归档名以 `PKG_NAME` 开头（已对全部 8 个包核对，含写成
`$(PKG_SOURCE_SUBDIR).tar.xz` 的），所以用 `dl/<PKG_NAME>-*` 匹配。

**教训：“半关掉校验”比关掉更危险。** `skip` 让哈希比对消失，同时让 download.pl 的
"文件已存在"短路和失败退出**都失效** —— 每一步都报告成功，错误被推迟到很远的地方，
以一句与原因无关的话出现。宁可让工具**立刻死掉**（`x` 的效果），也不要给它一个
看似合理、实则破坏了它内部状态机的值。

### 结论

| 路径 | 结论 |
| --- | --- |
| Renode 全系统 | 平台能生成，**引导不进用户态**；且关键外设无法仿真 —— 对本项目无实用价值 |
| qemu-user + 真实 uci | **有效**，可验证首启脚本、uci 写入、守卫与幂等性；已抓到一个真实 bug |
| qemu-user + 静态链接的目标库 | **有效**，可直接调用真实 aarch64 代码（本次抓出 libnftnl 三处缺陷） |
| 宿主机 ucode 渲染模板 | **有效**，可逐字节比对模板改动前后的输出（本次抓出 firewall4 两处缺陷） |
| qemu-user + 动态链接 / netlink | **不可用** —— `DT_RELR` 与 `NETLINK_NETFILTER` 都不支持 |
| 真机 | **仍然必需** —— 无线起不起、5G 能否附着、风扇曲线、硬件卸载是否真的生效，只有真机能答 |


---

### 迁移时被调整或去掉的功能

改上游不只是换仓库地址——参考工程里有几块东西是绑在 MTK 私有分支上的，主线没有对应物。
逐条列出来，避免以后有人以为它们“忘了搬”：

| 参考工程功能 | 本工程 | 原因 |
| --- | --- | --- |
| MTWIFI 私有驱动补丁（`mtwifi-apcli-active-only`） | **去掉** | 补的是 MTK 私有 `mtwifi` 驱动。官方 H5000M 用主线 `mt7996e`（mac80211），没有这些代码路径。 |
| MTK HNAT 本地地址补丁（`mtk-hnat-local-dest`） | **去掉** | 同上：官方 `mediatek/filogic` 不带 HNAT offload。 |
| `luci-app-turboacc-mtk`（HNAT/SFE 面板） | **去掉** | 与上面两个补丁配套，开关的是 `/sys/kernel/debug/hnat/`，主线无此驱动。详见 [七.3](#3-无线网络加速--根因明确主线这个-soc-上做不了)。 |
| `luci-app-Airpifanctrl` | → `luci-app-h5000m-fancontrol` | 上游改名并重写（见下文）。 |
| `mwan3` 多 WAN | → `luci-app-h5000m-netmode` | 参考工程本身也已移除 mwan3。 |
| QModem / `luci-app-modem` + ModemManager | → `ddimension/wwand` | 上游换代（见下文）。 |
| **LuCI 主题** | **新增 `luci-theme-argon`** | 参考工程有而本工程初版漏了，刷出来是默认 bootstrap。见 [七.1](#1-主题没有更新--已修复)。 |
| **mt76 TXWI 缺陷** | **新增补丁**（本工程独有） | 上游未修复的 H5000M 无线缺陷，见 [七.2](#2-无线无法开启--已定位到上游未修复的-mt76-缺陷已内置修复)。 |
| `vlmcsd` + `luci-app-vlmcsd` | **去掉** | 已从 OpenWrt 官方 feeds 全部移除（packages / luci / routing / telephony / video 里都没有）。要保留需自行引入第三方 feed。 |
| AdGuardHome 走私有预编译 ipk + 版本降级 hack | **改用官方 feeds** | `adguardhome` 与 `luci-app-adguardhome` 现在都在主线 feeds 里，不再需要下载 ipk、也不再需要 Go 版本兼容补丁。 |
| MosDNS 的 Go 1.24 补丁、`v2dat` 清理、HomeProxy 回退源等 | **去掉** | 这些是针对 ImmortalWrt 24.10 特定版本组合的补丁；主线直接装上游包，`v2ray-geoip` / `v2ray-geosite` / `sing-box` / `kmod-nft-tproxy` 都已由官方 feeds 提供。 |
| Nikki-RS / OpenClash / MosDNS / HomeProxy | 保留为**可选**（默认关），从各自上游仓库克隆 | 它们从来不在官方 feeds 里 |

---

---

## 十二、上游对齐：让补丁不再腐烂

（本节是**工程侧**的说明；对应的 CI 门禁见 `docs/ci.md` 第六节。）

本工程在 mainline 之上叠了五处**上下文补丁**。它们不是"一次写好就不管"的资产：
每一处都断言上游某个文件在某个位置的形状，而 mainline 每天都在动。这一节记录
失效的形态、自动化的检查方式，以及重新生成补丁的实际步骤。

### 1. 五处补丁与它们依赖的上游

| 层 | 本仓库的文件 | 作用点 |
| --- | --- | --- |
| ① 内核 | `local-packages/nft-fullcone/`（独立包，不是补丁） | 注册 `NFT_NAT_FULLCONE` 表达式 |
| ② libnftnl | `libnftnl-patches/100-fullcone-expression.patch` | `NFTNL_EXPR_FULLCONE_*` 常量、`src/expr/fullcone.c` 的序列化/反序列化 |
| ③ nftables | `nftables-patches/100-fullcone-expression.patch` | `fullcone` 关键字：scanner / parser / 线性化 / 反线性化 / 语句名 |
| ④ firewall4 | `firewall4-patches/100-fullcone-support.patch` | 让 `option fullcone` 生成 `fullcone` 而不是 `masquerade` |
| ⑤ 设备树 / mt76 | `patches/0001-h5000m-userspace-fan-control.patch`、`patches/0002-h5000m-mt76-txwi-fix.patch`、`mt76-patches/100-mt7996-always-fill-txwi.patch` | 删掉三张与用户态抢 PWM 的 cooling map；补 mt76 的 TXWI 缺陷（`0002` 把 `mt76-patches/` 里那一份拷进包内） |

②③④ 是**包内补丁**（由 `install_nftables_patches()` 拷进 `package/*/patches/`，
再由 OpenWrt 用 `patch(1)` 打），⑤ 是**树补丁**（由 `apply_patches()` 用
`git apply` 打）。两条路径的判定口径不同，检查脚本也分别照它们的口径来。

### 2. 四种失效形态，以及为什么后三种更贵

**形态 A：上下文对不上。** `patch` 报 `FAILED`。吵闹、但诚实 —— 构建在 2–3 小时
后变红，翻日志能找到是哪个包的哪个 hunk。

**形态 B：上游自己加了同一段代码。** `patch` 看到自己的 `+` 行已在目标文件里，
判定 `Reversed (or previously applied)`，把**整个 hunk 丢掉**。补丁"打上了"，
构建继续往前跑，故障推迟到很远的地方以一句与原因无关的话出现。

形态 B 在本仓库真实发生过，值得完整写下来：

* 上游 libnftnl 1.3.2 在 `include/libnftnl/expr.h` 里加了 `nftnl_expr_set_imm`
  的声明；
* 本仓库的 libnftnl 补丁第 1 个 hunk 加的正是**同一行**，于是它被判为"已应用"；
* 更麻烦的是第 2 个 hunk 与它同处一个文件、共用一个 `@@` 语境，实战中很容易连带
  一起被跳过 —— 而第 2 个 hunk 里装着 `NFTNL_EXPR_FULLCONE_*` 的定义；
* 结果是 nftables 编译时才失败：`'NFTNL_EXPR_FULLCONE_FLAGS' undeclared`。

这就是 `scripts/verify-upstream-integration.sh` 存在的理由，也是它把
`Reversed (or previously applied)` 单独识别、单独归因的原因。

**形态 C：补丁是对的，但根本没有被装上。** 这一种最安静：`patch(1)` 没有任何机会
报错，因为它压根没运行。

2026-10-12 落进 mainline 的 `556dc4525b`（"nftables: update to version 1.1.7"）把
上游自己那 4 个构建补丁上游化之后删掉了本地副本：

```
removed  package/network/utils/nftables/patches/000-build-fix-configure-with-non-bash-shell.patch
removed  package/network/utils/nftables/patches/001-build-simplify-the-instantiation-of-nftversion-h.patch
removed  package/network/utils/nftables/patches/002-build-generate-build-time-stamp-once-at-configure.patch
removed  package/network/utils/nftables/patches/003-build-support-SOURCE_DATE_EPOCH-for-build-time-stamp.patch
```

（这个提交的作者日期是 9/18、合并进 main 是 10/12。GitHub 的 `commits?path=`
按作者日期返回，所以只查那个接口会把它读成"9/18 就删了"，结论正好错两周。）

空目录在 git 里不留痕迹，`package/network/utils/nftables/patches/` 随之消失。而
`install_nftables_patches()` 当时的第一行是：

```sh
[ -d "$dir" ] || { warn "No nftables patches directory"; return 0; }
```

它拿**上游自己的**目录当成了"要不要装我们补丁"的开关。目录一没，②③④ 三层补丁
**一个都没装**，只留一条警告 —— 而这三层恰好就是"让 nft 认识 fullcone"和"让
firewall4 真的发出它"的全部。

后果出现在 `v1.1.9` 的构建（run `38974323448`）：它自己第 21 步的运行时校验把它
抓了出来。逐层看是这样（摘录）：

```
=== layer 1: kernel module ===
OK    nft_fullcone.ko was built
=== layer 2+3: libnftnl and nftables userspace ===
OK    libnftnl resolves expr_ops_fullcone (no dangling symbol)
OK    the nftables scanner knows the fullcone keyword
=== layer 4: firewall4 ===
FAIL  firewall4 accepts fullcone in its parse_defaults whitelist
FAIL  zone-masq.uc emits fullcone instead of masquerade
FAIL  ruleset.uc adds the prerouting fullcone rules
结论：3 项未通过
```

第 2+3 层那两条 `OK` 是**构建缓存**喂出来的（缓存里还留着 9/28 那次已打补丁的
nftables 1.1.7 源码树），不是本次真的装上了：那几条断言读的是 `build_dir`，缓存
能骗过它们。真正没被缓存盖住的是 firewall4，于是它成了第一个喊出来的。

时间线也值得记：`9/28`、`10/5`、`10/12` 三次周构建的日志里都有
`installed firewall4 / libnftnl / nftables patch` 各一条（10/12 那次跑在
11:36 UTC，早于当天那次上游合并），所以**发布出去的周构建产物是干净的，
`v1.1.9` 是唯一受害者**。

修法见 `install_nftables_patches()`：前提换成包本身（nftables 的 `Makefile` 在
不在），`patches/` 用 `mkdir -p` 建；三层任一为空即 `die`。防复发的门禁加在
`--self-test` 里 —— 它复刻"只有 `Makefile`、没有 `patches/`"的上游形态，跑
`local-build.sh` 里的**真函数**，要求三层都落进目标目录，并要求少一层时拒绝构建。
自检取的是真函数而不是复制一份判断逻辑：复制品会随实现一起漂移，而这类故障要防的
恰恰是实现本身。

**形态 D：打得进去、也真的打上了，但打完编不过。** 这一种同样安静，而且它可以
在 A/B/C 全部通过之后才出现 —— 补丁的上下文一行不差，`patch` 报 OK，dry-run
也报 OK，唯一会说话的是编译器。

`v1.1.10` 的构建就是这么失败的（run `38984193085`，安装器修好后的第一轮构建，
也就是说三层补丁第一次真的被装上、真的被编译）：

```
expr/fullcone.c:161:27: error: initialization of
  'int (*)(struct nftnl_expr *, uint16_t, const void *, uint32_t, uint32_t)'
from incompatible pointer type
  'int (*)(struct nftnl_expr *, uint16_t, const void *, uint32_t)'
  161 |         .set            = nftnl_expr_fullcone_set,
ERROR: package/libs/libnftnl failed to build.
```

上游 libnftnl 1.3.2 给 `struct expr_ops.set` 加了第 5 个参数
（`include/expr_ops.h:22`，`uint32_t byteorder`，就是 `set_imm` 那一支的字节序），
而补丁里 `fullcone.c` 的 `set` 还是 4 个参数。C 层面的这类不匹配与架构无关，
却要等到 75 分钟的固件构建跑到 libnftnl 才现形 —— 所以 `--compile` 把它挪到
门禁里（见下一节）。

### 3. 自动化检查

```sh
scripts/verify-upstream-integration.sh             # 对着 mainline 当前 head 全量核
scripts/verify-upstream-integration.sh --self-test  # 离线，证明检测器本身还能抓
scripts/verify-upstream-integration.sh --ref <sha>  # 对着指定 revision 核
scripts/verify-upstream-integration.sh --compile    # 上面这些再加一步：把两层真编一遍
scripts/verify-upstream-integration.sh --ebpf-config # 再加一步：把 feed 的 ebpf 段喂给核心解析
```

它做四件事：读 mainline 的包 Makefile 决定"这次构建会用哪个版本"→ 取那一份源码
（nftables / libnftnl 用官方 tarball，**并用上游 `PKG_HASH` 校验下载的就是构建
对象**；firewall4 / mt76 取 `PKG_SOURCE_VERSION` 的快照）→ `patch -p1 -F0
--dry-run --forward` 逐条试（`-F0` 表示**不允许 fuzz**：fuzz 命中意味着补丁打进去
了但落点靠猜）→ 核对 Nikki-RS 的四处锚点与 `clash-rs` 钉住版本的五个资产哈希。

退出码刻意分成 `1`（漂移）与 `2`（没能验证）：网络故障与补丁失效必须在日志里
长得不一样，否则一次代理抖动会被读成"补丁坏了"。

`--self-test` 离线跑两组用例，都不联网。**判定器**那组证明"适用 / 上下文对不上 /
已被上游应用"三种形态仍被如实区分；**安装器**那组（形态 C 的防复发）把上游
"只有 `Makefile`、没有 `patches/`"的目录形态复刻出来，跑 `local-build.sh` 里的真
`install_nftables_patches()`，要求 ②③④ 三层都落进目标目录，并要求本仓库自己少
一层补丁时**拒绝构建**。两组都只在"门禁本身坏了"时失败。

`--compile` 是形态 D（打得上、编不过）的答案：补丁打完之后，用宿主 gcc 把
libnftnl 与 nftables **按固件自己用的那套 configure 参数**（照抄 openwrt 的两个包
Makefile）真编一遍。两点容易忽略：nftables 那一层必须对着**打过补丁的** libnftnl
编（`NFTNL_EXPR_FULLCONE_*` 定义在它的头文件里），所以先 `make install` 进一个
prefix 再用 `PKG_CONFIG_PATH` 指过去；flex/bison 是硬依赖，因为补丁改的是
`src/scanner.l` 与 `src/parser_bison.y`，打完它们的 mtime 比 tarball 里预生成的
`.c` 新，make 必然重新生成解析器（固件那次构建同样走了这一步，顺带把语法也查了）。
缺件时报 `2` 而不是 `0`：要求了编译却因缺件静默跳过，正是门禁最不想制造的假通过。
代价很小 —— 实测 CI 上"核对 + 编译"这一步 37 秒，整轮 54 秒，而它换掉的是
75 分钟一轮的固件构建盲试。

`--ebpf-config` 补的是"钉住哪个版本"之外的另一半：**那个版本听不听得懂 feed 说的话。**
光核锚点与资产哈希，挡得住"钉错版本"和"资产被换"，挡不住"feed 给 eBPF 加了新字段、
而钉住的核心不认识它" —— 因为 clash-rs 默认**静默忽略**未知字段（它自己的 `--help`
就写着：为了让别的客户端共享的配置也能加载），设备上的表现是"配了但不生效"，不是
报错。这一节把 feed 的 `nikki-rs/files/ucode/mixin.uc` 里那段
`config['ebpf'] = { ... }` 解析成字段名（当前 19 个，含 `lan.proxy-src-macs`），
生成一份只有字段名、没有真实取值的 `config.yaml`，喂给钉住的 x86_64-musl 核心跑
`-t -f … --strict-config`。

三个设计要点，缺一个这道检查就会骗人：

- **执行之前先对哈希。** 它在 CI 里跑一个下载来的第三方二进制，所以先要求
  `sha256sum` 等于 `pin_clash_rs()` 里写死的值，对不上就不执行。
- **`enable: false`。** 值不按 feed 原样给：这道检查只问字段名认不认识，而
  `enable: true` 会连带触发端口/MAC 之类的取值校验 —— 那是另一件事，也是假漂移的
  来源（和 `--compile` 里"缺失即报 2"是同一个思路：别让无关原因伪装成结论）。
- **反向对照。** 同一份配置再塞一个编造字段，要求 strict 模式**拒绝**它。否则万一
  `--strict-config` 没生效，这道检查会永远通过 —— 永远通过的检查比没有检查更糟。

字段是从 feed 的源码里**抓**的，不是在本仓库抄一份清单：feed 加字段的那一天，这道
检查要么报"核心不认识 X"，要么自动跟着通过，而不会因为清单过期而沉默。

### 4. 本轮对齐的实测结果（`openwrt/openwrt@99426e4`）

主线从 `0f8cceb` 走到 `99426e4` 时，`nftables` 与 `libnftnl` 都升了版，两层用户态
补丁因此**同时失效**——这正是 `configs/upstream.env` 里那个 pin 必须前移的原因
（按 1.1.7 重生成的补丁打不到 1.1.6 上）。重生成后的实测：

| 包 | 上游在 `99426e4` 的版本 | 结论 |
| --- | --- | --- |
| nftables | `1.1.7`（`PKG_HASH` 校验一致） | 补丁 `patch -F0` 与 `git apply --check` 均 exit 0，无 fuzz |
| libnftnl | `1.3.2`（`PKG_HASH` 校验一致） | 同上；已不再声明上游已有的 `nftnl_expr_set_imm` |
| firewall4 | `b6e5157527d361f99ad52eaa6da273cb0f2dfd59` | exit 0 |
| mt76 | `467ae2e3f190baf737e15e318906da0dc7d0ab91` | exit 0，无 offset |
| openwrt 树 | `99426e4` | `patches/0001`、`patches/0002` 均 `git apply --check` exit 0 |
| Nikki-RS | `CHKayanami/OpenWrt-nikki-rs@main` | 四处锚点都在，且都还没有被上游自己补上 |
| clash-rs | `v0.20.23-alpha`（2026-10-24 由 `v0.20.10-alpha` 升上来） | 五个架构的资产都还在，sha256 与 `pin_clash_rs()` 逐条一致；Linux 目标的构建矩阵仍是 `extra-features: "jemallocator,ebpf"` |

同一套补丁对 `e1bd479b`（main 在这轮对齐期间又前进的一个 revision）同样全部通过
—— 那两个 revision 的 `nftables` / `libnftnl` 版本与 `firewall4` / `mt76` 的
`PKG_SOURCE_VERSION` 都相同，所以这是预期结果，而不是巧合。

### 4.1 2026-11-17 再次对齐：`99426e4` → `058da17`（中间 1074 个上游提交）

`latest` 模式本来就每周跟随 main 的 head，所以**产物的内容一直是最新的**；落后的是
`--pinned` 那条可复现线所指向的基线。这轮同步先回答"上游到底动了什么、哪些会碰到我们
的补丁"，再决定基线推到哪。

| 关注点 | 旧 pin `99426e4` | 这次核对的 `main` / 构建用时 | 结论 |
| --- | --- | --- | --- |
| nftables | `1.1.7-r1` | `1.1.7-r1`（`393efd7` 的 main） | **没变**，两层用户态补丁逐字节照旧 |
| libnftnl | `1.3.2-r1` | `1.3.2-r1` | **没变** |
| firewall4 | 源码 `b6e5157` | 源码 `3722ead`（"firewall4: update to Git HEAD (2026-11-08)"） | **变了**，所以要重验 `firewall4-patches/100-fullcone-support.patch` |
| kernel | 6.18.60 | 6.18.60（`LINUX_VERSION-6.18 = .60`） | **没变** |
| mediatek 目标 | `KERNEL_PATCHVER=6.18` | 同上 | 没变 |

`firewall4` 是唯一需要动手的地方，而它恰好有三种可能的结果，所以按证据分两步走：

1. 本地对着上游那份源码（`3722ead` 的 `templates/ruleset.uc`、`templates/zone-masq.uc`、
   `ucode/fw4.uc`）跑 `git apply --check` —— **通过**，不需要重生成；
2. 更硬的证据是 2026-11-16 那次定时构建：它构建的 revision 是
   `058da17df29908b0b77099fb522823723c385a5e`，已经包含 firewall4 的那次更新，
   而它带着这个补丁跑满了整条发布链（镜像 + apk 仓库 + attest + release + Pages）。

所以基线取 `058da17`：它同时满足"补丁对齐"和"整条构建真的过了"这两件事，而 main 今天
的 head（`393efd7d74ce`，2026-11-16 22:51 UTC）还没有构建证据，等下一次定时构建再去认。

还有一条这一轮才发现的自身缺陷，记在这里而不是藏进提交里：滚动发布的 tag 形状是
`v<版本>-r<revision>`，而解析"项目版本"用的是 `git describe --tags --match 'v[0-9]*'`，
于是**上一次滚动发布自己的 tag 被当成了下一个版本号**，三次构建滚成
`v1.2.0-r706052b` → `v1.2.0-r706052b-rdd72c4c` → `v1.2.0-r706052b-r058da17`，
`BUILD-INFO.txt` 里写着 `project_version=1.2.0-r706052b`。现在解析只认里程碑 tag
（`^v[0-9]+\.[0-9]+\.[0-9]+$`），滚动 tag 不再能回流成版本号。

nftables 那一层为什么会断，是一个值得记住的例子：1.1.7 给 `src/scanner.l` 里的
NAT 关键字规则加了 `<*>` 起始条件前缀，于是老补丁的上下文行不再匹配。**另外十二
个 hunk 全都照常应用** —— 这正是形态 A 里最难查的那一类。

形态 C 那次之后又对着 `22aa500`（`v1.1.9` 构建实际解析到的版本，核这一遍时也是
main 的 head）重新走了一遍全量：nftables 1.1.7 与 libnftnl 1.3.2 两层补丁
`patch -F0` 与 `git apply --check` 均 exit 0 且无 fuzz，`patches/0001`、`0002`
同样通过，Nikki-RS 四处锚点都在，`clash-rs` 五个资产哈希逐条一致。也就是说补丁
内容一直是对的 —— `v1.1.9` 缺的只是"没被装上"这一步。

### 4.2 2026-11-23 例行核对：`058da17` → main `14a07b7`（108 个上游提交）

这轮只做了核对，**没有把 pin 往前推**：patch 那一半有证据，全量构建那一半没有。

| 关注点 | `058da17` | 这次核对的 main `14a07b7` | 结论 |
| --- | --- | --- | --- |
| nftables / libnftnl | `1.1.7` / `1.3.2` | 同 | **没变**，两层用户态补丁逐字节照旧 |
| firewall4 | 源码 `3722ead` | 同 | **没变**，`firewall4-patches/100-fullcone-support.patch` 不用重生成 |
| kernel | 6.18.60 | 6.18.64（`f7d14dc28` → `a5383abb3` → `75fde714f`） | 变了，**ABI 会跟着变** |
| 工具链 | gcc 14 默认 | gcc 15 默认（`fd3b9d467`） | 变了；用户态四层与内核模块已在容器里用 gcc 15 真编过（见 4.2.1） |
| `netfilter.mk` | — | 新增 `kmod-nf-xtables`、`*_LEGACY` 符号，`kmod-ipt-*` / `kmod-nft-compat` 改为依赖它 | 加法式改动，kconfig 自己会带上新依赖 |
| mediatek 目标 | — | 只动 `mt7981` / `mt7986` 的 DTS 与 base-files | `mt7987a-hiveton-h5000m.dts` 与 `patches/` 两个 hunk 未被触碰 |

机器判据（`scripts/verify-upstream-integration.sh --ref 14a07b7`）：nftables、libnftnl、
firewall4、mt76 四层补丁全部 `git apply --check` 通过，`patches/0001`、`0002` 通过，
Nikki-RS 四处锚点与 `clash-rs` 五个资产哈希全部一致。也就是说**真到了要推 pin 的那一天，
补丁这一层已经就绪**；缺的只是整条发布链真的跑一次，而补丁与工具链的适配已在 4.2.1 里核过。

#### 4.2.1 同一 revision 在 Linux 容器里的"真打了 + 真编过"

Git Bash 里 firewall4 与 mt76 这两层只能给退出码 2：两份快照里有 `fw3 -> fw4`、
`mt7662.bin -> mt7662_firmware_e3_v2.3.bin` 这样的符号链接，Windows 的 `tar` 建不了
链接，解出来的树缺文件 —— 而缺文件会让 `git apply --check` 报"补丁打不上"，看着像漂移。
所以同一套检查在 Linux 容器里又跑了一遍，并把 `--compile` 打开（它会真的打补丁并编译）：

```sh
docker run --rm -v "$PWD":/repo -w /repo debian:bookworm-slim bash -c \
  'apt-get update -qq && apt-get install -y -qq git python3 curl xz-utils patch \
     build-essential pkg-config libmnl-dev libjansson-dev && \
   bash scripts/verify-upstream-integration.sh --ref 14a07b78e9ac9d604547533550e6aa41955ac588 --compile .'
```

| 容器 | 结果 |
| --- | --- |
| `debian:bookworm-slim`（gcc 12） | 四层补丁全部 `git apply --check` 通过，`patches/0001`、`0002` 通过，Nikki-RS / `clash-rs` 全绿，退出码 **0**；`libnftnl 1.3.2` 与 `nftables 1.1.7` 真打了补丁并编译通过 |
| `gcc:15`（GCC 15.3.0） | 同上，退出码 **0** —— gcc 15 的默认切换不影响这四层 |

也就是说"firewall4 / mt76 两层判不了"只是宿主能力问题，不是补丁问题；上面那张表里
"gcc 15 是唯一 dry-run 挡不住的改动"这一格，用户态那一半已经被堵上。

内核模块那一半（`local-packages/nft-fullcone`，仓库里唯一的 C 代码）单独核了一遍：
`src/Makefile` 带着 `ccflags-y += -Werror -Wall`，gcc 15 只要多一条警告就是硬失败。

```sh
# 一棵 6.18.64 的树就够，modules_prepare 不需要整编内核
./scripts/config -e NF_CONNTRACK -e NF_CONNTRACK_EVENTS -e NF_NAT -e NF_TABLES -e IPV6
make olddefconfig && make -j"$(nproc)" modules_prepare
make M=<nft-fullcone/src> CONFIG_NFT_FULLCONE=m modules
```

`nf_nat_fullcone.o`、`nft_ext_fullcone.o`、`nft_fullcone.o` 在 **gcc 15.3.0 + 6.18.64** 下
全部干净编译；最后 `modpost` 会报一串 `ERROR: modpost: "nft_register_expr" … undefined!`，
那是 `modules_prepare` 没有 `Module.symvers` 的必然结果，不是代码问题（要消掉得整编内核）。

这一步顺手暴露了一个**隐式依赖**，已经修掉：`include/net/netfilter/nf_conntrack_ecache.h`
把 `struct nf_ct_event_notifier` 与 `nf_conntrack_register_notifier()` /
`nf_conntrack_unregister_notifier()` 全放在 `#ifdef CONFIG_NF_CONNTRACK_EVENTS` 里
（`#else` 分支是空实现），而 `nft_ext_fullcone.c` 三样都用。少了这个符号报的是：

```
nft_ext_fullcone.c:153:34: error: invalid use of undefined type 'struct nf_ct_event_notifier'
nft_ext_fullcone.c:161:25: error: implicit declaration of function 'nf_conntrack_register_notifier'
cc1: all warnings being treated as errors
```

它今天是**被别的包顺带打开的**（`kmod-nf-conntrack-netlink` 的
`KCONFIG:=CONFIG_NF_CT_NETLINK CONFIG_NF_CONNTRACK_EVENTS=y …`），离"某次配置瘦身就不编"
只差一步，而症状会指着 fullcone。所以 `local-packages/nft-fullcone/Makefile` 的 `KCONFIG`
现在写成 `CONFIG_NFT_FULLCONE CONFIG_NF_CONNTRACK_EVENTS=y`（与上游同一写法），元数据里能
看到 `Kernel-Config: CONFIG_NFT_FULLCONE CONFIG_NF_CONNTRACK_EVENTS=y`。

配置这一层也在 `14a07b7` 上跑了一次（裸树 + 基础 feeds + 本仓库 `local-packages/`，
不是完整 15 步流程）：`make defconfig` 退出码 0，没有任何
`WARNING: Makefile '…' has a dependency on … which does not exist` 指向本仓库自己的
Makefile，并且 `kmod-ip6tables`、`kmod-ip6tables-extra`、`kmod-ipt-nat6`、`kmod-nf-nat6`、
`kmod-ip6-tunnel`、`kmod-ipt-ipset`、`kmod-nf-xtables`、`kmod-nft-fullcone`、`firewall4`、
`nftables-json`、`ip6tables-nft`、`ip6tables-mod-nat`、`ipset`、`dnsmasq-full` 全在
`tmp/.packageinfo` 里 —— `netfilter.mk` 的那次重写没有弄丢我们任何一个 kmod 名字。

最后把"6.18.60 → 6.18.64 会不会脏了构建缓存"也查清了：**不会**，缓存的 tag 只按配置
哈希命名，不需要带上内核小版本，因为上游自己的产物路径就是版本化的：

- `include/kernel.mk:47` `LINUX_DIR ?= $(KERNEL_BUILD_DIR)/linux-$(LINUX_VERSION)` —— 内核目录名带版本
- `include/kernel.mk:206` `$(STAMP_BUILT): $(LINUX_DIR)/.config` —— 内核 stamp 依赖树内 `.config`
- `package/kernel/linux/Makefile:30` `STAMP_BUILT:=$(STAMP_BUILT)_$(shell $(SCRIPT_DIR)/kconfig.pl $(LINUX_DIR)/.config | $(MKHASH) md5)` —— kmod stamp 名字里带内核配置哈希

版本一变，`linux-6.18.60` 这个目录不再被引用、kmod 的 stamp 名字跟着 `.config` 变，
内核与 kmod 会自己重编；缓存里留下来的只是"确实没变"的那些包。

所以这一轮的结论是「`058da17` 可以推，但推的目标已经不是 `14a07b7`」—— 写这段时 main
已经走到 `ce245c8`，而 `latest` 线编的就是它。后面的 4.3 记录了
那次推 pin 的完整证据。

这轮顺手修的三处**自身缺陷**（前两处在 `scripts/local-build.sh`，第三处在
`local-packages/nft-fullcone/Makefile`）：

1. `normalize_source_mtimes` 原来对每个文件各起一次 `sha1sum` + `cut`（约 10^5 次
   fork，Windows 上实测 1500 个文件 12.9 s），改成每 64 个文件一次 `sha1sum`，
   并按参数顺序取路径（不再从输出行里反解路径 —— MSYS 的 `sha1sum` 打的是
   `hash *file`，反解会悄悄 `touch` 到不存在的路径）；同一批实测 3.6 s。
2. `build_apk_repository` / `collect_artifacts` 原来是 `find -exec cp -f {} dir/ \;`，
   几千个小文件就是几千次 fork，改为 `cp -f -t dir` 批量（busybox 不支持 `-t`
   时回落到逐文件）。
3. `nft-fullcone` 的 `KCONFIG` 现在显式写着 `CONFIG_NF_CONNTRACK_EVENTS=y`。这个
   符号原来是别的包顺带打开的，而模块源码三处都用它（见 4.2.1）—— 属于"能编过纯属
   运气"，一旦依赖链变了，报错会指向 fullcone 而不是缺失的符号。

#### 4.2.2 整条配置链在容器里实测，以及 `feeds install` 的一个静默降级

上面 4.2.1 只跑了 `make defconfig`。为了让"流程本身"也过一次，2026-11-23 在
`debian:bookworm-slim` 里把仓库脚本整条跑通：

```
docker run --rm -v "$PWD":/src:ro -v h5000m-e2e:/work debian:bookworm-slim bash -s
  # 装 git python3 python3-setuptools gawk gettext unzip wget curl rsync zstd
  #   patch bison flex gperf build-essential pkg-config libncurses-dev
  #   libssl-dev libelf-dev libgmp-dev
  # 以非 root 用户 builder 复制工作树，然后：
  THREADS=4 bash scripts/local-build.sh --config-only
```

结果 `SCRIPT-EXIT=0`：`Source at 14a07b7`，`Verified 123 emitted package names
 exist upstream`、`Verified all emitted packages survived defconfig`、
`Verified 32 required packages and target profile hiveton_h5000m`、
`Warning audit: 0 of ours`，`artifacts/enabled-packages.txt` 375 个符号。
产出的 `.config`（8752 行）逐项断言通过：`CCACHE=y`、`KERNEL_CGROUPS=y`、
`KERNEL_CGROUP_BPF=y`、`KERNEL_DEBUG_INFO_BTF=y`、`DEBUG_INFO_REDUCED=n`、
`LUCI_LANG_zh_Hans=y`、`FEED_wwand=m`、`luci-app-ssr-plus=m`、
`kmod-nft-fullcone=y`、`h5000m-integration=y`、`luci-app-h5000m-accel=y`、
`dnsmasq-full=y`、`firewall4=y`、`TARGET_…_DEVICE_hiveton_h5000m=y`。

这一跑挖出一个**静默降级**，是这轮最有价值的一个发现：

- `./scripts/feeds install -a` 内部会调用 `make prepare-tmpinfo`，而这一步依赖
  host prereq 门（`include/toplevel.mk:106`）。门没过时 —— 这次是缺少
  `python3-distutils`（`include/prereq-build.mk:209` 只对 Python < 3.12 要求）——
  feeds install **不退出**：`Cannot open './tmp/.packageinfo'` 之后它照样安装
  每个包，每遇到一个依赖打一行 `WARNING: No feed for package 'libc' found`
  （实测 16 691 行），最后 **退出码 0**。
- 后果不是报错，而是同一份 `configs/h5000m.config` 生成一份**依赖信息全丢**的包
  索引，`defconfig` 出来的镜像和预期的不是同一份，而脚本里
  `|| die "feeds install failed"` 永远不会触发。
- 于是 `prepare_feeds()` 现在做两件事：开头先调 `prepare_config_stage`（该函数自带
  `CONFIG_ONLY`/`PREPARE_ONLY` 守卫，轻量主机不必为了查包名装整套编译器；真构建
  仍走真门），装完之后调新的 `verify_package_index` —— `tmp/.packageinfo` 不存在或
  少于 100 个包就 `die` 并指向 `make prereq`。
- `scripts/check-deps.sh` 补上同一条探针（照上游写法真跑 `from distutils import util`），
  缺了同时算进 `full` 与 `config` 两档。`command -v` 看不见这种缺，CI 的
  `ubuntu-24.04` 是 Python 3.12 也不会报 —— 只有真正跑过 bookworm 才会遇到。

顺带确认：`feeds install` 那 1.6 万行警告之外，只有 2 条 `WARNING: Makefile` 属于
上游 wwand feed 自己的包（`rmnet-nss` 依赖 `kmod-qca-nss-drv`、`wwand-ims` 依赖
`strongswan-mod-eap-aka`/`-p-cscf`/`libsimaka`），与 `ENABLE_WWAND` 默认集合无关，
`audit_own_warnings` 把它们正确归到"上游 feed"而不是"我们的"。

### 4.3 2026-11-24 推 pin：`058da17` → `ce245c8`

`14a07b7` 的核对还没写完，main 就已经过了它（`14a07b7` → `ce245c8`，后者是
`ipq806x: refresh patches`，2026-11-23T22:02:46Z）。所以推 pin 的目标直接取当时的
head：`ce245c873917cfbb412244dad80e395effed3167`（快照标签 `r0-ce245c8`）。

证据来自 CI run **45307537181**（在 `28ae754` 上以 `pinned=false` 手工派发，走的是
`latest` 线）。`BUILD-INFO.txt` 证明编的就是这一棵：

| 字段 | 值 |
| --- | --- |
| `openwrt_revision` | `ce245c873917cfbb412244dad80e395effed3167` |
| `openwrt_version_code` | `r0-ce245c8` |
| `project_version` | `1.3.0` |
| `upstream_track` | `latest` |

同一个 run 里以下步骤全是 success，没有一步 skip：镜像内的 fullcone 链、代理栈依赖、
「本仓库自己够不够前端用」、构建告警审计；apk 仓库已发到 Pages（281.2 MB），设备脚本
测试也在**那一次构建出来的 rootfs** 上跑过（真 `uci` + qemu-user）。产物：
`H5000M-mainline-openwrt` 160.7 MB、`apk-repo` 281.2 MB。

**发布那段是故意没跑的。**`publish_release=false`，否则 `1.3.0` 已发布的产物会被换成另
一棵树的固件 —— 同一个版本号下换内容是比「没发布」更糟的事。publish 步骤与上游
revision 无关，上一次绿是 run 45189136209。所以本次按「镜像 + apk 仓库」两段门禁记
账，publish 沿用已有证据。

**一次 bump 的代价，实测**：整个 job 202.3 min，其中 `Build` 170.5 min；`Install build
dependencies` 14.5 min；`Save build cache to GitHub Packages` 8.8 min。同一个 job 在
revision 不变时 `Build` 只要 20.4 min —— 这不属于“拖慢编译的缺陷”，而是缓存的固有
代价：toolchain / dl / ccache / build cache 的 key 全部按 revision 命名，上游一动就是一次
全量重编。这也是「同一天重跑很快、每周构建很慢」的真正原因。

顺手把“推 pin 必须先改文件”这个死锁去掉了（`058da17` 时代只能改完文件再看 CI）：
`OPENWRT_PINNED_REVISION` / `OPENWRT_PINNED_SNAPSHOT` 现在写成 `${VAR:-默认值}`，
候选 sha 可以先用 `scripts/local-build.sh --revision <sha>`（或 CI 的仓库变量
`OPENWRT_PINNED_REVISION` + `pinned=true`）完整编一遍，过了再写回文件。

#### 4.3.1 推上之后那一趟：57 分钟，其中 `Build` 12.4 分钟

pin 改成 `ce245c8` 并合入（`ab13f1a`）后，又派发了一趟 `{"pinned":"true",
"publish_release":"false","build_repo":true}` 的 run **45337990913**，全部绿。它的
`BUILD-INFO.txt` 正好把新机制钉住：

```
upstream_track=pinned
openwrt_revision=ce245c873917cfbb412244dad80e395effed3167
openwrt_revision_source=caller
openwrt_version_code=r0-ce245c8
project_version=1.3.0
```

`openwrt_revision_source=caller` 是关键：revision 是 `Resolve the upstream revision`
解析后**传给**构建的，`local-build.sh` 没有再去 `git ls-remote` 自己取一次头部 ——
缓存 key 与实际编译对象从此说的是同一个 commit。`r0-ce245c8` 也留住了，因为标签
前七位与 revision 一致，`write_build_info()` 的守卫放行。

时间分布（job 57.1 min）：`Install build dependencies` 11.4、
`Restore build cache from GitHub Packages` 17.4、`Build` **12.4**、
`Save build cache to GitHub Packages` 9.1、`Free disk space` 3.0，其余都在 1.3 以内。
对比 4.3 里冷启动那次 `Build` 170.5 min：同一个 revision 的缓存 key 已经在 45307537181
里存过，所以这里直接命中。**结论是一条预算而不是一个缺陷**：bump 一次要付一次全量
（≈170 min），之后这个 revision 的每一次构建都在 15 min 量级。

按预期跳过的步骤：`Save download cache` / `Save ccache` / `Save toolchain`（命中即不存）、
`Diagnose a failed build`、`Upload build logs on failure`、`Attest …`、`Publish release`。
产物：`H5000M-mainline-openwrt` 160.1 MB、`apk-repo` 281.2 MB、`github-pages` 281.2 MB。

非 `Build` 里最贵的是**恢复**构建缓存那 17.4 min。它买的是“12.4 min 而不是 170 min”，
所以不去动它；但这是这条流水线上下一个会先涨起来的地方。

### 4.4 2026-11-24 再推一次 pin：`ce245c8` → `727d8d2`

`ce245c8` 之后上游又走了 11 个 commit（head
`727d8d2f8e5b19a2121e2cf05824e9e5cac35310`，快照标签 `r0-727d8d2`）。按 4.3 的规则，
先编一次再记：

- run **45436214328**（`pinned=false`，即走 `latest` 线，`694667a`）编的就是 `727d8d2`：
  `openwrt_revision=727d8d2f8e5b19a2121e2cf05824e9e5cac35310`、
  `openwrt_version_code=r0-727d8d2`、`upstream_track=latest`。
- 全绿：`Verify the fullcone chain …`、`Verify the proxy stack dependencies …`、
  `Verify the built repository can satisfy every frontend on its own`、
  `Audit build warnings`、`Attest the firmware and the apk repository`、`Publish release`，
  以及 `设备脚本测试`（真实 `uci`，qemu-user）对同一份 rootfs 全绿。
- 这 11 个 commit 全是 realtek / airoha / starfive 的目标改动，外加一个 ppp
  `options.pptp` 的修正；**没有** mediatek 目标文件、**没有** `package/kernel/mt76`，
  所以本工程带的两个补丁（`0001-h5000m-userspace-fan-control.patch`、
  `0002-h5000m-mt76-txwi-fix.patch`）一行没改就贴上了。

代价，这次推翻 4.3 的结论：job 41.8 min，`Build` **12.9 min**，`Restore build cache`
9.5 min —— 构建缓存按配置打 key 且带 `restore-keys` 回退，所以换 revision 不会再赔
一次全量。4.3 里那次 `Build` 170 min 是缓存未命中的成本，不是换 revision 的固有成本。

于是 `configs/upstream.env` 两行同时改：revision → `727d8d2f8e5b…`，标签 → `r0-727d8d2`。

这一对的一致性以前只有一个**运行期且只 warn** 的守卫（`scripts/local-build.sh:4049`），
所以只改一行会被静默放过，产物盖的是从树里推出来的版本号，而那行 warn 埋在 40 分钟的
构建日志里。现在由 `checks.yml::check` 的
`The pinned upstream revision and its label agree` 步骤静态断言：revision 必须是 40 位小写
十六进制，标签必须含其前 7 位；在 `仓库与主机检查` 里分钟级失败。

### 4.5 2026-11-25 发布 1.4.0，pin 跟着走到 fb742de8

发版这条路以前没写下来，值得记：Release PR 合并后 release-please 打 `v1.4.0`
标签，然后执行 `gh workflow run build.yml --ref v1.4.0`（`release-please.yml:266`）。
**这个 dispatch 不带任何 input**，所以 `pinned` 取默认 `false`，`Resolve the upstream
revision` 走的是 `git ls-remote … refs/heads/main` 的当前头——也就是说
**一次发布构建钉的是「发版那一刻的上游头」，不是 `configs/upstream.env` 里的 pin**。
实测这次发到 `fb742de8e5126809fddf16fa2b5e82b016be0edb`（内核 6.18.64，ABI
`ac7024928df204cd6201adcbc2974cb5`），产物的 `BUILD-INFO.txt` 老老实实写着
`upstream_track=latest`、`openwrt_revision=fb742de8…`。

由此得出一条必须遵守的规则：**发布构建用了哪个 revision，pin 就要跟到哪个**。
否则 `pinned=true` 的构建复现不出发布页上那个固件——pin 的意义正是「能复现」。
所以本次两行同时改：revision → `fb742de8e5126809fddf16fa2b5e82b016be0edb`，
标签 → `r0-fb742de`（`The pinned upstream revision and its label agree` 静态断言这一对）。

为什么这次不需要「先单独验证再改 pin」：**发布构建本身就是那次验证**。
run [45618943712](https://github.com/existyay/AutoBuild-H5000M-Openwrt/actions/runs/45618943712)
在同一棵树上跑绿了 `Verify the fullcone chain …`、`Verify the proxy stack
dependencies …`、`Verify the built repository can satisfy every frontend on its
own`、`Audit build warnings`（`No warnings about packages this project builds.`）、
`Attest the firmware and the apk repository`、`Publish release`（7 个资产）、
apk 仓库部署 Pages，以及 `设备脚本测试`（真实 `uci`）。相对 `727d8d2` 的 delta 是
10 个 commit / 37 个文件，唯一沾 mediatek 的是
`package/boot/uboot-mediatek/Makefile`（image builder 的 chainloader），
**没有** `package/kernel/mt76`、**没有** ppp 文件，两个自带补丁一行没改就贴上了。

顺带记两个从这次发布里量出来的事实，免得下次重新怀疑：

- `Deploy to Pages` 的第一次尝试失败是**常态**，不是偶发：到今天为止的 4 次构建里有
  2 次首跳报 `Fetching artifact metadata failed. …` + `No artifacts named
  "github-pages-N" were found`，30 秒后的 `Deploy to Pages (retry)` 都成功了。
  所以「部署失败」这个红脸只有在**重试也失败**时才值得查；`failure()` 那条路走不通
  （job 级 `continue-on-error` 下 `steps.*.outcome` 不会变成 `'failure'`），
  必须靠步骤级 `continue-on-error` + `outcome`，见 `.github/workflows/build.yml`
  里 `Deploy to Pages` / `Wait before the first retry` / `Deploy to Pages (retry 2)`
  三处注释。
- `Save build cache to GitHub Packages` 在 master 上会真的执行（修复前因为
  `github.ref == 'refs/heads/master'` 被写死而永远跳过），但**内容没变时**
  `Save download cache` / `Save ccache` / `Save toolchain` 仍会被 skip —— 那是
  缓存命中，不是失败，别当红线看。

#### 4.5.1 分支名字面量：`on:` 不接受表达式，所以改用断言

`on:` 是被 GitHub 在**求值任何表达式之前**就解析的，所以
`branches: [${{ github.event.repository.default_branch }}]` 这条路根本不存在。
默认分支改名那天，`release-please.yml` 与 `security.yml` 的 push 触发会**静默**失效：
不报错、不告警，只是发布 PR 再也不更新、审计再也不跑。

试过的绕过办法是 `push: branches: ['**']` 再在每个 job 上用
`if: github.ref == format('refs/heads/{0}', github.event.repository.default_branch)`
限定默认分支。**这个办法更糟**，代价是一个从此再也合不进来的 PR 才暴露：
只要往任意分支 push，就会产生一批与必需检查**同名**、但结论是 `skipped` 的
check-run；ruleset 要求的 5 个上下文里只要有其中落到 skipped 就不算满足，于是
`mergeable_state` 永远是 `blocked`，而 PR 页面上 18 个检查全是绿的。

最终选择：字面量留着，但让它不再静默——`checks.yml` 的
`The push triggers name the real default branch` 步骤会解析这两个工作流的
`on.push.branches`，并与 `github.event.repository.default_branch` 对账，改名那天直接红
并打印要改的字面量；它还带一个负向对照（把默认分支换成不存在的名字，必须被拒绝），
否则「解析器什么都没解析出来也算通过」正好是这套门禁存在的理由。

顺带记下两条同一来源的经验：`mergeable_state=blocked` 且检查全绿时，先看
`GET /repos/{o}/{r}/rules/branches/{branch}` 里 `required_status_checks` 的上下文
与**同名 check-run 的全部实例**的结论，别直接怀疑签名或评审要求；同名的多个
check-run 里只要有一个不是 `success`，就卡住。

#### 4.5.2 2026-11-26 先构建候选、再推 pin：`fb742de8` → `9285edcb`

这一次按 `configs/upstream.env` 里那条**晋升规则**走完整流程，而不是先改文件再赌：
上游分支头走到 `9285edcb617278c1aa982d917a34460c05f6e5f3` 后，先派一个
`pinned=false` 的构建（run **45664615331**，ref `master`@`a2299a5`），让它自己去
`git ls-remote` 解析出候选 revision 并**完整跑一遍**。

结果全绿：`构建固件`、`发布 apk 仓库`、`设备脚本测试` 三个 job 全 success，
`Verify the fullcone chain is really in the image`、
`Verify the proxy stack dependencies are in the image`、
`Verify the built repository can satisfy every frontend on its own`、
`Audit build warnings` 全部通过。BUILD-INFO 记的是
`openwrt_revision=9285edcb617278c1aa982d917a34460c05f6e5f3`、
`openwrt_version_code=r0-9285edc`、`upstream_track=latest`、
`kernel_version=6.18.64`、`kernel_abi=ac7024928df204cd6201adcbc2974cb5`
（与 1.4.0 同一个 ABI）。

**顺带在真实 CI 里验证了 feed 记录修复**：这次 BUILD-INFO 的 feed 段只有 6 条真实
feed（`feed_luci` / `feed_packages` / `feed_routing` / `feed_telephony` / `feed_video`
/ `feed_wwand`），`feed_base=` 与 `feed_*.tmp=` 那些把 `openwrt_revision` 抄一遍的
假行没有了。修复前 1.4.0 的 BUILD-INFO 里它们都在——`feeds/base` 是 OpenWrt 自己
`ln -sf ../package` 建出来的软链，`feeds/<name>.tmp` 是 `scripts/feeds` 的扫描草稿
目录，两者都没有自己的 `.git`，于是 `git -C` 往上走到了 OpenWrt 仓本身并报出树头。
现在 `record_feed_revisions()` 用 `[ -e "${dir}.git" ] || continue` 判定，
`checks.yml` 的 `BUILD-INFO only records real feeds` 用一个**故意放在 git 仓内部**
的合成树守它（放在仓外面这个 bug 根本复现不出来，因为 `git -C` 无处可走）。

相对 `fb742de8` 的 delta 是 8 个 commit / 13 个文件，全在 realtek
（`target/linux/realtek/files-6.18/drivers/net/dsa/rtl83xx/*`、
`.../soc/realtek/otto_table.c`）与 `target/linux/generic/pending-6.18/759-*`、`760-*`
（MxL862xx DSA 标签）。没有 mediatek 目标文件、没有 `package/kernel/mt76`、没有 ppp，
所以本项目两个补丁不受影响——上面那次构建就是证据，不是推断。

于是 `configs/upstream.env` 两行同时改：revision → `9285edcb617278c1aa982d917a…`，
标签 → `r0-9285edc`（`The pinned upstream revision and its label agree` 静态断言这一对）。
改完 `latest` 与 `pinned` 又一次收敛到同一个 sha。

#### 4.5.3 2026-11-26 发布那条构建也必须钉住 revision

v1.4.0 是 release-please 打 tag 后自己派发的：`release-please.yml` 里写的是

```sh
gh workflow run build.yml --ref "${TAG_NAME}"
```

**一个 input 都没传**，于是 `build.yml` 的 `pinned` 取了默认值 `false`，
`Resolve the upstream revision` 去 `git ls-remote … refs/heads/main` 取当时的分支头。
发布出来的固件自己的 `BUILD-INFO.txt` 写着：

```
upstream_track=latest
openwrt_revision=fb742de8e5126809fddf16fa2b5e82b016be0edb
```

而同一时刻 `configs/upstream.env` 的 pin 还是 `727d8d2…`。也就是说**唯一最需要
可复现的那次构建，是唯一没有要求可复现的那次**：事后用 `pinned=true` 编，得到的
不是发布页上那个固件。

现在派发带上两个 input：

```sh
gh workflow run build.yml --ref "${TAG_NAME}" \
  -f pinned=true -f build_repo=true
```

* `-f pinned=true`：编译 `OPENWRT_PINNED_REVISION`，与发布页对得上。这是真正的
  bug —— 它的默认值是 `false`，不传就编分支头。
* `-f build_repo=true`：它的默认值目前就是 `true`，所以今天写不写结果一样。要求
  写出来，是因为固件的 `/etc/apk/repositories` 指向 Pages 上的 apk 仓库：一旦默认值
  被改成 `false`，发布出去的镜像 `apk add` 会撞上当时碰巧在线的那个仓库，ABI 对不对
  只能靠运气，而且构建日志里不会有任何症状。两个参数一起要求，等于要求"发布这次
  构建把两个决定都写出来，不要继承默认值"。

`scripts/check-workflow-contracts.sh` 第 8 段断言这条命令必须带这两个参数。
它的第一版是直接在整个 `run:` 块里搜字符串，结果被我自己刚写的那句注释
（"`-f pinned=true` is not optional"）喂饱了：把参数删掉再跑，它照样报"正常"。
现在只比对**未注释的**命令行（含续行），并且 `checks.yml` 的自检里有两个负向对照
（删掉 `pinned`、删掉 `build_repo`）证明它真的会红 —— 一条永远通过的门禁比没有门禁
更糟，因为它会被当作证据。

#### 4.5.4 2026-11-26 `BUILD-INFO.txt` 里那句注释其实不是注释

v1.4.1 的发布产物里，`openwrt_revision_source` 上面那段说明长这样：

```
# Where openwrt_revision came from:  (the branch head at build time),
#  (OPENWRT_PINNED_REVISION) or 3999 ./scripts/local-build.sh (an exact revision handed in via
# OPENWRT_REVISION/--revision — CI does this so the tree matches the revision its
# caches were keyed on).
```

三个取值不见了。原因不是拼写错误：那段注释写在 `write_build_info` 的
**未加引号** heredoc 里（`cat >"${dest}/BUILD-INFO.txt" <<EOF`），而未加引号的
heredoc 会在**每一行**上做参数展开与命令替换 —— `#` 注释行也一样。于是
`` `latest` `` 和 `` `pinned` `` 当命令跑掉了（不存在，什么也没留下），
`` `caller` `` 展开成 bash 内建 `caller` 的输出，也就是 `3999 ./scripts/local-build.sh`。

没有任何一步失败。heredoc 不会因为"命令找不到"而失败（`set -e` 也不管用：那是
heredoc 展开阶段，不是一条独立命令），所以损坏只出现在已经发布出去的产物里，
谁也没在构建日志里看到它。

修法有两层：

* 注释里的三个取值改用双引号（`"latest"` / `"pinned"` / `"caller"`），并写明为什么
  这里不能用反引号。**注意修的时候别再写反引号** —— 我第一版修法在同一段注释里
  又用反引号描述这件事，渲染一次立刻复现了同样的空洞。
* 新增 `scripts/check-build-info-comments.sh`，`checks.yml` 每次 PR 都跑：
  1. 扫描 `scripts/*.sh` 与 `.github/actions/*/action.yml` 里所有未加引号 heredoc 的
     `#` 注释行，含反引号即失败（`<<'EOF'` / `<<"EOF"` 引号化过，不在此列）；
  2. 真把 `write_build_info` 渲染一遍：stderr 必须干净，产物里必须逐字读到
     `"latest"` / `"pinned"` / `"caller"` 三个词，且那句注释不得出现"冒号后两个空格"
     的空洞 —— 被吃掉的替换只留空洞，不留错误信息，所以空洞是唯一能抓住它的痕迹。

负向对照（把原始文本换回去）报 7 处并 `exit 1`；恢复修复后通过。

写这个脚本时踩的两个坑，都跟"跨平台"有关，值得记一笔：

* 扫描器第一版把自己抓了 —— 它把脚本开头那句"你写的是 `<<EOF`"当成了真 heredoc。
  现在只解析**代码行**（行首 `#` 直接跳过）。
* 渲染时 `subprocess.run(["bash", ...])` 在 Windows 上命中的是 `System32ash.exe`
  （WSL），它读不了 `C:/…` 路径，rc=127 报 "No such file or directory"。看起来像
  脚本有 bug，其实是找错了 shell。现在解释器由外层 `${BASH:-bash}` 传进去，路径一律
  `as_posix()`（`str(Path)` 给的反斜杠会被 bash 当转义符吃掉）。

#### 4.5.5 2026-11-26 提交签名：本机签得对，GitHub 却不认

规则集 `master-protection` 里有一条 `required_signatures`，看起来像随时会挡住提交，
实测却一直没挡：`master` 上 187 个提交里有 94 个 `reason=unsigned`，因为
`allowed_merge_methods` 只有 squash —— 合并提交由 GitHub 自己重签（PGP web-flow），
手工提交根本不需要满足这条规则。所以“推不上去”和这条规则无关。

真正难看的是推到**分支**上的手工提交：`verification.verified=false`、
`reason=unknown_key`。而签名本身是对的：

```
$ git verify-commit d96b448
Good "git" signature for liujam with ED25519 key SHA256:CPYCyTTQ2VjmZFugp2CsDSmsTERlaQF3Dj3Mk7iYzJI
```

GitHub 说 unknown_key 是因为**账号里登记的是另一把钥匙**：
`/users/existyay/ssh_signing_keys` 只有一把，id `1194013`（2026-09-23 建，
`SHA256:W4jPeR9tZ8vK8hWwFHIi82zcIH1oAG4Zf5jLibBVVVg`），本机没有它的私钥；
本机签名用的是 `SHA256:CPYCyTTQ…`，登记表里没有它。两把钥匙，各在各处。

登记它需要 `admin:ssh_signing_key`。本机凭证里那把 `gho_` 只有
`gist, repo, workflow`，于是：

```
$ POST /user/ssh_signing_keys
HTTP 404 {"message":"Not Found"}
X-OAuth-Scopes: gist, repo, workflow
X-Accepted-OAuth-Scopes: admin:ssh_signing_key, write:ssh_signing_key
```

这个 404 很容易被读成“接口不存在/路径写错了”。区分方法只有一个：看
`X-Accepted-OAuth-Scopes` 与 `X-OAuth-Scopes` 的差集 —— 缺的是 scope，不是接口。

没有 scope 时唯一不靠手工点网页的路径是 OAuth device flow：用 gh CLI 的公开
`client_id`（`178c6fc778ccc68e1d6a`）配 `scope=admin:ssh_signing_key` 换一次性 token，
再 `POST /user/ssh_signing_keys` 一次。审批那一下仍然要人点，换不来的是“谁签的”。

2026-11-26 09:12 走通了：`POST /user/ssh_signing_keys` → `HTTP 201`, id `1367826`,
title `H5000M build machine (ED25519, local git)`，接口读回的
`SHA256:CPYCyTTQ2VjmZFugp2CsDSmsTERlaQF3Dj3Mk7iYzJI` 与本机
`git verify-commit` 报的完全一致。登记后**历史提交不需要重写**：
`d96b448` / `1fc890d` / `eac5e41` / `5a4d541` / `4ff9ccb` / `6e66768` 立刻都变成
`verified: true, reason: valid` —— verification 是 GitHub 当下按“当前钥匙表”
现算的，不是提交时的快照。所以 unknown_key 是“查不到”而不是“签名坏了”，
补登记可以追认。剩余 94 个 unsigned 全是签名前的旧提交，它们永远不会变。

最后一条判据值得单独记：**本地 `git verify-commit` 通过 ≠ GitHub 认可**。前者回答
“我这台机器认这把钥匙”，后者回答“这个账号认这把钥匙”。要看后者，就去读
`/repos/{owner}/{repo}/commits/{sha}` 里的 `verification.verified` 与 `reason` ——
绿勾是结果，这两个字段才是证据。

### 5. 重新生成一个包内补丁

```sh
# 1) 取"构建真正会用的那一份"源码，并用上游 PKG_HASH 校验
curl -O https://netfilter.org/projects/nftables/files/nftables-1.1.7.tar.xz
sha256sum nftables-1.1.7.tar.xz     # 必须等于 package/network/utils/nftables/Makefile 的 PKG_HASH

# 2) 展开成两棵 pristine 树（全部在仓库根目录下的 work/ 里做）
mkdir -p work/a work/b
tar -xJf nftables-1.1.7.tar.xz -C work/a --strip-components=1
cp -a work/a/. work/b/

# 3) 把老补丁打进 b/，**逐行读它的报告**
(cd work/b && patch -p1 -f --no-backup-if-mismatch \
   < ../../nftables-patches/100-fullcone-expression.patch)
#    FAILED       -> 上游挪了/改了上下文，要按补丁的**意图**修 b/，不是按 patch 的猜测
#    offset/fuzz  -> 能打上但落点靠猜，同样要修
#    Reversed     -> 上游自己加了这段：**不要**手工补回去，正确的结果是补丁里删掉它
#    这里刻意用 -f 而不是 --forward：--forward 会把整个文件判为"已应用"而整块跳过，
#    重建时你需要的是逐 hunk 的报告。

# 4) 消除 .rej/.orig，然后生成补丁（去掉 ---/+++ 行的时间戳，并确保是 LF）
find work/b -name '*.rej' -o -name '*.orig' | xargs -r rm -f
(cd work && diff -urN a b > 100-fullcone-expression.patch)

# 5) 证明它：两把尺子都要过，且不许有 fuzz/offset
(cd work/a && patch -p1 -F0 --dry-run --forward < ../100-fullcone-expression.patch) ; echo "patch exit=$?"
(cd work/a && git apply --check ../100-fullcone-expression.patch)                    ; echo "git exit=$?"
```

第 5 步不能省。`patch(1)` 允许 2 行 fuzz，`git apply` 一次都不允许 —— 两把尺子
都要过，才说明补丁的落点是对的而不是猜对的。

#### 5.b 一次实例：24 小时内两个上游版本移动，两个补丁同时被打断（2026-10-30）

`firewall4` 与 `mt76` 都在 2026-10-29 换了 `PKG_SOURCE_VERSION`，两处补丁当场失效。
失败的样子各不相同，正好各代表一类：

| 包 | 版本 | `patch -p1 -F0 --dry-run` 的原话 | 真实原因 |
| --- | --- | --- | --- |
| firewall4 | `b6e515752` → `e6f600c45` | `Hunk #1 FAILED at 293`（`ruleset.uc`） | 上游在 `chain dstnat` 里插了全局 redirect 遍历，并把 `zone.dflags.dnat` 改成 `zone.dflags.dnat \|\| zone.dflags.npt`（新增 NPT 支持）—— 正好是我们插入 `fullcone` 规则那几行的上下文 |
| mt76 | `467ae2e3f` → `0936617dc` | `Hunk #1 FAILED at 1132`、`Hunk #2 FAILED at 1184` | 上游把 `if (!is_8023 \|\| pid >= MT_PACKET_ID_FIRST)` 重写成了 `host_txd` 变量（配合 mac80211 的 802.3/MLO 改动），并给 802.3 帧显式设 `link_id = IEEE80211_LINK_UNSPECIFIED` |

两个判断必须先做，再动手：

1. **上游是不是已经替我们修了？** 这决定"删补丁"还是"重做补丁"。mt76 这次的答案
   是**没有**：新代码仍然只在 `STREAM_CLASSIFIED | EXPLICIT_UP` 或 `pid >= FIRST`
   时才填 TXWI，普通 IPv4 NAT 的 802.3 帧照旧留空，所以 [#1043] 的修复仍然必要。
   `firewall4` 那次则纯属上下文位移，我们的语义没变。
2. **新代码里我们这条更宽的路安全吗？** 我们把 `write_txwi` 调用扩大到**所有**
   802.3 帧，比上游范围大，所以必须确认 `link_id = IEEE80211_LINK_UNSPECIFIED`
   是被支持的（`mt7996_mac_write_txwi` 里 `if (!mlink && link_id != LINK_UNSPECIFIED)`
   和 `/* non-MLD frames are LINK_UNSPECIFIED; use the wcid's own link */` 两处），
   而不是被上游当成"不该出现"的值。确认是后者才好扩大范围。

重做的办法（Windows 上也能做，且比整包解压更准）：**只取补丁自己碰的那几个文件**，
在临时树里把它们改到"意图状态"，再让 `diff -u` 算 hunk —— 不要手改 hunk 头，
手改正是补丁悄悄留下过期上下文的原因。

```sh
# 补丁碰过哪些文件，从 +++ 行里读，不要凭记忆
grep '^+++ b/' firewall4-patches/100-fullcone-support.patch
#   root/usr/share/firewall4/templates/ruleset.uc
#   root/usr/share/firewall4/templates/zone-masq.uc
#   root/usr/share/ucode/fw4.uc

# 取 main 当前 PKG_SOURCE_VERSION 下的这几个文件（raw.githubusercontent 即可，
# 不必解压整包 —— 整包里的符号链接在 Windows 上解不出来，这正是本地门禁
# 只能报"没能验证"的原因）
for f in $(grep '^+++ b/' firewall4-patches/100-fullcone-support.patch | sed 's|^+++ b/||'); do
	curl -fsSL "https://raw.githubusercontent.com/openwrt/firewall4/$SHA/$f" -o "work/a/$f"
done

# 在 work/b 里按意图改，然后生成并自验（-F0：不许 fuzz）
(cd work && diff -u a/… b/… > new.patch)
(cd work/a && patch -p1 -F0 --dry-run --forward < ../new.patch); echo "exit=$?"
```

**一个必须记住的坑**：`mt76-patches/100-mt7996-always-fill-txwi.patch` 有两份。
`local-build.sh` 安装的是 `firewall4/libnftnl/nftables` 三层补丁，**没有** `mt76-patches`
这一层；mt76 那份是通过顶层 `patches/0002-h5000m-mt76-txwi-fix.patch` 以"新增文件"
的形式注入 `package/kernel/mt76/patches/` 的，且是**逐字内嵌**。所以重做 mt76 补丁时
必须同时重建 `patches/0002`，并验证内嵌副本与独立文件逐字相同（把 0002 里 `@@` 之后
的行各去掉一个前导 `+`，再与独立文件比较）。

**一条从两次重做里学到的规则：hunk 越小，活越久。** 2026-10-30 那次是按“意图”
重写代码 —— 删掉 `host_txd` 的计算、把两处调用改成无条件。结果是语义正确但
寿命只有 40 天：2026-12-09 上游又给同一个函数加了 `fixed_link` 参数和 VLAN/SDO
分支，两个 hunk 再次失配。第二次改成**只插一行** `host_txd = true;`，把补丁的
接触面压到那 6 行在所有 mt76 里都未变过的上下文上，于是同一份补丁同时对 pin
与 main 适用。

判断标准不是“哪种写法更贴近上游的意图”，而是**哪种写法的上下文最不可能变**。
上游愿不愿意接受上游化是另一件事（[#1043] 至今 open）；在它 open 期间，这个补丁
会被重做很多次，所以它的首要指标是“下一次 mt76 一动仍然能打上”，而不是最小 diff。


**还顺手补掉了门禁自己的一个假绿**：这次重做暴露出 —— 门禁原来只把本仓库的补丁打到
**纯净**源码上验，而 openwrt 是把 `package/<pkg>/patches/` 那个目录**整批**按文件名
打上去的。2026-10-29 上游第一次往 `package/kernel/mt76/patches/` 放东西
（`100-wifi-mt76-mt76x02-…`、`101-wifi-mt76-mt76x2u-…`），从那天起"在纯净树上能打上"
不再等于"真实构建能打上"。当时它们只碰 `mt76x02`/`mt76x2u`，与本仓库的 `mt7996`
恰好不冲突 —— 但靠巧合的绿不是绿。现在门禁会先按 openwrt 的口径（默认 fuzz）重放
上游自己那批补丁，再用 `-F0` 验本仓库这一层；重放失败时报 `没能验证`，而不是给一个
乐观的 OK。见 [ci.md 六](ci.md#六上游漂移门禁上游集成校验)。

[#1043]: https://github.com/openwrt/mt76/issues/1043

### 6. 两个已知的、当前不影响行为的隐患

**a) `NFTA_FULLCONE_*` 的属性编号，内核侧与用户态侧不一致。**

| | `UNSPEC` | 1 | 2 | 3 |
| --- | --- | --- | --- | --- |
| 内核 `nf_nat_fullcone.h` | 0 | `REG_PROTO_MIN` | `REG_PROTO_MAX` | `FLAGS` |
| ②③ 用户态补丁 | 0 | `FLAGS` | `REG_PROTO_MIN` | `REG_PROTO_MAX` |

今天无害，因为④让 firewall4 只发出**裸的** `fullcone`（没有 `to :port`、没有
flags），所以两侧根本不交换这三个属性中的任何一个；内核那侧还只在
`flags != 0` 时才回写 `FLAGS`。但一旦有人写出 `fullcone to :8080` 或带 flag 的
规则，属性会错位 —— 用户态的"proto 起始端口"会被内核读成"proto 结束端口"。

不改的理由：两侧都是 vendored 的上游实现（内核侧来自 `sbwml/nft-fullcone`），
单方面改编号会让本工程与上游两个仓库都无法直接对比；而正确的修法是两侧一起改、
并补一条真机用例。在那之前，**不要**在 firewall4 之外写带 `to :port` 的 fullcone
规则。`scripts/verify-upstream-integration.sh` 当然也不会替你发现这个 —— 它不是
补丁适用性问题，是补丁本身的语义问题。

**b) `clash-rs` 的钉住版本与上游 release 的关系（2026-10-24 已升级）。**

`pin_clash_rs()` 现在钉 `0.20.23_alpha`（当天最新的 release）。上一版这里写的是"刻意
落后于上游"：当时的依据是"钉住的目的正是让内核版本与 feed 当前那份配置相配，而 feed
的 main 自 2026-09-26 起没有再动过"。**那个前提已经不再成立**，所以结论也换了。

2026-10-20～10-22，feed 的 main 前进了 9 个 commit，其中三个直接冲着核心来：

| feed 提交 | 内容 | 对本工程的意义 |
| --- | --- | --- |
| `67ffca956` | always package the latest clash-rs release | `clash-rs/` 从 `nikki-rs/files/` 挪到仓库根，且 feed 的 CI 在构建时**现算**最新 release 的哈希 |
| `90dd011d4` / `392f60357` | 用原生架构打包替换 SDK 矩阵 | 包产物的分发方式变了，钉住的核心来源没变 |
| `a7be43ab1` | feat(dns2): upstream settings + ordered routing rules | `mixin.uc` 现在写 9 个 `dns2.*` 键，需要核心都认识 |

于是做了三件事，都是可核对的：

1. **字段面向后兼容**：把 `clash-lib/src/config/def.rs` 的 `EbpfConfig` /
   `EbpfLanConfig` / `EbpfHostConfig` / `EbpfTargetConfig` / `Dns2Config` /
   `Dns2UpstreamDef` 在 `v0.20.10-alpha` 与 `v0.20.23-alpha` 之间逐字段比对，**结构体
   与字段数完全一致**（11/5/3/4/13/7）。feed 写的 19 个 ebpf 键与 9 个 dns2 键两版核心
   都认（`type` 是 `pub r#type` + `#[serde(rename = "type")]`，不是未知字段）。
2. **eBPF 功能没丢**：`v0.20.23-alpha` 的发布矩阵给每个 Linux 目标都是
   `extra-features: "jemallocator,ebpf"`，另外单独有一个 `build-ebpf` 作业编字节码。
   这一点必须查，因为 `def.rs` 里的 ebpf 结构体**不受 feature gate 控制** —— 只看
   `--strict-config` 能不能解析，证明不了功能真的编进去了。
3. **钉住仍然必要，而且比以前更必要**：feed 的 CI 现在会在构建时追最新 release，同一份
   feed 提交在不同日子会产出不同核心。显式钉住是这个工程唯一能保住"可复现"的手段。

还没做的那一步：真机/真构建验证。字段与特性是静态核对，运行期行为（eBPF 卸载、fakeip
范围、DNS 缓存）只有开 `ENABLE_NIKKI=true` 跑一次完整构建才说得清 —— 那次构建会把它写进
`BUILD-INFO.txt`（这一版起 `enable_nikki` 等六个开关也会被记录，见下）。

### 7. 与上游变化的交互（快照）

main 在这一轮里前进了 1000+ 个 commit。绝大多数（内核小版本、包升级、hostapd 的
MLO 系列）是**跟着 main 自动到来**的，本工程不需要"合并"动作。真正需要人判断的是
那些**触碰本工程假设**的改动：

| 上游改动 | 与本工程的交互 | 判断 |
| --- | --- | --- |
| `mediatek: filogic: rename netdevs on hotplug`（新增 `hotplug.d/net/00-netdev-name` + `lib/functions/netdev-name.sh`） | 它把 netdev 改名成设备树里 `label` / `openwrt,netdev-name` 的值。而 `h5000m-wwan-provision` 的 `find_mt5700m()` 是按 `/sys/bus/usb/devices/<dev>:*/net/*` **现读** netdev 名（`${net##*/}`），从不硬编码前缀 | **无冲突**。USB 网卡没有 `of_node`，`netdev_name_set()` 对它直接 `return 0`，根本不会改名；有线侧的名字变化由 profile 的 board.d 一起带走，`h5000m-netmode` 配置的是 uci 接口而不是 netdev 名 |
| `mediatek: filogic: add dtsi for shared thermal trip levels & cooling maps` | 只新增 `target/linux/mediatek/dts/thermal-trips-cooling-maps.dtsi`，不动 `mt7987.dtsi` | **无冲突**，但 `patches/0001` 的四个 `/delete-node/` 目标必须仍在 `mt7987.dtsi` 里 —— 这一点由 §3 的脚本代查 |
| `netifd: parse_bool() accepts JSON booleans and numbers` | 与 [七.5](#5-烧录重启后无线默认关闭--已修复) 那个"写进去是 `'0'` 而不是 `0`"的真实 bug 同源 | **有利**：上游放宽了写法。本工程的修复仍然必要（它修的是**写入端**），但这类配置以后更不容易踩 |
| `mt76` 更新到 `0936617dc`（2026-10-29，本轮为 `467ae2e3`） | `mt76-patches/100-mt7996-always-fill-txwi.patch` 与 `patches/0002` 的落点 | **2026-10-30 已重做**：上游把判断重写成 `host_txd` 变量，两个 hunk 全部失配；确认上游**没有**采纳 [#1043] 的修复，故按意图重做并对齐新代码。详见 §5.b |
| `mt76` 更新到 `e64dbfa6`（2026-12-08，`mt76: update to Git pending`） | 同上；这次上游还把 `package/kernel/mt76/patches/` 整个删了（两个自有补丁合进了 Git 树） | **2026-12-09 已重做，并改变手法**：上游给 `mt7996_tx_prepare_skb()` 加了 `fixed_link` 参数与 VLAN/SDO 分支，上一版的两个 hunk 再次全失配（`Hunk #1 FAILED at 1057`、`Hunk #2 FAILED at 1142`）。这次不再重写调用，只插一行 `host_txd = true;`，使补丁同时适用于 pin 与 main —— 详见 §5.b 与七.2。**注意：CI 的上游门禁测的是 main 实时 head，所以这条一旦失效会让每个 PR 变红** |
| `firewall4` 更新到 `e6f600c45`（2026-10-29，新增 NPT 与全局 dstnat redirect） | `firewall4-patches/100-fullcone-support.patch` 的 `ruleset.uc` hunk | **2026-10-30 已重做**：hunk 上下文被新增的 redirect 遍历打断；我们插入的 `fullcone` 规则位于 zone 循环之前，与 `zone.dflags.npt` 无关，语义不变 |
| `CHKayanami/clash-rs` 已发到 `v0.20.24-alpha`（10-28） | `pin_clash_rs()` 钉的是 `0.20.23_alpha` | **刻意不动**：v0.20.24 的改动集中在 TUN / Android / macOS / shadowsocks，与这块板子的 eBPF + 透明代理 + DNS2 路径无关；而我们现在钉的 v0.20.23 正是带 `fix(ebpf): preserve full-cone UDP return routing by client endpoint` 的那版 |
| `CHKayanami/clash-rs` 已发到 `v0.20.23-alpha` | `pin_clash_rs()` 原钉 `0.20.10_alpha` | **2026-10-24 已升到 `0.20.23-alpha`**：字段面两版一致、eBPF feature 仍在，理由见上面 6.b |
| `kernel: backport fix for MTK WED 2.0 WDMA TX hang issue`、`generic: restore EEE support on mt753x and mtk_eth_soc` | 直接落在本工程所用 SoC 的以太网路径上 | 跟随 main 自动到来；属于本工程真正关心的"性能/稳定性"合并，**无需动作** |
| hostapd / mac80211 的 MLO 系列（约 117 个 commit） | MT7992 是 Wi-Fi 7 | 能力随 main 自动到来；实际生效与否只有真机能答 |
| `OpenWrt-nikki-rs` 把 `clash-rs/` 挪到仓库根 | 四处锚点里的 `clash-rs/Makefile` | **无冲突**：本仓库的锚点本来就按 `clash-rs/Makefile` 取，2026-10-24 全量核对 4/4 通过 |
| feed 的 `mixin.uc` 新增 9 个 `dns2.*` 键（`a7be43ab1`） | 核心的 `Dns2Config` / `Dns2UpstreamDef` | **无缺口**：9 个键两版核心都认；`--ebpf-config` 那道检查只覆盖 ebpf，dns2 这一面靠上面的逐字段比对 |

这类"上游变化 → 本工程假设"的核对**不该靠人定期做，因为一定会忘**。§3 的脚本把
其中可机检的部分（补丁适用性、锚点、钉住版本）变成了每个 PR 都会跑的断言；
而**语义层**的判断（内核行为变化、Wi-Fi 能力、性能收益）仍然需要真机 —— 那是本
工程"已知限制"一节里明确划出的边界。

## 十三、镜像不带 fwtool 元数据：一条被 `-` 吞掉的失败

v1.4.1 与 v1.4.2 的 sysupgrade 镜像是 41011200 字节，末尾 24 字节全 0 —— 没有
`FWx0`。设备上 `sysupgrade` 直接拒绝：

```
upgrade: Image metadata not present
Use sysupgrade -F to override this check when downgrading or flashing to vendor firmware
Image check failed.
```

而 v1.3.0（41001222）与 v1.4.0（41011462）尾部有 262 字节的元数据块。中间只差
一个东西：`fwtool` 这个 host 工具在构建时不存在。

### 机制：三层各自都"成功"

1. `include/image-commands.mk` 的 `Build/append-metadata`：

   ```make
   $(if $(SUPPORTED_DEVICES),-echo $(call metadata_json) | fwtool -I - $@)
   ```

   行首的 `-` 让 make 忽略这一行的失败，`$(if …)` 在变量为空时把整行变成空操作。

2. 因此 `fwtool` 找不到时只得到一行 `bash: line 1: fwtool: command not found`，
   make 照常返回 0；镜像照出、`IMAGE_PREFIX` 名字照对、sha256 照算。

3. 现有的断言只看文件名与 sha256，于是一路绿灯发版。

### 为什么 `fwtool` 会不存在

`include/host-build.mk:42` 的 `HOST_STAMP_INSTALLED` 是 `host-compile` 的依赖：

```make
$(_host_target)host-compile: $(HOST_STAMP_BUILT) $(HOST_STAMP_INSTALLED)
```

工具链缓存归档 `build_dir/host` 与 `staging_dir/host`，16 GB 的构建缓存归档
`build_dir/hostpkg` 与 `staging_dir/hostpkg`（`build.yml` 里两处 `dirs=` 各有各自的
理由：`build_dir/host` 里有 rust 的源码树，所以它只进工具链缓存而不进构建缓存）。
当 stamp 归档了、二进制没归档（或反之），make 看到 stamp 比所有依赖都新，就认为
"已是最新"，`Host/Install` 再也不会执行。run 46213542784 的日志正是这样：

```
make[2]: Entering directory '/o/openwrt/package/system/fwtool'
make[2]: Leaving directory '/o/openwrt/package/system/fwtool'
time: package/system/fwtool/host-compile#0.03#0.01#0.05
```

0.03 秒做了零件事。

### 修复的四层

| 层 | 位置 | 作用 |
| --- | --- | --- |
| 让 PATH 找得到 host 工具 | `scripts/local-build.sh` 的 `stack_host_bin_path()` | 顶层 `Makefile` 会把 `staging_dir/host/bin` 前置进 PATH，但 `make -C target/linux` 不经过它 |
| 编译前确认二进制存在 | `ensure_host_tool fwtool` | 缺失时先从 `build_dir/{host,hostpkg}/fwtool-*/` 直接装回去（`Host/Install` 本来就是这个动作），不行再删掉过期的 `.fwtool_installed`，`make … host/compile FORCE_HOST_INSTALL=1` 兜底；仍失败就 `die`，不让三小时的构建产出不可刷的镜像 |
| 产物断言 | `verify_sysupgrade_metadata()` | 按 trailer 解析，校验 `metadata_version`、`supported_devices` 非空并与 `profiles.json` 对齐 |
| 诊断兜底 | `diagnose_missing_metadata()` | 断言失败时重跑 `make install V=s` 并把 `fwtool` / `SUPPORTED_DEVICES` 相关的行打进日志 |

`ensure_host_tool()` 里「先直接拷」这一步不是抄近路，是因为 make 那条路走不通：
run 46216486355 用 `make <subdir>/host/clean <subdir>/host/compile` 时，第一个 goal
被 subdir 机制解析成了包自身普通的 `clean`（删的是 `build_dir/target-…/fwtool-…`
与 target 侧的 stamp），第二个直接满足 `.host-compile` 的两个 stamp —— 0.04 秒，
`Host/Install` 从未执行。**两个 goal 一起给在 OpenWrt 的 subdir 机制下是不可靠的。**

还要注意这两个目录到底是哪一个：`fwtool` 的 Makefile 里写着
`HOST_BUILD_PREFIX:=$(STAGING_DIR_HOST)`，看起来该是 `staging_dir/host`，但实际
stamp 与构建树都落在 **hostpkg** 那一对里（`staging_dir/hostpkg/stamp/.fwtool_installed`、
`build_dir/hostpkg/fwtool-2025.10.03~04cd252e`）—— 因为该包同时有 target 变体，
`IS_PACKAGE_BUILD` 为 1。硬编码任何一边都是前两次失败的同一个病根，所以两个根都搜。

修完的实测（run 46220429635）：

```
[warn] /o/openwrt/staging_dir/host/bin/fwtool is missing while the toolchain cache may carry its install stamp — rebuilding it
[h5000m] removed stale install stamp(s): /o/openwrt/staging_dir/hostpkg/stamp/.fwtool_installed /o/openwrt/staging_dir/target-aarch64_cortex-a53_musl/stamp/.fwtool_installed
    install -m0755 /o/openwrt/build_dir/hostpkg/fwtool-2025.10.03~04cd252e/fwtool /o/openwrt/staging_dir/host/bin/
[h5000m] host tool rebuilt: /o/openwrt/staging_dir/host/bin/fwtool
sysupgrade metadata: 238-byte JSON in a 262-byte fwtool block, devices ['hiveton,h5000m']
```

### 格式（排查旧镜像时用得上）

| 字段 | 字节 | 说明 |
| --- | --- | --- |
| `version` | 4 | |
| `flags` | 4 | |
| JSON | n | `{"metadata_version":1,"supported_devices":[...],"revision":"r0-…"}` |
| `magic` | 4 | `0x46577830` = `"FWx0"` |
| `crc32` | 4 | |
| `type` | 4 | `1` = `FWIMAGE_INFO` |
| `pad` | 12 | |
| `size` | 4 | 8 + json_len + 16 |

块尾 `size` 字段给出整块长度（v1.4.0 是 262 = 8 + 238 + 16），所以从文件末尾往前
读 16 字节找 `FWx0` 就够了 —— `has_fwtool_metadata()` 就是这么做的。注意 trailer 里
`type` 是**小端** u32（`1` = `FWIMAGE_INFO`），但它是单个字节，按 `tail[8]` 读就与
字节序无关，`verify_sysupgrade_metadata()` 正是这么读的。

### 实际落在哪：hostpkg，不是 host

fix 上线后第一次跑（run 46220429635）打出来的真路径是：

```
removed stale install stamp(s): /o/openwrt/staging_dir/hostpkg/stamp/.fwtool_installed \
                                /o/openwrt/staging_dir/target-aarch64_cortex-a53_musl/stamp/.fwtool_installed
    install -m0755 /o/openwrt/build_dir/hostpkg/fwtool-2025.10.03~04cd252e/fwtool \
                   /o/openwrt/staging_dir/host/bin/
```

也就是说 `package/system/fwtool/Makefile` 里那句 `HOST_BUILD_PREFIX:=$(STAGING_DIR_HOST)`
读起来像 `staging_dir/host`，但因为这个包同时有 target 变体，`IS_PACKAGE_BUILD` 为 1，
build 树与 stamp 都在 **hostpkg** 一侧；只有 `Host/Install` 的目标 `bin/` 是
`staging_dir/host/bin`。所以搜索要两个根都看，钉死任一个都会重演前两次的失败。

### 验证

同一次构建的结尾：

```
sysupgrade metadata: 238-byte JSON in a 262-byte fwtool block,
  version {'revision': 'r0-7e7770d', 'board': 'hiveton_h5000m'},
  devices ['hiveton,h5000m']
```

这条在新 pin `7e7770d8` 上复现过（run 46253681804），不是 9f5cd5e0 的一次性产物。

发出去的 v1.4.2 sysupgrade 从 41011200 变成 **41011462** 字节，差 262 就是那块元数据；
下载回来解出的 JSON 里 `supported_devices: ["hiveton,h5000m"]`。

### 教训

**`-` 前缀的 make 规则会让"必需"变成"可选"。** 判据不能建立在"文件产出了"上，
必须建立在"文件里有元数据"上 —— 这也是 `verify_sysupgrade_metadata()` 存在的理由。
