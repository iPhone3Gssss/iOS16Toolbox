# iOS16 工具箱 (iOS16 Toolbox)

面向 **iOS 16（Dopamine / rootless）** 的整合型越狱插件：一个设置入口，每个功能一个独立开关，
装好默认全关（包括「启用日志」，要看诊断时先把它打开），随时可逆。

- 包名 `com.zengyong.ios16toolbox` · 版本 **1.8.3**
- 架构 `iphoneos-arm64`（arm64 + arm64e 双切片）· rootless 路径 `/var/jb`
- 无第三方运行时依赖（不链接 CydiaSubstrate / libhooker，只用系统库）
- 实测环境：iPhone 13 Pro（iPhone14,2）· iOS 16.6.1 · Dopamine 3.0.13
- 下载：[`packages/`](packages/) 目录里的最新 deb

---

## 功能

| 分组 | 功能 | 说明 |
|---|---|---|
| 桌面 | 禁用 App 资源库 | 首页最右不再出现「App 资源库」页 |
| 桌面 | 隐藏底部手势横条 | 只隐藏那条横线，上滑手势不受影响 |
| 桌面 | 透明 Dock | Dock 底板透明，图标与圆角照旧 |
| 控制中心 | 真实关闭 Wi-Fi / 蓝牙 | 等同去设置里关掉，真的断电，而不是只断开当前连接 |
| Safari | 禁用网址自动补全 | 地址栏不再把输入补成「标题 — 网址」；密码 / 账户填充不受影响 |
| 工作日 | 工作日（含调休）闹钟 | 时钟「重复」里多一项「工作日（含调休）」，按法定节假日自动响 / 不响 |
| 联网 | App 联网控制 | 给某个 App 关掉联网，蜂窝与 Wi-Fi 一起断 |
| 电池 | 隐藏未验证部件与电池提示 | 只隐去「未知部件」这类提示；本插件页面仍显示真实循环次数与健康度 |
| 性能 | 禁止发热降亮度与降频 | 发热时不压屏幕亮度、不触发 CPU 过热降频 |
| 诊断 | 启用日志 / 诊断日志 | 日志总开关；诊断页逐进程列出接管了什么 |

几点实话：

- **「未知部件」改不了。** 它来自电池的硬件配对校验，任何软件插件都无法伪造，只能把提示隐藏；
  真实的容量 / 循环 / 健康度直接读电池燃料计，比系统「电池健康」页更可靠。
- **「禁止发热降亮度与降频」的代价。** 做法是接管系统温控服务 `thermalmonitord`
  （在它内部抹平降亮度表、把降温动作变空），不改任何系统文件。代价是系统拿到的温度状态
  会一直是「正常」，只剩芯片自身的硬件级保护 —— 别长时间满负荷捂着用。
- **工作日闹钟永远是开着的。** 只是节假日不响；标记写在闹钟自身的重复位里，
  删掉闹钟即自然失效，插件不依赖任何闹钟 ID 名单。

---

## 安装

1. 用 Sileo / Zebra 打开最新 deb 安装（或 Filza 里点开 → 用 Sileo 打开）。
2. 装完**注销一次桌面**。
3. 打开 `设置` → 最下方「**iOS16 工具箱**」，逐项打开开关
   （十个开关默认全部关闭，包括「启用日志」—— 不打开它，诊断页只有插件状态）。
4. 「禁用 App 资源库」需要注销一次生效；其余开关拨完即生效，温控约 10 秒。
5. Safari 相关功能要求 Safari 是**装好插件之后新起的进程**：从后台卡片上滑彻底关掉
   再打开，否则它还在跑旧进程 —— 插件随进程加载，这是「改了没反应」最常见的原因。

**卸载**：Sileo 卸载即可 —— **不会自动注销**，卸载完自己手动注销一次桌面，
所有改动消失。所有功能都是运行时 hook，不写系统文件。

卸载时会**一并清掉插件的全部配置文件**（开关、日志、状态、节假日缓存、安装日志），
连 Dopamine 的 jbroot 里那份同名副本一起清。就是 Filza 里
`/private/preboot/<UUID>/dopamine-XXXX/procursus/var/mobile/Library/Preferences`
这个位置看到的文件：它要么就是 `/var/mobile/Library/Preferences` 本身（符号链接），
要么是旧越狱会话留下的第二份 —— 两个入口都按同一批文件名清掉，
别人的插件配置一个不碰。

下次安装回到全默认；**升级不会**清除设置。

安装脚本还会按「配置版本标记」兜一次底：全新安装、或从 1.8.1 及更早版本升级上来时，
写入一次「十个开关全关」的默认值；之后升级只看标记，标记一致就一个字节都不动。
（装上带标记的 1.8.2 及以上版本时，1.8.1 留下的开关会被复位一次，这是预期行为。）

---

## 排错

功能没生效，先看 `设置 → iOS16 工具箱 → 诊断 → 诊断日志`：

- 里面逐进程列出**接管了几项、具体哪几项**，以及 Safari 是否真的有回应；
- 某项显示 0 项 → 该进程没加载到插件，注销桌面 / 重开对应 App；
- 数字正常但功能没用 → 多半是别的插件抢了同一个 hook。**不要**同时安装
  RealCC、AppLibraryDisabler、DockController 这类功能重叠的插件；
- 桌面异常（图标错位等）→ 先注销一次桌面，仍异常就卸载本插件。

诊断报告可复制、可分享，也会同时写成 txt 文件，不连电脑也能取。
「启用日志」关掉后所有日志写入与探针上报都会停止，只保留每个进程启动时那一行状态。

---

## 源码结构

```
iOS16Toolbox/
├── Makefile                    # THEOS_PACKAGE_SCHEME = rootless
├── control
├── iOS16Toolbox.plist          # 注入白名单：SpringBoard / Preferences / MobileSafari /
│                               #   SafariViewService / MobileTimer
├── iOS16ToolboxThermal.plist   # 只注入 thermalmonitord
├── Tweak.m                     # constructor 入口，按进程分发
├── Toolbox.h / Toolbox.m       # 偏好读取、安全 hook、状态通道、诊断
├── Hooks.m / HooksClock.m      # 全部手写 hook（class_replaceMethod）
├── thermal/                    # 温控服务专用 dylib
├── netd/                       # 后台服务 tbnetd（联网策略、温控重启、状态写盘）
├── prefs/                      # 设置面板（纯代码 PSListController，无 Cephei 依赖）
└── layout/                     # 设置入口 + 图标
```

### 为什么不容易进安全模式

1. 每个 hook 挂载前都校验：类存在、方法存在、参数个数一致、返回值类型匹配，
   不满足就**跳过**，绝不凭空往系统类里加方法。
2. 每个 hook 都保存原始 IMP，开关关闭时原样回落；安装器带「类 + 方法 + 实例/类方法」去重，
   防止重复安装导致原始 IMP 指向自己而无限递归。
3. 私有 API 与 KVC 全部包 `@try`，偏好读取失败一律当作「关闭」。
4. 不 hook 任何排版 / 布局链（`layoutSubviews`、容量方法等），不对视图树做写操作。
5. 插件内**没有**任何自动重启 / 自动注销 / 定时重启逻辑。

---

## 自行编译

```bash
# 需要 macOS + Xcode + Theos + iPhoneOS16.5.sdk
export THEOS=~/theos
make package FINALPACKAGE=1
# 产物在 packages/*.deb
```

- 建议在 **APFS 分区**编译；ExFAT 外置盘会让 `dm.pl` 报 `control directory has bad permissions`
  （可先用 `rsync -a` 复制到本地再编译）。
- 没有 `ldid` 时可用 macOS 自带 `codesign -s -` 做 ad-hoc 签名。

---

## 版本

当前 **1.8.3**。历史安装包都留在 [`packages/`](packages/) 目录里存档，
不再逐版写变更说明 —— 早期版本包含已废弃的功能（浮动 Dock、最近使用图标、Safari 探针等），
部分版本已知有问题，**请只装最新版**。

校验下载到的包：

```bash
shasum -a 256 com.zengyong.ios16toolbox_1.8.3_iphoneos-arm64.deb
```
