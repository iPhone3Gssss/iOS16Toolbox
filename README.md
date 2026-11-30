# iOS16 工具箱 (iOS16 Toolbox)

iPhone 13 Pro · iOS 16.6.1 · Dopamine 3.0.13（rootless）适配的整合插件。
一个插件、一个设置入口，每个功能一个独立开关。

- 包名：`com.zengyong.ios16toolbox`
- 版本：1.6.2
- 架构：`iphoneos-arm64`（arm64 + arm64e 双切片，rootless 路径 `/var/jb`）
- 依赖：无第三方运行时依赖（不链接 CydiaSubstrate / libhooker，只用系统库）
- 下载：<https://github.com/iPhone3Gssss/iOS16Toolbox> → `packages/` 目录，或见文末「版本与下载」

> 本文档重点记两件事：**每个功能怎么实现的**、**每一版为什么改**。
> Safari 禁用网址自动补全的实现原理单独写在下面「一·五」一节。

---

## 1.6.2：修两处「看起来没坏其实没生效」

### 一、5:40 不响、重复里没有周一 —— 是位掩码整整错了一天

`repeatSchedule` 是 7 个 weekday 位。1.6.0/1.6.1 按「**周日** = bit0」去写，
但这套掩码实际是「**周一** = bit0 … 周日 = bit6」：

- 时钟自己的重复页用 `1 << ((row + firstWeekday + 5) % 7)` 算勾选，
  周一（firstWeekday=1 时 row=1）算出的是 `1<<0`，周日（row=0）是 `1<<6`；
- 实机现象也对得上：工作日算出的掩码 `0x3E` 被显示成「周二 周三 周四 周五 周六」，
  整体后移一天；周一那天的那一位永远是 0 —— 所以周一 5:40 不响，
  列表里也永远看不到周一。

修法只有一行：`bit = (weekday + 5) % 7`（周一 0 … 周日 6），
「周一至周五」的掩码从 `0x3E` 改成 `0x1F`。这不是「注入没成功」——
时钟里那 8 行、勾选、保存都正常，坏的是我们算出来的那串位。

顺带把时钟列表里「重复」那一行的改写去掉了：掩码修对之后，它本来就是真实翻译，
工作日就显示「周一 周二 周三 周四 周五」，比糊一句「工作日（含调休）」更诚实，
也少一个每格都要跑的 hook。

### 二、App 联网控制：换掉一个在 iOS 16 上根本不存在的接口

1.6.1 的后台服务用 `SettingsCellular.framework` 的
`PSAppDataUsagePolicyCache` 写策略 —— 这个类在 iOS 16.6.1 上**没有**
（诊断里「后台服务 ok = 0」就是它），而且它只管蜂窝数据，管不到 Wi-Fi。
所以那个开关从一开始就是空的。

现在改成写内核的 **NECP 策略**（`NetworkExtension` 的 `NEPolicySession`）：

- 对目标 App 加一条「蜂窝 + Wi-Fi 都拒绝」的路由规则，内核按
  「这条连接属于哪个 App」匹配 —— 一次覆盖 Wi-Fi / 蜂窝 / 热点；
- **不往任何 App 里注入代码**，也就不可能让 App 崩；
- 策略挂在策略会话上，本服务一退出（注销 / 重启 / 卸载）就自动失效，
  不会留下一个用户没界面可解的状态；
- `apply` 失败会如实写进状态（界面显示「上次写入失败」+ 原因），不假装成功。

需要的权限是 `com.apple.private.necp.policies` / `necp.match`，
写在 `netd/entitlements.plist` 和打包进设备的
`layout/usr/libexec/ios16toolbox/tbnetd.entitlements`（安装脚本会用后者重新签名，
两份必须一致）。

### 三、这一版刻意**没有**做的事

- 没有新增任何桌面 / Safari hook；时钟那边反而少了 1 个（从 7 项降到 6 项）；
- 没有碰布局 / 排版 / 动画，没有新增常驻定时器。

---

## 1.6.1：节假日数据真的能取了，而且能看见「到底准不准」

1.6.0 装好后「工作日（含调休）」确实出现在时钟的「重复」里了，但设置页有一处
名不副实：那一行「立即检查一次」**只发了一条通知让桌面重算**，从头到尾没有联网。
于是用户点它，永远只能看到「没有节假日数据」，也没办法换成别的数据源。

1.6.1 把这条链路补全，只加「看得见」的东西，不加新的 hook：

### 一、设置页自己会取数据

- 那一行改名成「**立即获取节假日数据**」，点下去是真的联网取；
- 取数据发生在设置 App 进程里（它有联网权限），在后台队列执行，
  几秒内弹结果：「已更新：2026 年 39 天 · 11-29 23:02 更新 / 来源：jsDelivr 镜像」；
- 万一某些系统限制了设置联网，会自动**转交 tbnetd 再试一次**，并在结果里说清楚
  「已交给后台服务继续重试」；tbnetd 取到后会发通知让桌面立刻重算。

### 二、新页面「节假日数据与数据源」

一行摘要 → 一页看全，只做三件事：

1. **当前数据**：数据覆盖到哪一年、多少天、最后更新时间、从哪个源来的；
2. **数据源**：4 个预置镜像（jsDelivr / Fastly / Gcore / GitHub），当前用的那个
   前面打「✓」；最后一项是「自定义地址…」，可以填自己的接口，
   地址里的 `{year}` 会替换成当年年份（不写也行）；
3. **未来 7 天**：逐天列出「今天 / 明天 / 12-01 周二 · 上班（调休）· 会响」，
   直接和国务院放假安排对照，一眼就知道是不是真的按法定节假日在执行。

判定规则和桌面用的是同一套：**有数据的日子以数据为准（1 放假 / 0 调休上班），
没有数据的日子按周一到周五**。设置页只是把同一份文件、同一套规则摆出来，
不会出现「页面说会响、闹钟不响」这种两套逻辑打架的情况。

### 三、数据文件多了一种内容，但格式向后兼容

```
{ year: 2026, updated: 时间戳, count: 39,
  days:  { "2026-01-01": 1(休息) / 0(调休上班) },
  names: { "2026-01-01": "元旦" } }        ← 1.6.1 新增，只给界面显示
```

- 桌面（SpringBoard）仍然只读 `days`，`names` 和别的年份的日期都不影响它；
- 两个写数据的地方（设置页、tbnetd）都改成**合并写回**，不是整份覆盖 ——
  11、12 月会顺带取一次明年的数据（未来 7 天窗口会跨年，元旦那几天不能判错），
  两次写入不能互相冲掉；
- `year` 字段的含义没变，仍然表示「今年到底有没有数据」，决定 tbnetd 多久重试一次。

### 四、主页的 footer 会自己更新了

之前 footer 只在页面第一次构建时算一次，去时钟里勾完「工作日（含调休）」再回来，
还是那句「还没有闹钟选…」。现在每次回到主页都比一次指纹（数据 + 数据源 + 桌面判定时间），
变了才重画 —— 没变就不动，不会把用户已经滚动到的位置弹回顶部。

### 五、这一版刻意**没有**做的事

- 没有新增任何 hook（时钟那边的 7 项、桌面的 9 项一个都没动）；
- 没有碰布局 / 排版 / 动画；
- 没有在后台加新的常驻定时器：tbnetd 仍然是 30 秒心跳，
  只是心跳里的那次取数据会按设置里选的数据源走。

---

## 1.6.0：「工作日（含调休）」从「改名称」改成时钟里的**原生重复选项**

1.5.x 的做法是**在闹钟名称里写「工作日」**，插件按名字去认，再偷偷把闹钟开 / 关。
这套做法有三个没法绕过的问题，用户一句「不够直观和方便」就点到了要害：

- 用户得知道「名称里要带工作日」这条**插件自己的规矩**，这不是 iOS 该有的样子；
- 闹钟被插件关掉时，时钟列表里显示成「已关闭」，看起来像是自己坏了；
- 用户在时钟里手动开一下，过一会儿又被插件关回去，两边抢控制权。

iOS 27 的原生做法不是这样：**它是在闹钟的「重复」里多了一个「工作日（含调休）」选项**。
用户勾一下就不用管了 —— 假期不响、调休上班日照响，而闹钟本身**一直是开着的**。
1.6.0 照这个形态重做了。

### 一、界面：重复页从 7 行变 8 行

时钟 App（`com.apple.mobiletimer`，进程名 `MobileTimer`）里，
重复页是 `MTAAlarmEditSettingViewController` —— 一个只有 7 行的 UITableView
（周日 … 周六，勾选式，`maskForRow:` 把行号换成位掩码）。

新增的第 8 行「工作日（含调休）」只动三个数据源方法：

| 方法 | 改动 |
|---|---|
| `tableView:numberOfRowsInSection:` | 重复页（原方法返回 7）返回 8，其它设置页原样 |
| `tableView:cellForRowAtIndexPath:` | 第 8 行借用第 0 行的 cell 生成，再替换文字与勾选状态 |
| `tableView:didSelectRowAtIndexPath:` | 第 8 行进入 / 退出工作日模式；点其它 7 行则退出工作日模式 |

**为什么借第 0 行的 cell**：字号、文字颜色、背景色、按下高亮、深色模式表现
全都是这个页面原生的那一套，比自己 `alloc` 一个 `UITableViewCell` 更像原装。
`dequeueReusableCellWithIdentifier:` 只会给出已经离开屏幕的 cell，不会跟第 0 行抢。

另外两处只改显示：
- `MTAAlarmEditViewController` 的「重复」摘要行 → 显示「工作日（含调休）」；
- `MTAAlarmCollectionViewCell` 的 `repeatLabel` → 列表里也显示「工作日（含调休）」。

**没有 hook 任何布局方法**（`layoutSubviews` / `viewWillLayoutSubviews` 一个都没有），
也没有碰 `viewDidLoad`。

### 二、标记要等到点「存储」才落盘

用户在重复页选完「工作日（含调休）」之后**可能点「取消」**。
那一刻闹钟根本没保存，如果已经把标记写出去，桌面就会去改一个用户没打算改的闹钟。

所以选择时只改内存（进程内 `NSMutableSet`）与界面，等
`MTAAlarmEditViewController` 的 `_doneButtonClicked:` 才提交；
`_cancelButtonClicked:` 则直接丢弃。提交还要再等 0.6 秒 ——
桌面收到通知就会去读这个闹钟，读太早只会读到旧值。

标记存在 cfprefsd 的独立域 `com.zengyong.ios16toolbox.workdayalarms` 里
（`ids` / `muted` 两个键），而不是直接写文件：时钟是沙盒进程，
直接开 `/var/mobile/Library/Preferences` 下别人的文件会被拒。

### 三、真正的排程：未来 7 天的位掩码

`repeatSchedule` 是 7 个 weekday 位（周日 = bit0 … 周六 = bit6），
系统每到一天就按「这一位是不是 1」决定响不响。它表达不了「法定节假日」。

但**未来 7 天恰好把 7 个 weekday 各覆盖一次**，所以：

```
第 i 天要不要响  →  写进「第 i 天那个 weekday」的位
```

这样算出来的掩码能让接下来 7 天全部正确。每过一天窗口往前滑一天，重算一次即可。
任何时刻重算都是对的 —— 不依赖「闹钟响过之后」这个时间点，也不依赖深夜定时器
（设备睡着时定时器根本不走）。

于是闹钟在时钟里**永远是开着的**，这才是跟 iOS 27 一致的表现。

重算的触发点：桌面启动后 25 秒、每 30 分钟、设置页取到新数据后、
时钟里刚提交一次改动（Darwin 通知）。

**唯一的例外**：未来 7 天全是休息日（国庆 + 中秋可能连休 8 天）。
那时掩码会算成 0，而 0 = 不重复 = 一次性闹钟，语义会被改坏。
这种情况退回「周一至周五 + 临时静音」，并且只静音我们之前开着的那些 ——
用户在时钟里主动关掉的闹钟不会被我们打开。

### 四、为什么健康 App 的「睡眠定时」这一版没做

用户提到「健康 → 睡眠 → 所有定时 → 使用日期里也要有法定节假日（含调休）」。
这一版没有做界面注入，原因是它会违反「不得影响现有功能」这条底线：

1. 健康 App 的睡眠定时编辑是 **SwiftUI**，没有可以安全插一行的 UIKit 数据源；
2. 睡眠定时的主数据是 HealthKit 里的 `HKSleepSchedule`（存在健康数据库里），
   时钟里看到的那个「睡眠｜起床」闹钟只是它派生出来的。插件改派生闹钟，
   健康 App 下次同步会**覆盖回去**；
3. 要真正改 `HKSleepSchedule` 得走 HealthKit 写入权限，插件没有；
   绕过权限直接写健康数据库，会让健康数据处在半截状态 —— 这是不可逆的。

所以这一版只在**时钟**里做了完整的「工作日（含调休）」。睡眠定时仍然可以在
时钟里另建一个「工作日（含调休）」闹钟来达到同样的效果（睡眠定时的起床闹钟
本来就是一个普通闹钟）。

---

## 1.5.1：复核 1.5.0 后修掉 6 处「工作日闹钟会静默失效」的问题

1.5.0 是照着头文件推的，没有真机验证。发出去之后又把整份代码过了一遍，
发现六处会让这个功能**看起来在跑、实际永远不动闹钟**（或反过来把闹钟关到底）
的问题。这一版只改这六处，其它功能一行没动。

| # | 问题 | 后果 | 修法 |
|---|---|---|---|
| 1 | 枚举闹钟的兜底用了 `nextAlarmsForDateSync:` | 它只返回**启用中**的闹钟。插件把一个闹钟关掉后，它就从列表里消失 —— 放假结束后再也开不回来，而且没有任何报错 | 只认 `-alarms` 一族（返回全部闹钟，含已关闭的）；一个都拿不到就让功能不生效，绝不猜 |
| 2 | `MTAlarmManager` 只尝试一次，失败结果被永久记住 | 桌面启动 25 秒时 MobileTimer 可能还没加载进来，那一次失败 = 整个桌面生命周期不再尝试 | 失败不缓存，120 秒内最多重试一次 |
| 3 | `hour` / `minute` 读不到就直接返回 -1 | 于是永远按「今天」判定，放假前一晚把闹钟打开 → 假期当天照样响 | 增加 `nextFireDate` 兜底：它的时刻就是闹钟时刻，算「今天过没过」完全等价 |
| 4 | `updateAlarm:` 的变体只接受「剩余参数全是对象」的签名 | `...withCompletion:source:` 这种（source 是枚举）会被整条跳过，一个闹钟都改不了 | 按方法签名逐字段填：block 填空 block、其它对象填 nil、枚举填 0 |
| 5 | 半小时定时器挂在 `CFRunLoopGetCurrent()` | dylib 构造器不一定在主线程跑，挂在别的 run loop 上就永远不触发（症状是「只有开机那一次生效」） | 固定挂 `CFRunLoopGetMain()` |
| 6 | 状态文件「有没有变化」只比新字典里的键 | 旧版本留下的键永远判成「没变化」，那个键再也清不掉 | 双向比较 + 先比键数量 |

另外补了一条纯保险的兜底：把匹配过的闹钟 ID 记在 `...workdayids.plist` 里，
万一某次枚举列表里一个都没匹配到（说明这个版本的 `-alarms` 可能也只给启用中的），
就按 ID 用 `alarmWithIDString:` 逐个取回来再判定。它不影响正常路径，
只在「本该匹配到却匹配不到」时才生效。

另外两处与功能无关的修正：

- tbnetd 取节假日数据的镜像顺序改成 **jsDelivr 优先**，`raw.githubusercontent.com`
  放最后 —— 后者在国内经常被污染，每次都要等满 15 秒超时。
- 设置页文案补上一句必须做对的设置：**闹钟的「重复」要选「每天」**。
  只勾周一到周五的话，调休上班那天它本来就不会响，插件也变不出来。

（1.5.0 的内容见下一节。）

---

## 1.5.0：新增「工作日（含调休）闹钟」，删掉 Safari 探针与重启按钮

### 新增：工作日闹钟

iOS 26/27 的「工作日（含调休）」闹钟在 iOS 16 上不存在。这一版用插件补上，
体验对齐：**设置一次，之后放假/周末自动不响，调休上班日照常响。**

实现分两个进程，各自只做自己能做的事：

| 环节 | 进程 | 做法 |
| --- | --- | --- |
| 取法定节假日数据 | `tbnetd`（root 守护） | 从 holiday-cn（每年国务院公告后更新，含调休补班日）下载当年 JSON，三个镜像依次尝试，写成本地缓存 |
| 开关系统闹钟 | SpringBoard | 桌面自带 `com.apple.private.mobiletimerd` 权限，用 `MTAlarmManager` 把名称含「工作日」的闹钟按判定结果打开/关闭 |

**为什么不用 hook：** 只读缓存字典 + 调一次私有接口，任何一步拿不到就放弃，
既不 hook 布局也不注入 mobiletimerd —— 最坏情况是功能不生效，不是死机。

**时序为什么要这样设计：** 手机整夜睡眠时定时器不会执行，所以不能指望
「凌晨 0 点改闹钟」。这里的规则是「一旦今天的闹钟已经响过，就把状态切成
明天」—— 于是无论白天、睡前还是凌晨执行，设置的都是「下一次该不该响」，
一天里只要执行过一次就是对的（定时器每 30 分钟一次，另外每次改开关、
设置页取到新数据后也会立刻重算）。

判定规则：有当天数据就按数据（放假=关、调休上班=开）；没有数据按周一到周五。

**用之前必须做对的一件事：** 闹钟的「重复」要选**每天**。只勾周一到周五的话，
调休上班那天它照样不会响 —— 插件能把闹钟打开，但没法让一个「只在工作日重复」
的闹钟在周六响。名称里要带「工作日」三个字（如「工作日 7:00」），插件按这个匹配。

**实现上刻意避开的一个坑：** 枚举闹钟只认 `-alarms`（返回全部闹钟，含已关闭的）。
不能用 `nextAlarmsForDateSync:` 这类「下次会响的闹钟」接口 —— 它们只返回启用中的
闹钟，我们把它关掉之后它就消失，于是永远开不回来（放完假闹钟不响，还是静默的）。

### 删除：Safari 探针与「重启 Safari」

不是只删掉两行按钮，而是整条链路一起删：

- 设置页两行按钮、`TBRowRelaunchSafari` / `TBRowSafariProbe` 两个行标识与处理分支
- `TB_NOTIFY_PROBE` / `TB_NOTIFY_RELAUNCH_SAFARI` 两个通知常量
- `TBPostSafariProbe` / `TBAnswerSafariProbe` / `TBOnSafariProbe` / `TBOnSafariAlive`
  以及 `gTBProbe*` 三个文件级静态变量、`TBAddDarwinObserver` 辅助函数
- `tbnetd` 里结束 MobileSafari 的 `TBKillProcessNamed` / `TBOnRelaunchSafari` 及观察者
- 诊断页「Safari 探针」一节改名为「Safari 注入」，指引改成「打开一次 Safari」

保留的是「Safari 报告接管了几项 hook」这条诊断（走 `hooks/` 通道，与探针无关）。

### 文案

设置页与 `control` 的说明都改短了：每个分组一两句话，不再写排查步骤。

---

## 1.4.0：移除「iPad 风格浮动 Dock」与「最近使用图标」，并清掉全部运行时探针

> **1.4.1**：修掉 `prefs/Resources/Root.plist` 里残留的「iPad 风格浮动 Dock」开关。
> 那是设置页的兜底 specifier；虽然正常路径不会用到它，但它会让「已删除的功能」
> 继续出现在 plist 里，属于自相矛盾，一并删掉。功能代码与 1.4.0 完全一致。

1.2.0 ~ 1.3.0 一共十二版都在修「横屏 App → 回桌面，Dock 里最近使用图标先错位一下」。
数量、槽位、集合、动画、间距、几何全部试过，模型 3 / 视图槽位 3 / 实际图标 3
完全一致时仍然错位。**功能本身没有可控的收敛点，用户决定放弃**。

### 移除的功能

- 「iPad 风格浮动 Dock」（`+isFloatingDockSupported` → YES 那套）
- 「浮动 Dock 最近使用图标」（关闭 / 1 / 2 / 3 个）

桌面回到系统原生 Dock。**透明 Dock 保留**，仍然只作用于普通 `SBDockView`。

### 一起删掉的 hook（现在一条都不剩）

```
SBFloatingDockController                +isFloatingDockSupported
SBFloatingDockPlatterView               -setBackgroundView:
SBFloatingDockDefaults                  -recentsEnabled / -setRecentsEnabled:
SBFloatingDockSuggestionsModel          -initWithMaximumNumberOfSuggestions:… / -maxSuggestions
                                        -recentDisplayItemsController:shouldAddItem:
SBFloatingDockSuggestionsViewController -initWithNumberOfRecents:…
                                        -dockViewDidBecomeVisible（只读观测）
```

### 一起删掉的运行时代码（都是这个功能的附属品）

| 删除项 | 原来的开销 |
|---|---|
| 几何自检 `TBGeo*` | 遍历整棵 SpringBoard 视图树 + `presentationLayer` 对比，每次 Dock 出现最多 240 条日志 |
| ivar 清单打印 `TBDockDumpIvarsOnce` | `class_copyIvarList` 逐个读值，纯诊断 |
| 开关/数量 0.6 秒快照 + `TBDockApplyNow` + 三次复核定时器 | 每次改设置 3 个定时任务、若干次 ivar 写入 |
| 全进程类清单转储 `TBSafariDumpCandidates` | `objc_copyClassList` + 每个类 `class_copyMethodList`，最多 60 行日志 |
| Safari 拦截回调的裸 `TBLog` | 地址栏每敲一个键写一行盘 → 改成 60 秒节流 |
| tbnetd 的 3 秒日志转发定时器 | 每 3 秒遍历几百个 App 容器并逐个 stat（一天 28800 次）→ 合并进 30 秒心跳 |

另外：`-change` 通知以前**任何**开关变化都会把整个 SpringBoard 视图树递归走一遍，
现在先比较「透明 Dock / 手势横条」两个值，没变就一次遍历都不做。

### 结果

- 安装包 190796 B → 169134 B（dylib 从约 300 KB 降到 273 KB）
- 桌面进程少挂 5 组 hook（浮动 Dock / 最近使用的全部），且**没有任何一条挂在排版回调上**
- arm64 / arm64e 双切片里：`SBFloatingDock*`、`_numberOfRecents`、`RecentAppCount`、
  `numberOfPortraitColumns`、`viewWillLayoutSubviews` 全部为 0

---

## 0-000000. 1.3.0：浮动 Dock 整段按 FloatingDockXVI 重写（删掉我们自己的做法）

1.2.5 ~ 1.2.15 一共十一版在调「旋转回桌面时最近使用图标错位」，用户的原话是
「在这个上面浪费了太多时间了」。所以这一版不再调参数，而是**把我们自己那套
实现整段删掉，按对照实现 FloatingDockXVI 的原理重写**。

### 删掉了什么（每条都在真机日志里证明过没有作用，或只有风险）

| 删除项 | 原因 |
|---|---|
| `SBDockView -layoutSubviews` hook | 我们在系统排版回调里改视图状态 —— 这是「同一次过渡跑两遍布局」唯一的可能来源 |
| `SBFloatingDockSuggestionsViewController -viewDidLoad` hook | 运行时改视图容量；1.2.13 日志里 `_numberOfRecents 3 → 0` 之后紧跟着 3 个孤儿 `SBIconView(-2,-2)` 和那次安全模式 |
| 所有 `_numberOfRecents` / `_maxRecents` / `_recentCount` 写入 | FloatingDockXVI 从不写这些字段；容量只在 init 注入一次 |
| `TBHookRecentGetters` 名字扫描 | 扫五个类、凡名字带 recent 的 getter 都试一遍 —— 作用面十几个未知方法，1.2.9 安全模式的地基 |
| `SBRootFolder` / `SBRootFolderWithDock -supportsDock` | 日志：`方法不存在` / `不存在（跳过）` |
| `SBFloatingDockIconListView +maxIcons` → 8 | 日志：`未接管（方法不存在）` |
| `SBFloatingDockView -maximumInterIconSpacing` | 1.2.12 起就只是原样返回系统值，hook 是纯负担 |
| 几何自检里的 `maximumIconCount` 探针 | 注释自己写着「可能触发惰性布局度量」，却在过渡动画里问它 |

### 现在剩下的 hook（与 FloatingDockXVI 一一对应）

```
SBFloatingDockController                +isFloatingDockSupported  → YES
SBFloatingDockPlatterView               -setBackgroundView:       → 透明 Dock
SBFloatingDockDefaults                  -recentsEnabled / -setRecentsEnabled:
SBFloatingDockSuggestionsModel          -initWithMaximumNumberOfSuggestions:…   容量注入
                                        -maxSuggestions                          数量
                                        -recentDisplayItemsController:shouldAddItem:  排除 Handoff
SBFloatingDockSuggestionsViewController -initWithNumberOfRecents:…              槽位注入
```

外加一个**只读**观测点 `-dockViewDidBecomeVisible`（只写诊断日志，不改任何状态）。

### 透明 Dock 换成 FloatingDockXVI 的做法

原来是「每跑一次布局就去找背景、改 `hidden`」。现在照搬：

```objc
- (void)setBackgroundView:(id)v {
    %orig;
    if (hideDockBG) self.backgroundView.hidden = YES;
}
```

也就是「换背景的那一刻顺手把它藏掉」，之后不论排版怎么跑背景都不会再冒出来，
而且完全不碰布局。开关在运行时切换时，由 `TBRefreshSpringBoardVisuals`
主动走一遍所有 `SBFloatingDockPlatterView`（不依赖任何布局回调）。

---

## 0-0000000. 1.2.15：把「透明 Dock」的样式应用移出 layoutSubviews（错位是「整排横向滑一下」）

1.2.14 的日志证明了一件事：**数值这条路彻底走完了**。

```
20:43:21.923  建议模型创建：容量 3 → 3        ← 系统自己就是 3，我们没改
20:43:21.926  _numberOfRecents(Q)=3
20:43:21.988  _maxSuggestions(Q)=3 · _recentsEnabled(B)=1
20:43:21.988  Dock 出现：容量 3（模型 3 · 视图槽位 3）
```

**模型、视图槽位、实际图标数三者完全一致 —— 仍然错位。** 所以这不是
「数字不一致」问题，而是纯几何问题。

### 用户确认的症状

「图标先在偏左/偏右的位置，再滑到正确位置；最终完全正确，只有那一下不对。」
—— 是**整排图标横向滑动**，不是内容错乱。

### 宽度一算就对上了

| 状态 | platter | 主列表 | 建议列表 | 图标间距 |
|---|---|---|---|---|
| 关闭最近使用 | 343×94 | 325（4 个） | — | 77 |
| 开启 3 个 | 343×56 | 194 | 148 | 46 |

`194 : 148 ≈ 4 : 3`，也就是 **主列表宽度 = platter 宽 × 4/7**。
只要有一次布局把建议块当成 0 个图标，主列表就独占 343pt，4 个图标立刻散成
77 间距；下一次布局按 4:3 收回 194 → **整排图标横向滑回去**。
这与用户描述的「先偏左/偏右，再滑到正确」完全吻合。

### 为什么会有两次布局

`TBDockApplyStyle`（透明 Dock）会改 `backgroundView` 的 `hidden` / `alpha`。
它原来是在 **`SBFloatingDockView -layoutSubviews` 内部同步**执行的 ——
在布局回调**正在跑**的时候改子视图的 `hidden`，会立刻让这次布局失效，
系统于是在同一次过渡里再跑一遍布局，Dock 就按两套宽度各摆一次图标。

改动：

| # | 改动 |
|---|---|
| 1 | `tb_dockLayoutSubviews` 里不再同步调 `TBDockApplyStyle`，改成 `TBScheduleDockStyle` 推到下一轮 runloop（用 pending 标志合并，一次过渡最多排一个）。`hidden` 最终结果完全一样，但不再有「布局中途改视图状态」 |
| 2 | 几何自检以前只盯 Dock **尺寸**变化 —— 而旋转回桌面时 Dock 尺寸一直是 390×77，变的只有 y（856 → 767），所以「横向滑一下」那一帧六轮都没采到过。现在**位置变化也触发**，节流 0.12s → 0.06s，上限 120 → 240 条 |

`TBDockApplyStyle` 在 `didMoveToWindow` 里仍然同步执行（那不是布局回调，
样式要尽早生效），所以「透明 Dock 关掉后恢复背景」不受影响。

### 安全性

- **hook 安装集合与 1.2.14 完全一致**（`git diff` 无一行 `TBInstallHook` 变化）。
- 这次改动是**减少**在系统回调里做的事（同步改状态 → 延迟一拍），不是增加。
- 危险 selector 双切片仍为 0。

### 请这样验证

1. 3 个最近使用 → 横屏 App → 转竖屏 → 回桌面，看整排是否还会横向滑。
2. 如果还滑，日志里新增的 `Dock 位置变化` 快照会抓到那一帧 ——
   直接看两件事：**是不是出现了一次 `SBFloatingDockIconListView (24,… 325x94)`**
   （那就是建议块瞬时归零），以及那次快照里 `SBDockSuggestionsIconListView` 的宽度。
3. 顺便确认「透明 Dock」开关仍然正常（开 → 背景消失；关 → 背景回来）。

## 0-00000000. 1.2.14：修掉「切换最近使用开关偶发进安全模式」，并缩小写 ivar 的作用面

1.2.13 的诊断日志里有三条互相对得上的证据，第一次把「错位」和「安全模式」
指到同一个地方 —— **运行中改容量**。

### 证据

```
20:32:22.665  dock |   视图槽位（开关变更）：_numberOfRecents 3 → 0
20:32:23.799  geo  |   SBDockSuggestionsIconListView (341,729 0x94)
                       SBIconView (-2,-2 60x60)
                       SBIconView (90,-2 60x60)
                       SBIconView (44,-2 60x60)
```

- 列表宽度已经是 **0**（说明容量改成功、系统把它收掉了），但列表里**还挂着
  3 个 `SBIconView`**，坐标是 `(-2,-2)` / `(44,-2)` / `(90,-2)` —— 没被清掉的
  **孤儿图标视图**。它们被 0 宽度裁掉所以看不见，可下一次性重算布局时会被
  重新摆一遍 —— 这就是「错位一下才正确」的载体。
- 紧邻的前一毫秒，我们在**列表里还挂着 3 个图标视图**的时候把槽位写成了 0，
  又在**同一轮 runloop** 里调 `_reloadRecentsAndSuggestions`。这个
  「容量先说 0、视图里还有 3 个」的中间状态被重建流程撞上，就是那次注销进
  安全模式的特征。
- 用户侧对照也吻合：**关闭最近使用不会错位**（0 个时没有图标可错）、
  **改成 3 个还是错位**（走的就是这条运行中改容量的路）。

### 改了什么

| # | 位置 | 改动 |
|---|---|---|
| 1 | `TBDockApplyNow` | 写入顺序重排：**先只改模型的 `_maxSuggestions` / `_recentsEnabled`**（纯数据）→ 值真的变了才 `_reloadRecentsAndSuggestions`（让系统按正常 data source 路径增删图标视图，不留孤儿）→ **视图槽位推迟到下一轮 runloop 再写**，那时列表已按新容量收敛完，写一个数字只是对齐 ivar，不产生中间状态 |
| 2 | `tb_suggVCViewDidLoad` | **删掉「原实现之后」那次槽位改写**，只保留「原实现之前」那次。之前那次子视图还没建，原实现会按新值建（等价于 init 注入，是 init hook 装不上时的兜底）；之后那次是「视图树按 A、ivar 说 B」，下一次布局先按 A 铺再按 B 收 |
| 3 | `TBDockApplyNow` | 加**防重入**（`gTBDockApplying`）：开关通知可能连发，0.5s / 2.0s 两次复核也会叠上来；同时**值没变就不重建**，三次复核里另外两次真正变成零开销 |
| 4 | `TBDockFixVCSlots` | 目标值改用 pinned 值（和所有 getter 同源），并夹到 `0…3`，避免一次读偏好失败写出「模型 3、槽位 1」 |
| 5 | `dock` 日志 | `Dock 出现` 那行补上**视图槽位**：`容量 3（模型 maxSuggestions 3 · 视图槽位 3）`。之前只有模型侧的数字，看不到两者分叉 —— 而那正是错位最可能的形态 |

### 安全性

- **hook 安装集合与 1.2.13 完全一致**（`git diff` 里没有一行 `TBInstallHook`
  变化）。这一版没有新增任何 hook 面，只减少了写 ivar 的时机。
- 危险 selector（`numberOfPortraitColumns` / `viewWillLayoutSubviews`）
  在产物里双切片仍为 **0**。
- 全流程都在 `@try/@finally` 里，防重入标志一定会被释放。

### 请这样验证（两步，各 30 秒）

1. 「最近使用」设 **3 个** → 横屏 App → 转竖屏 → 上滑回桌面，看是否还错位。
   若还错位，日志里新增的 `视图槽位` 会直接告诉我们模型和视图是不是分叉了。
2. 在设置里把「最近使用」**关掉再打开**各一次 → **不应该**再有任何注销/安全模式。
   日志里应看到 `跳过重建`（值没变）或正常的一次重建，且 `_numberOfRecents`
   的改动出现在重建**之后**。

## 0-0000000000. 1.2.13：不再猜了，把那一刻的几何量出来（只读，行为零变化）

1.2.8 到 1.2.12 一共改了三处「值」（容量注入、槽位纠正、图标间距），五次都被
真机否定。1.2.13 **不改任何行为**，只加两样只读探针：

| # | 探针 | 输出 |
|---|---|---|
| 1 | Dock 出现的那一刻，把 Dock 容器整棵子树里所有 `*Dock*` / `*Suggest*` / `*IconList*` / `*IconView*` 的**窗口坐标、缩放、hidden、容量、是否随方向变化**记到日志 | `geo` 分组 |
| 2 | 我们比参照实现多出来的三个 hook（`SBRootFolder -supportsDock`、`SBRootFolderWithDock -supportsDock`、`+[SBFloatingDockIconListView maxIcons]`）到底装上没有 | `dock` 分组 |

第 1 条为了分清两种完全不同的病因，会同时记两套坐标：

- **布局目标值**（`view.layer.frame`）—— 系统认为图标该在哪；
- **屏幕上此刻真实画在哪**（`presentationLayer.frame`）—— 用户眼睛看到的。

两者不一致 → 是动画还没走到位；两者一致但位置都不对 → 是布局算错了。

采样点有两个触发源：Dock 出现时的前 4 次回调（外加 `+0.10s` / `+0.35s` 两张），
以及 Dock 的 bounds 变化（每 0.12 秒最多一张）—— 后者专门覆盖「桌面自己在转、
Dock 已经在屏上」这种不会触发 `dockViewDidBecomeVisible` 的情况。
每张最多 22 行，内容完全相同就丢弃（不刷屏），全程最多 120 张。

安全性：全部只读 —— 不写任何属性、不调用 layout、不接管任何布局方法；
`maximumIconCount` 这个可能触发惰性度量的 getter 每个类只问一次。
危险 selector（`numberOfPortraitColumns` / `viewWillLayoutSubviews`）在产物里
双切片仍然为 0。

### 顺带请做一次 30 秒的对照实验

把设置里的「最近使用」临时改成 **关闭**，再复现一次「横屏 → 竖屏 → 回桌面」：

- **关闭后不错位** → 错位只和「最近使用」这一块有关，方向明确；
- **关闭后照样错位** → 跟最近使用完全无关，是浮动 Dock 本身的几何问题，
  那就该往 Dock 容器/platter 那条线查，而不是继续在 recents 上花时间。

## 0-000000000. 1.2.12 修了什么（删掉写死的图标间距；让「最近使用」开关的 ivar 与 getter 一致）

1.2.11 的只读自检给出一条决定性的反证：把「最近使用」设成 **3** —— 也就是系统
默认值、我们一个数字都没改 —— 错位照样 100% 出现：

```
19:56:20.954  建议模型创建：容量 3 → 3          ← 没改动
19:56:20.967  _numberOfRecents(Q)=3            ← 没改动
19:56:21.032  Dock 出现：容量 3（maxSuggestions 现存 3）
```

也就是说：**数量、槽位、集合、动画这四条路全部可以排除。** 既然如此，还能让
图标落到错位置的东西，只剩「我们自己造的几何量」。

1.2.12 只动两处，都是「把我们自己加的东西退回给系统」：

| # | 原来 | 现在 | 为什么 |
|---|---|---|---|
| 1 | `-[SBFloatingDockView maximumInterIconSpacing]` 固定返回 **12.0** | 原样返回系统的值，并记一行「系统原值」 | 这是整个工程里最后一个凭空造出来的几何常量。间距直接决定浮动 Dock 的内容宽度、图标落点与缩放比例；一旦和系统自己的算法对不上，横竖屏各自重算一次就会「先按一个宽度铺、再按另一个宽度收」 |
| 2 | 只接管 `recentsEnabled` 的 **getter** | getter + setter 都接管，并把模型里的 `_recentsEnabled` ivar 对齐一次 | 读 getter 的代码看到 YES、直接读 ivar 的代码看到 NO —— 同一个开关两个答案，排版自然对不上。对照实现 FloatingDockXVI 就是 getter + setter 一起接管 |

顺手去掉一处副作用：`currentDisplayItems` / `currentRecentDisplayItems` 这两个
「惰性计算入口」以前会在每次 Dock 出现时被我们调用来写日志，现在改成直接读 ivar
（纯内存读，不触发任何计算）。

**没有新增任何布局 hook**：没有 `numberOfPortraitColumns`、没有 `maximumIconCount`、
没有 `viewWillLayoutSubviews`，也没有全类扫描。hook 集合 = 1.2.11 的集合 + 一个
`-setRecentsEnabled:`（`id, SEL, BOOL` 三个参数，最简单的那种 setter）。

### 装好后看这两行

```
dock | Dock 图标间距：系统原值 XX.XX（1.2.12 起不再改写）
dock |   SBFloatingDockDefaults 的 setRecentsEnabled: 已接管（与 getter 一致）
```

第一次出现「最近使用开关 ivar 已对齐：0 → 1」也是正常的 —— 那说明系统存的
原始值和 getter 确实不一致，这次被我们对齐了。

## 0-00000000. 1.2.11 修了什么（只挂一次 `viewDidLoad`，外加一份只读自检）

1.2.10 把 1.2.9 的改动全部撤回后，错位依然 100% 复现 —— 这反过来确认了一件事：
**问题确实在「最近使用按几个槽位排版」，而不是值、不是集合、也不是动画。**
1.2.9 的方向没错，错在手段（把 hook 挂到了每次布局都跑的 `viewWillLayoutSubviews` 上）。

这一版只做两件事：

| # | 做法 | 为什么安全 |
|---|---|---|
| 1 | 挂 `-[SBFloatingDockSuggestionsViewController viewDidLoad]`，在**原实现前后各纠正一次** `_numberOfRecents` 这类槽位 ivar | `viewDidLoad` 每个 VC 只跑一次，不在排版热路径上；只写「存在且类型是整数」的 ivar（写前读一次、写后记前后值） |
| 2 | Dock 出现时把建议模型 / 建议视图控制器的 **ivar 清单**（名字、类型、当前值）打一行到日志 | 纯只读，每个类最多打一次 |

第 1 条同时修好了一个一直没被发现的漏洞：`gTBDockVC` 以前只在 VC 的 init hook 里赋值，
可那条 init 在 16.6.1 上从来没被调用过 —— 也就是说**改设置时同步槽位那一步其实一直是空转**。
现在从 `viewDidLoad` 拿到 VC，改设置就能真的同步。

### 怎么看这一版是否命中

日志里会出现这样一行（只出现一次）：

```
dock | 建议视图控制器 SBFloatingDockSuggestionsViewController 的 ivar：_numberOfRecents(Q)=3 ... 
```

紧接着是：

```
dock |   视图槽位（加载视图前）：_numberOfRecents 3 → 1
```

- **两行都有** → 槽位确实从 3 改成了 1，错位应当消失；
- **只有 ivar 那一行** → 里面没有 `_numberOfRecents`，说明真正的字段叫别的名字。把那一行发我，
  下一版直接照着改（不再猜）；
- **两行都没有** → 这个类在 16.6.1 上不叫这个名字，那就只剩「改设置时同步」这条路可走。

## 0-0000000. 1.2.10 修了什么（1.2.9 的安全模式是我造成的，那些 hook 全部撤回）

1.2.9 装完注销直接进安全模式。这一版把它造成的问题全部撤回，并且把「最近使用」
的接管面收窄到只改容量本身。

### 1.2.9 为什么会安全模式

1.2.9 为了「总得有一刀生效」，在 SpringBoard 的**排版关键路径**上加了三处：

| 加在哪 | 为什么危险 |
|---|---|
| `-[SBIconListView maximumIconCount]` | 桌面每一页、每个文件夹、Dock、Spotlight 的图标列表都是它的子类，构造与重排都要问它要容量。签名或返回类型只要有一处对不上，就是启动即崩 |
| `-[SBIconListGridLayoutConfiguration numberOfPortraitColumns]` | 布局配置对象，排版时被高频调用；hook 里还额外 `objc_msgSend` 了 `numberOfPortraitRows`，等于在热路径上又插一层 |
| `-[SBFloatingDockSuggestionsViewController viewWillLayoutSubviews]` | 在布局发生**之前**直接写 `_numberOfRecents` ivar。一旦这个 ivar 的含义或类型和名字不一致，就是写坏内存 |

还有一处更隐蔽的：1.2.9 加了「无条件遍历所有类名」的安装逻辑。
`dockViewDidBecomeVisible` 的原始实现只有一个全局指针（`tb_orig_dockDidBecomeVisible`），
原来只会装到一个类上，所以没事；全类扫描之后，凡名字含 `Suggestions` 的类都会被尝试安装 ——
**第二个类装上时会把指针覆盖成「已经是我们自己的 IMP」**，第一个类的调用于是走进自己的
hook，无限递归 → 栈溢出 → SpringBoard 崩溃 → 安全模式。

为一个「可能有用」的观测点把整个桌面排版链赌上，这个代价完全不该付。

### 1.2.10 做了什么（只减不增）

1. **撤回**上面三处 hook 与全类扫描，回到 1.2.8 已被真机验证「能正常进桌面」的 hook 集合；
2. 给 `dockViewDidBecomeVisible` 加「只装一次」守卫，从机制上消灭上面那条递归风险；
3. **收窄**「名字里带 recent 的 getter 一律改成所选数量」这条老规则 —— 这才是错位最可能的来源：
   这些类上有 recent 字样、含义却不是容量的 getter（列偏移、间距、可见条数、索引…），
   被强行改成 1 之后，Dock 就按错的数字去排版。现在只改
   `maxSuggestions` / `_maxSuggestions` / `maxRecents` / `numberOfRecents` / `maxRecentCount`，
   其余一律原样返回（只在诊断日志里记一行名字，方便下一轮定位）。

对照组能说明问题：**FloatingDockXVI 只改 `maxSuggestions` 一个名字，从来不错位。**
差别就在作用面。

## 0-000000. 1.2.9 修了什么（视图侧那一刀没装上 —— 改在图标列表层定容量）

> **这一版会让 SpringBoard 进安全模式，已作废，请勿安装。** 原因是下面这些 hook 踩在
> 桌面排版的关键路径上，详见 1.2.10 一节。

1.2.8 的真机日志只有一句话有用：

```
18:10:23.624  建议模型创建：容量 3 → 1        ← 模型侧注入成功
（整份日志里没有任何「建议视图创建」）          ← 视图侧一次都没生效
```

也就是说：**模型**已经知道「最多给 1 条」，但 **recents 那块视图的排版槽位
仍然是系统的 3**。平时只显示 1 个看不出差别；一旦横竖屏切换要重算布局，
系统先按 3 个槽位定位置、再按 1 个收回来 —— 就是最后那一下错位。

### 为什么 1.2.8 的那一刀没装上

两个原因叠在一起：

1. 1.2.8 只对 5 个**写死**的类名调用了挂载逻辑
   （`SBFloatingDockDefaults` / `SuggestionsModel` / `Controller` / `View` /
   `IconListView`），`SBFloatingDockSuggestionsViewController` 不在里面；
2. 唯一的「按名字扫全类」分支外面套着 `if (!gTBDockGotMax)` ——
   而 `maxSuggestions` 恰好已经接管到了，于是这个分支**从来没执行过**。

### 1.2.9 的改法（三条路同时走，都不碰布局属性）

| # | 位置 | 做法 |
|---|---|---|
| 1 | 安装阶段 | **无条件**扫全类列表，把所有名字含 `FloatingDock` / `DockSuggestion` 的类都过一遍，并把 recents 相关的类名写进日志；`TBInstallHook` 自带「已装过就跳过」，重复扫描不会重复挂载 |
| 2 | `-[SBIconListView maximumIconCount]` | 只在「类名同时含 Dock 和 Suggest」时返回目标数量 —— recents 图标列表的容量从此一直是 1，不是 3 |
| 3 | `-[SBFloatingDockSuggestionsViewController viewWillLayoutSubviews]` | 若这个类存在，**每次布局前**把 `_numberOfRecents` 纠正成目标数量。不依赖 init，类怎么被创建都能改对 |

外加一个**纯观测**（不改值）：`-[SBIconListGridLayoutConfiguration
numberOfPortraitColumns]` 在 `rows == 1` 时记一行「竖屏 1 行 × N 列」，
用来确认 Dock 的真实布局配置。

### 日志新增（下次判断依据）

```
dock |   扫描到 SBFloatingDockSuggestionsModel
dock |   扫描到 SBFloatingDockSuggestionsViewController
dock |   SBFloatingDockSuggestionsViewController 已接管（每次布局前纠正槽位）
dock | 容量：SBDockSuggestionsIconListView 最多 3 → 1 个
dock | 视图槽位：_numberOfRecents 3 → 1
dock | Dock 布局：竖屏 1 行 × 4 列
```

- 「扫描到 …ViewController」都没出现 → 这个类不在 SpringBoard 进程里，
  那就只剩下 `maximumIconCount` 一条路；
- 「容量：… 最多 3 → 1」出现而仍错位 → 容量不是问题，看「Dock 布局：1 行 × 4 列」
  这一行，说明固定 Dock 是 4 列，需要再查列数与图标数的关系。

**没动的**：图标数量逻辑（关闭/1/2/3）、透明 Dock、手势横条、资源库、电池健康、
Safari 拦截链路、诊断日志页面 —— 全部保持 1.2.8 的行为。

---

## 0-00000. 1.2.8 修了什么（对照 FloatingDockXVI：容量必须「创建时」就注入）

> 1.2.8 的模型侧注入是对的（日志确认 `容量 3 → 1`），但视图侧那一刀没装上，
> 真正补齐的是 1.2.9。本节保留，因为「容量要从创建时就定」这个结论仍然成立。

1.2.7 摘掉动画后**仍然错位**，说明那一帧不是补间画出来的。于是把开源实现
[nahtedetihw/FloatingDockXVI](https://github.com/nahtedetihw/FloatingDockXVI)
的 `Tweak.xm` 拉下来逐行对照 —— 它在同一台机器上实测不闪、不错位。

### 它到底做了什么（只有 4 件事，一行都不碰布局）

| # | 位置 | 做法 |
|---|---|---|
| 1 | `+[SBFloatingDockController isFloatingDockSupported]` | 返回 `YES`（iPhone 上开启浮动 Dock） |
| 2 | `-recentsEnabled` / `-appLibraryEnabled`（`SBFloatingDockDefaults`） | 按样式返回常量 |
| 3 | `-[SBFloatingDockSuggestionsModel initWithMaximumNumberOfSuggestions:iconController:recentsController:recentsDataStore:recentsDefaults:floatingDockDefaults:appSuggestionManager:applicationController:]` | **把第一个参数换成 `maxRecents` 常量**；`-maxSuggestions` 也返回同一个常量 |
| 4 | `-[SBFloatingDockSuggestionsViewController initWithNumberOfRecents:iconController:applicationController:layoutStateTransitionCoordinator:suggestionsModel:iconViewProvider:]` | **把第一个参数换成同一个常量** |

关键差异：**它从不接管 `currentDisplayItems` / `currentRecentDisplayItems`，从不改
ivar，也从不摘动画。** 它只是在对象「出生」的那一刻，把「这块按几个槽位排版」
这个数字改掉。

### 我们以前漏的那一层

系统里有两个数字是在**创建对象时当参数传进去**的：

- `SBFloatingDockSuggestionsModel` 的「最多给几个建议」；
- `SBFloatingDockSuggestionsViewController` 的「按几个 recent 槽位排版」。

1.2.7 及以前，我们只把 `maxSuggestions` 这个 **getter** 改成 1，初始化时传进去的
仍是系统默认值（iPad 布局下通常是 4）。于是「槽位 4 个」和「实际图标 1 个」
长期不一致：平时看不出来，一旦横竖屏切换要重算布局，系统先按 4 个槽位铺一遍、
再按 1 个收一遍 —— 用户看到的就是**错位一下再归位**。

### 1.2.8 的改法

**新增**（全部集中在 `Hooks.m` 的 Dock 段）：

1. 接管上面 ③ ④ 两个 `init`，把第一个参数替换成用户选的数量（关闭 / 1 / 2 / 3）；
2. 加一个「容量」`gTBDockPinnedCount`：初始化时定下来后，`maxSuggestions`、
   `_maxSuggestions`、`recentsEnabled` 全部返回同一个数字，布局永远看到常量；
3. 参数个数严格校验（iOS 16 model init 是 8 参 + self + _cmd = 10；VC init 是
   6 参 + 2 = 8），对不上就跳过，getter 那条路继续兜底，绝不硬调。

**删除**（这三处正是 1.2.5~1.2.7 反复失效的原因）：

| 删掉的 | 为什么 |
|---|---|
| `currentDisplayItems` / `currentRecentDisplayItems` 的截断 hook | 真机日志里 `集合 …` 一行都没出现，说明从来没裁过；只会在过渡时给系统塞不同身份的集合 |
| 1.2.7 的「摘掉飞行中图层动画」 | 摘了照样错位，证明问题不在动画 |
| `-init` / `-setMaxSuggestions:` 的 hook | 改由「创建时注入」解决，不再需要在运行时反复纠正 |

**保留的**：改设置仍然立即生效 —— `TBDockApplyNow` 会把模型 `_maxSuggestions`
和视图 `_numberOfRecents` 一起改写再重建列表，不用注销桌面。

### 日志新增的三行（判断依据）

```
建议模型创建：容量 4 → 1
建议视图创建：槽位 4 → 1
Dock 出现：容量 1（maxSuggestions 现存 1）
```

- 三行都在、旋转不再错位 → 容量路径生效；
- 「建议视图创建」一次都不出现 → 说明 16.6.1 上这个 `init` 的 selector 对不上，
  需要按真实类名再定位（不会再靠猜）。

**没动的**：图标数量逻辑（关闭/1/2/3 的选择界面与偏好键）、透明 Dock、手势横条、
资源库、电池健康、Safari 拦截链路、诊断日志页面 —— 全部保持 1.2.7 的行为。

---

## 0-0000. 1.2.7 修了什么（Dock 图标「错位一下」的第一次尝试：动画起止帧）

> 结论：这一版的假设（错位来自补间动画）**已被真机否定**，1.2.8 已改为容量注入，
> 下面的「摘动画」代码也已删除。保留此节只为记录排查过程。


**先看证据。** 1.2.6 的真机日志里，旋转、回桌面、Dock 出现的全过程只有这些：

```
17:35:03.936  Dock 出现：maxSuggestions 1 → 1（目标 1）
17:35:03.936  Dock 出现：显示项 1 个 · 最近使用项 1 个（目标 1）
17:35:34.188  Dock 出现：maxSuggestions 1 → 1（目标 1）
```

三条信息：

1. `maxSuggestions` 前后完全一致（1 → 1），ivar 没有被系统改写；
2. 显示项 / 最近使用项一直是 1，数量没跳；
3. **整个日志里 `集合 …：N → 1 个` 一次都没出现** —— 我们的截断 hook 根本没裁过
   任何东西（原始集合本来就只有 1 个），所以「3 个缩成 1 个」的删除动画这条
   假设也可以排除。

值全是稳的，那「错位一下」就只可能来自**动画的起止帧**：这个图标视图在横屏
App 里已经被浮动 Dock 用过一次（横屏坐标 + 横屏图标尺寸），回竖屏桌面时系统
复用它，它带着「横屏那一帧」朝「竖屏的正确帧」做补间动画。动画中间那几帧，
就是你看到的「压到旁边图标上、随后归位」。

### 改了什么

只加一处，且**不碰布局、不改任何值**：Dock 出现后（`dockViewDidBecomeVisible`
返回之后）的**两轮 runloop** 内，遍历 Dock 子树里的 `SBIconView`，
只挑**确实在动画中**的图层（`animationKeys` 非空，并且当前呈现帧/变换与最终值
不同），`removeAllAnimations` 让它立刻以最终值显示。

- 不调用 `layoutIfNeeded`、不写 frame、不写 transform —— 所以**不可能**像 1.2.5
  那样把系统自己的过渡动画顶掉；
- 时间窗只有两轮 runloop（≈20ms），用户不可能在这个窗口里点开 App，
  也就不会误伤图标启动的缩放动画；
- 真的摘掉过才会写一行 `Dock 出现：N 个图标还在动画里，已就地归位`。

**没动的**：图标数量逻辑（关闭/1/2/3）、透明 Dock、手势横条、资源库、电池健康、
Safari 拦截链路、复制/分享按钮 —— 全部保持 1.2.6 的行为。

**下一次的判断依据**：如果还错位，看日志里有没有 `… 个图标还在动画里，已就地归位`。
- 有这一行、但仍然错位 → 动画之外还有别的东西（下一版从「图标列表整体动画」查）；
- 完全没有这一行 → 说明图标根本不在动画里，最终帧本身就是错的，那问题在布局，
  我们换个方向（对着 Dock 的 `_iconListView` / `_layoutScale` 查）。

---

## 0-000. 1.2.6 修了什么（1.2.5 的「闪烁」是上一版自己造成的）

**证据就在 1.2.5 的日志里**：`17:12:12 / :14 / :19 / :23 / :38 / :41`，
35 秒内出现 6 行 `浮动 Dock：尺寸变了（旋转），补一次无动画布局`。
用户实际只转了两次屏 —— 说明那段「尺寸变化 = 旋转」的判断是错的，
它把浮动 Dock 出现/消失时的尺寸渐变也算了进去，于是每一下都在系统自己的
过渡动画中间强行插一次 `performWithoutAnimation + layoutIfNeeded`。
**这就是「闪」的直接来源，也是 1.2.5 比 1.2.4 更花的原因。**

### 改了什么

1. **删掉整段「旋转补偿」**（`TBDockTrackSize` / `TBRequestDockRelayout` /
   `TBRelayoutIconListsInView`，以及 `SBFloatingDockView layoutSubviews` 这个 hook）。
   Dock 的布局回到「系统自己说了算」，我们一行都不碰。
2. **开关与数量改成 0.6 秒快照**。这两个值总是一起用，但各自要读一次偏好；
   旋转/回桌面时一秒被问几十次，只要有一次读到的值不同，系统就会在动画中间
   看到「关了又开」「1 个→3 个→1 个」，然后重铺图标。
   现在 0.6 秒内复用同一份结果，一次过渡动画期间值恒定。
   用户真改设置时，通知回调会立刻作废快照，不会「改了不生效」。
3. **实时 getter 也走同一份快照**。`TBHookIntegerGetterLive` / `TBHookBoolGetterLive`
   内部原来是直接 `TBool(key)`，绕过了快照 —— 等于 2 白做。
   新增 `TBSetPrefGateResolver()`，桌面在装 Dock hook 之前把判定换成带快照的版本。
4. **集合截断改成「内容不变就复用同一个对象」**。以前每次调用都新建一个
   `NSOrderedSet` 返回；Dock 在过渡动画里会反复问 `currentDisplayItems`，
   每次拿到「内容相同、指针不同」的新集合，差异计算就可能判定成「显示项变了」，
   于是重新插入、重新排位 —— 表现就是图标先错位再归位。
   判等用的是**内容**（不是源对象指针）：如果系统在原地改写可变集合，
   按指针缓存会一直返回旧内容，新的最近使用应用就显示不出来。

### 顺带修掉两个「看着不像 bug 的 bug」

- **诊断日志整份乱码**。日志超过 256 KB 轮转时按字节硬切，切点落在一个汉字
  中间 → 文件开头是非法 UTF-8 → 设置页整份解码失败、退化成 Latin-1，
  用户看到的就是满屏 `æ­¤...`。现在轮转从**整行**开始留，读取端也会把
  残缺字节换成 `?` 再解码，并丢掉被截断的第一行。
- **分层接管数字会「诈唬」**。`SafariLayers` 只是某一时刻的快照，
  桌面重启过或漏收一次通知就会停在旧值（这次日志里 `L0/L1/L3 = 0`、
  而实际接管 40 项、拦截 15 次）。诊断页现在会先看「已拦截」次数，
  有拦截记录时明确说明「这四个 0 不代表没钩到」，不再误导成「钩的位置不对」。

**没动的**：图标数量逻辑（关闭/1/2/3）、透明 Dock、手势横条、资源库、
电池健康、Safari 拦截链路、复制/分享按钮 —— 全部保持 1.2.5 的行为。

**新增诊断行**（如果还错位，把这几行发回来就能定位）：
`值：浮动 Dock=开 · 最近使用=1 个（通道 3）`、
`集合 currentDisplayItems：3 → 1 个（目标 1）`。

---

## 0-00. 1.2.5 修了什么（旋转回桌面时 Dock 最近使用图标错位）

**现象**：横屏 → 竖屏 → 上滑回桌面，Dock 里的「最近使用」图标会先以
错误的尺寸/位置画一帧（比别的图标大一圈、压到相邻图标上），随后才归位。

**原因（三条，都是「一帧之内值变了」这一类）**：

1. **开关读失败被当成「关掉了」**。Dock 的所有实时 getter 内部都是
   `if (TBool(kFloatingDock)) 返回我们的值; 否则返回系统原值`。
   `TBool` 读不到时返回 NO —— 和「用户关掉了」完全无法区分。旋转 / 回桌面
   那一下 Dock 会被调用几十次，撞上一次读失败，整组 hook 就同时回落成系统
   默认（最近使用直接消失），下一次读成功再恢复。现在改成：
   **读失败沿用上一次的值**（`TBFloatingDockGateOn` / `TBRecentCountNow` /
   Live getter 内部都有粘性缓存），只有「确实读到了 NO」才回落。
2. **数量 ivar 写得太晚**。`dockViewDidBecomeVisible` 以前是「先让系统重建
   列表，再把 `_maxSuggestions` 改成用户的值」—— 系统已经按旧数量铺好图标，
   等下一次重建才挪位。现在写在**原始实现之前**（值没变就不写）。
3. **旋转后没有补布局**。新增：Dock / 浮动 Dock 的 `layoutSubviews` 里跟踪
   bounds 尺寸，**只有尺寸真变了（= 旋转）** 才在下一个 runloop 里对 Dock 和
   它内部的 `*IconListView` 做一次 `performWithoutAnimation` 的补布局。
   首次出现（从 0 变到最终尺寸）不算旋转，明确排除，不会每次回桌面都插一次。

另外把诊断日志的采集挪出热路径：`TBLogDockCounts` 先判节流再取集合
（以前是每出现一次就问一次 `currentDisplayItems`，而那正是截断 hook 要新建
一份 ordered set 的地方）。

**没动的东西**：图标数量逻辑（0/1/2/3）、透明 Dock、手势横条、Safari、
复制/分享按钮 —— 全部保持 1.2.4 的行为。

**新增诊断行**（如果还错位，把这几行发回来就能定位）：
`Dock 出现：maxSuggestions A → B（目标 N）`、`Dock 出现：显示项 X · 最近使用项 Y（目标 N）`、
`系统写入 maxSuggestions X → 改为 Y`、`（Dock/浮动 Dock）：尺寸变了（旋转），补一次无动画布局`。

---

## 0-0. 1.2.4 修了什么（只动诊断，不动功能）

上一版 1.2.3 装上去之后，功能确实生效了（`已拦截网址补全：5 次`），
但诊断页同时写着「Safari 读到的开关：关 · 通道 0 · 这一项不生效」和
「分层接管 0 · 0 · 0 · 0」—— 一份报告里两个相反的结论。复核后确认是两个
**上报链路**的 bug，功能本身没问题：

**① 通道 4/5 的诊断通知没人接收（1.2.3 的漏注册）。**
桌面给 `safaridiag/<通道>/<开关>` 预注册观察者时，循环写的是
`for (channel = 0; channel <= 3; channel++)`，而 1.2.3 新增的第 4 条
（跨沙盒通知通道）和第 5 条（沙盒兜底）恰好就是 Safari 真正会走的两条。
于是 Safari 报上来的新结果全部被丢弃，状态文件里一直留着 1.2.2 时代的旧记录
`{channel=0, on=0}` —— 页面照着这条旧记录说「不生效」。
修法：循环改成 `0...5`；并给这条记录加上时间戳，页面显示「读到于 hh:mm:ss」，
超过 5 分钟没更新会明确提示「可能不是本次运行的结果」。

**② 分层接管数报的是「本轮新增」，第二轮把第一轮覆盖成 0。**
`TBSafariHookLayer*` 返回的是这一轮新挂上的数量：第一轮 5/4/3/5 正常，
第二轮所有类都已挂过，`TBInstallHook` 一律返回 NO，于是本轮 0 ——
四条 0 把真实数字抹平。修法：Safari 侧按层累计（`gTBSafariLayerTotal[4]`），
上报累计值，只增不减。

**顺带**：`TBNoteSafariPrefState(TBPreferencesChannel(), TBool(...))` 里两个实参的
求值顺序在 C 里是未定义的，先算通道号会拿到上一次的旧值；拆成两句顺序执行。

诊断页因此新增：`读到于 <时间>`、`分层接管（累计）`、通道 5 的说明文案，
以及「记录过期」提示。**功能代码一行未改**（Safari 拦截链路、Dock、复制按钮等
全部保持 1.2.3 的行为）。

---

## 0-1. 1.2.3 修了什么（两个 bug，都是上一版引入/遗留的）

**① 「复制日志」闪退 —— 不是内存，是 selector 少了冒号。**

1.2.2 把日志页的四个按钮写成了
`NSSelectorFromString(@"tb_copy")`，而方法名是 `- (void)tb_copy:(id)sender`。
`addTarget:action:` 不做校验，点下去 UIKit 才 `sendAction`，于是
`-[TBLogController tb_copy]: unrecognized selector sent to instance` ——
设置进程当场被打掉。铁证：面包屑里连「点击「复制」」这一行都没有，
因为崩在 UIKit 派发阶段，我们的代码一行都没跑到。

现在四个 selector 全部用 `NSStringFromSelector(@selector(tb_copy:))` 生成，
并加 `respondsToSelector:` 守卫；万一哪天名字再对不上，按钮最多没反应，不会崩。

**② Safari 「禁用网址自动补全」还是不生效 —— 开关在 Safari 里根本读不到。**

1.2.2 的探针已经证明插件在 Safari 里活着、装上了 20 项 hook，
但同时报出 `SafariPref = { channel = 0, on = 0 }`：
MobileSafari 里三条读偏好通道**全部失败**
（沙盒读不到 `/var/mobile/Library/Preferences`，`CFPreferencesCopyAppValue`
拿不到别的域，AnyUser 也不行）。于是每个 hook 里那句
`if (TBool(kDisableAutoFill))` 永远是 NO —— 装得再准也一次都不会拦。

这一版加了一条**不依赖文件系统**的通道（`TBState.h`）：

- 发布方：tbnetd（root，能读 mobile 的 plist）每次心跳 + 收到变更通知时，
  把全部开关打包成一个 64 位整数，`notify_set_state` 发布；
  桌面收到变更时也会发布一次（10 秒内三遍，躲开落盘窗口）。
- 读取方：Safari 用 `notify_get_state` 读回来，0.5 秒缓存，开关一变立刻生效。
- 通道顺序变成：直读 plist → CFPreferences → 任意用户域 → **通知通道** → 沙盒兜底。
  诊断页会显示 `通道 4（跨沙盒通知通道 · 正常）`。
- 兜底：万一通知通道还没就绪，Safari 里「禁用网址自动补全」按**开**处理
  （通道 5），几秒内会被真实值纠正 —— 这个功能此前从来没生效过，
  不能再让它因为环境问题静默失效。

顺带补了两个「第一次真的会被走到」的崩溃点（以前开关永远是 NO，这段代码从没执行过）：

- **回调 block 形状校验**：拦截补全后要回调 `(空数组, 空数组, nil)`，
  但那个 block 的签名是我们猜的。现在先读 block 的 signature，
  只接受「返回 void + 参数全是对象」；含结构体/基本类型就不回调
  （没有回调 = 没有补全结果，功能上仍是禁用，但不会把 Safari 打崩）。
- **单条匹配 vs 数组**：`topHit…` / `bestMatch…` 返回的是单条匹配对象，
  以前统一塞 `@[]`，调用方一旦对它发 `-urlString` 就是 unrecognized selector。
  现在这两类返回 nil，只有 `completions…` 这类才给空数组。

**③ 诊断页顺手修好的**：「有过回应 · 接管 0 项」是因为 alive 回调把 hooks 数抹成 0；
现在两边都保留对方字段。另外新增「分层接管」一行（4 个层各装了几项）
和「已拦截网址补全 N 次」——后者是功能有没有真正生效的硬指标：
在地址栏打字后这个数字应该变大。

---

## 0. 1.2.2 修了什么（本轮三个问题）

**① Safari 补全还是不生效 —— 这一轮先解决「看不看得见」，不再靠猜。**

前四轮所有判断都建立在一句话上：「Safari 日志不见了 = 插件没进 Safari」。
但 Safari 是沙盒进程，**它写不写得了盘本身就是不确定的**，于是
「没注入」和「注入了但写不进去」在诊断页上长得一模一样 —— 结论完全不同，
证据却是同一个。这轮把这件事彻底分开：

- **探针（往返一次）**：设置页点「Safari 探针」→ 广播 Darwin 通知
  （`notify_post` 不受沙盒限制）→ 只有 Safari 进程会回「alive」→
  桌面把「有没有回应」写进主日志。有回应 = 插件确实在 Safari 里；
  没回应 = 真没加载。这条链路完全不依赖写盘。
- **接管项数也走通知**：Safari 装完 hook 会把「装了几项」直接报给桌面，
  所以日志里会出现「Safari 报告已接管 N 项」。N=0 说明插件在、但类名一个都没对上。
- **一键重启 Safari**：插件随进程加载，安装前就开着的 Safari 用的是旧进程，
  很多人「从后台卡片上滑」其实只是回到桌面。现在按钮直接让 root 的 tbnetd
  结束 MobileSafari（`sysctl` 枚举 + `kill`，不依赖 killall）。
- **日志兜底不再看进程名**：只要主日志写不进去就写自己 tmp，由 tbnetd 转发；
  tbnetd 同时报告「看到几个 App 容器 / 里面有几个 Safari 日志」，
  这样「转发坏了」和「Safari 没写」也能区分开。
- **接管方式从「点名」改成「扫关键字」**：不再写死 `URLCompletionProvider` /
  `UnifiedField`，而是遍历运行时，命中类名含 `CompletionProvider` /
  `URLCompletion` / `CompletionList` / `UnifiedField` / `URLField` / `AddressField`
  的类，再按方法名接管；连名字带 `set…Completion…` 的 void setter 也一并吞掉。

**② 最近使用增加「1 个」**：主页内联四选一（关闭 / 1 / 2 / 3），
`TBRecentCountNow()` 里那条「1 当作 3」的老兼容已经删掉，选 1 就是 1。

**③ 复制日志仍然闪退**：这一版不再只是「限长」，而是把一条点击拆干净 ——
报告在页面打开/刷新时就已经生成并落盘，复制只搬运一段 ≤24 KB 的字符串，
并且每次操作都写「面包屑」（`...toolbox.trace.log`，也显示在诊断页最后一段）。
如果还闪退，下一次进来能看到它停在「复制：开始写粘贴板」还是更前面，
就能确定到底是粘贴板还是拼报告。

---

## 0. 1.2.1 修了什么（上一轮三个问题）

**① 「最近使用选 3，Dock 还是 2 个」——不是 Dock 的 hook 错，是读偏好读旧值。**

1.2.0 的日志里出现「开关变更：目标 2 个」，而用户刚点的是 3。原因：
`CFPreferences` 在每个进程里都有缓存，只有 cfprefsd 主动通知才会失效；
`CFPreferencesAppSynchronize` 只保证本进程写入落盘，**不会重新拉取**别处写的值。
SpringBoard 是只读方，于是从开机起一直拿着 2。

1.2.1 的做法：
- 读：**先直接读 plist 文件**（按 mtime 判断是否重读，文件变了立刻重读），
  读不到才退回 CFPreferences；
- 写：设置里写完 CFPreferences 后再把同样的值合并进 plist，
  并且发两次变更通知；
- 桌面收到通知后立刻套一次、0.5 秒和 2 秒各再套一次（幂等）；
- 另外补上 `SBFloatingDockSuggestionsModel` 的 `init` 与 `setMaxSuggestions:` 接管，
  保证「系统建模型时」和「系统回写时」用的都是用户选的数量。

**② 「最近使用只在 2 个生效」的界面问题**：二级菜单整个去掉，主页上直接三选一
（关闭 / 2 个 / 3 个），点一下就写入并重画。

**③ Safari 补全还是不生效**：1.2.0 的日志里完全没有 MobileSafari 的注入记录，
说明插件根本没进 Safari 进程（不是 hook 名字写错）。1.2.1 在注入白名单里
按**可执行文件名**再匹配一次（`MobileSafari` / `SafariViewService`）。
另外：装好插件后必须从后台彻底关闭 Safari 再打开 —— 注销桌面不会杀掉 Safari，
旧进程里没有插件，怎么改都不会生效。

**④ 「点复制直接闪退」**：复制改到下一个主队列循环、限长 100 KB（一次性把几百 KB
塞进粘贴板会把设置进程打崩），并且每次都把报告导出成 txt，复制/分享都不行时也能拿到。

---

## 0. 1.0.4 修了什么：入口有了，但点进去空白

1.0.3 之后设置里能看到「iOS16 工具箱」了，但打开是**空白页**（导航栏标题有，列表一行都没有）。
这说明 bundle 加载成功、controller 也实例化了（标题就是它设的），问题在于：

> iOS 16 的 `PSListController` 在 `viewDidLoad` 之前就把 bundle 里的 `<detail>.plist`
> 读进了 `_specifiers`，表格用的是这个 ivar。plist 不存在 → `_specifiers` 是空数组，
> 于是**空白**；而它之后不会再调用子类重写的 `-specifiers`，所以代码里构建的 8 个开关
> 一个都不会出现。（这也解释了 1.0.0 为什么同样是空白。）

1.0.4 的修法（双保险）：

1. **bundle 里真的放一份 `Root.plist`**，入口 `detail = Root`。
   `Root.plist` 里就是 8 个 `PSSwitchCell`，`defaults=com.zengyong.ios16toolbox`，
   与代码读的是同一份偏好。系统走 plist 这条路也一定能画出 8 个开关。
2. **代码只做增强**：`viewDidLoad` 里若 `setSpecifiers:` 可用，就把代码构建的版本
   （多了「电池信息」「运行状态（诊断）」两段）换进去；任何一步失败都静默跳过，
   页面仍然是 plist 的 8 个开关。`-specifiers` 也加了 `[super specifiers]` 兜底。
3. **图标同时装两份**：`PreferenceLoader/Preferences/` 和 bundle 内各放一套
   29/58/87，无论 PreferenceLoader 从哪边取图标都能找到（1.0.3 就是缺了 bundle 内那份）。

---

## 0. 1.0.3 修了什么：设置里看不到入口（已被 1.0.4 补全）

### 三次尝试的对照（这是结论，后续不要再改）

| 设置界面形态 | 结果 |
|---|---|
| 只有入口 plist，`detail` 指向 plist 文件，**没有 bundle** | 条目能显示，点进去报 `There appears to be an error with these preferences!` |
| **纯资源 bundle**（只有 `Info.plist` + `Root.plist`，没有 Mach-O） | **条目完全不显示**（PreferenceLoader 认为 bundle 不可用，直接跳过这个 entry） |
| **编译型 bundle**（`CFBundleExecutable` + `NSPrincipalClass` + 入口 `isController=1`） | 显示、可打开 —— 与 DockController 等成熟插件相同 |

1.0.2 用的就是第二种。它没有 Mach-O，看起来“最安全”，实际是 PreferenceLoader
直接把入口丢掉了 —— 所以你在设置里连一行都看不到，而文件明明都在
（你贴的 `ls -ld` 已经证明权限正确）。

现在的形态（第三种，标准做法）：

```
/var/jb/Library/PreferenceLoader/Preferences/
├── iOS16Toolbox.plist          ← 入口：cell / isController / label / bundle / detail / id / icon
├── iOS16Toolbox.png @2x @3x    ← 29 / 58 / 87
/var/jb/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/
├── Info.plist                  ← CFBundleExecutable + NSPrincipalClass = TBRootListController
└── iOS16ToolboxPrefs           ← 真正的可执行文件（arm64 + arm64e，ldid 签名）
```

`detail` 填类名 `TBRootListController`（和 DockController 的 `detail` 用法一致），
界面内容仍然由 `TBRootListController.m` 用代码构建，开关走 `PSSwitchCell` 的
`defaults + key`，读写 `com.zengyong.ios16toolbox`，和 dylib 用的是同一份偏好。

### 顺带降低了一个风险

设置进程（Preferences）的 hook（过滤「未知部件」提示）现在**只在开关打开时才挂载**。
开关默认关闭时，「设置」App 里一行 hook 都没有 —— 避免插件自己把设置列表搞坏，
让你连入口都看不到。

---

## 0. 1.0.2 修了什么（已被 1.0.3 取代）

装 1.0.1 后出现的两个现象：**设置里能看到条目、图标特别大、点进去提示
"There appears to be an error with these preferences!"**。逐条对应：

### 现象 1：点进去报错空白

1.0.1 用的是「纯 plist + detail」方案，入口里没有 `bundle`。
iOS 16 的 `PSListController` 在 `bundle == nil` 时，会去 **mainBundle**
（也就是 Preferences.app 自己的包）里找 `detail.plist`，
**它不会去 `/Library/PreferenceLoader/Preferences/` 找**。
找不到就抛这个错 —— 所以文件明明在、权限也对，照样空白。

**修法**：改回标准 PreferenceBundle，但做成**纯资源 bundle**：
`iOS16ToolboxPrefs.bundle/` 里只有 `Info.plist` + `Root.plist`，**没有任何 Mach-O**。
没有二进制 → 不需要签名、不依赖 Preferences 私有框架、不存在 arm64e 签名问题，
界面完全由 Root.plist 的 8 个 `PSSwitchCell` 定义。

入口改为：`bundle = iOS16ToolboxPrefs`、`detail = Root`（plist 文件名，不带扩展名）。

### 现象 2：图标异常大

只提供了一张 58×58 的 `iOS16Toolbox.png`。iOS 会把它当 **@1x** 解析并按 58pt 渲染，
而设置里的图标槽位只有 **29pt**，于是看着大了一倍。

**修法**：按 iOS 点制提供三份 —— `iOS16Toolbox.png`(29) / `@2x`(58) / `@3x`(87)，
并把齿轮从占满图标缩到约 58%，四周留出正确边距。

### 顺带修掉的第三个问题：签名

1.0.1 的安装日志里明确写着 `ldid not found, keep original signature` ——
也就是说 dylib 用的还是 macOS `codesign` 的签名，arm64e 切片 iOS 不认，
插件仍然没被加载。这次不再是"绕过"：

- 本机装了 **Procursus 真 ldid v2.1.5**（`~/bin/ldid`），打包时用它签名；
  实测两个架构都有 CodeDirectory，`Identifier=iOS16Toolbox.dylib`、`flags=0x0`；
- 设备端 `postinst` 仍会尝试 `ldid -S`，找不到 ldid 就退化为
  `jbctl trustcache add`（把 dylib 塞进 trust cache）。

---

## 0. 1.0.1 修了什么（两个致命 bug）

### bug 1：设置里点进去是空白页

入口 plist 的 `detail` 键被写成了 `TBRootListController`（一个**类名**）。
PreferenceLoader 要求 `detail` 是 **plist 文件名**，它拿着这个名字去
`/Library/PreferenceLoader/Preferences/` 找 `TBRootListController.plist`，
文件不存在 → 加载不到任何 specifier → 空白页。

而且 bundle 里也没有任何 `.plist` 文件，所以不管怎么点都是空白。

**修法（彻底绕开编译产物）**：设置页改成**纯 plist 定义**
（`iOS16ToolboxPrefs.plist`，8 个 `PSSwitchCell`），入口只写
`cell = PSLinkCell` + `detail = iOS16ToolboxPrefs`。整条链路不再需要
PreferenceBundles 里的二进制、不需要 Preferences 私有框架、不需要签名，
只要 PreferenceLoader 在就能显示。开关通过 `defaults` + `key` 直接读写
`com.zengyong.ios16toolbox` 域，和 dylib 读的是同一份数据。

### bug 2：装好、注销后功能全都不生效

dylib 是在 macOS 上用 `codesign --sign -` 做的 ad-hoc 签名。arm64e 切片
这种签名不符合 iOS 的要求，ElleKit 的 `dlopen` 会失败 → 插件根本没被加载，
所以一个功能都不会生效，而且不会崩溃（表现就是"装了个寂寞"）。

**修法**：`postinst` 里用**设备自己的 ldid** 重新签名：

```sh
/var/jb/usr/bin/ldid -S /var/jb/Library/MobileSubstrate/DynamicLibraries/iOS16Toolbox.dylib
```

同时 `postinst` 末尾会 `killall -9 SpringBoard` —— dylib 只在桌面启动时注入，
装完自动注销一次，不用你手动操作。

### 0.2 上一轮复核修掉的其它问题

---

## 0. 修复记录

### 0.1 设置里不显示 —— 权限 700

打包出来的 deb 里，所有文件权限是 `700`（`-rwx------ root wheel`），
连 `/var/jb/Library`、`PreferenceLoader/Preferences` 这些**目录也是 700**。
「设置」App 以 `mobile` 用户运行，700 只有 root 能进能读，
于是 PreferenceLoader 读不到入口 plist → 设置里没有「iOS16 工具箱」；
插件本体也可能因为 `/var/jb/Library` 不可遍历而没有被注入。

根因：工程放在 ExFAT 盘，macOS 给的文件权限就是 700，`rsync -a` 原样带进 deb。

修法：
- 打包前统一纠正权限（Makefile 的 `after-stage`）：目录 `755`、plist/图片 `644`、dylib 与可执行 `755`；
- deb 内置 `postinst`，安装后再强制 chmod 一遍，顺带修好被上一版改坏的 `/var/jb/Library`；
- 入口 plist 只保留标准 5 个键（bundle / cell / detail / icon / label）。

### 0.2 全量复核后修掉的功能 bug

| # | 问题 | 影响 | 修法 |
|---|---|---|---|
| 1 | 透明 Dock 关掉时仍强制把 Dock 背景 `hidden = NO; alpha = 1` | 开关关着也在改系统显示（文件夹/搜索状态下的 Dock 背景会被强行显示） | 用关联对象记录「我们藏了哪些视图」，关闭时只还原这些视图 |
| 2 | 控制中心按钮只靠 `title` 文字识别 | 某版本取不到 title 时功能彻底失效 | 增加「类名链」识别（WiFi/WLAN/Bluetooth），文字匹配降为兜底 |
| 3 | Wi-Fi/蓝牙只设置一次 | 控制中心随后会按逻辑状态同步回去，看起来「关了又开」 | 0.6 秒后做一次幂等重设（只设目标值，不取反、只一次） |
| 4 | 蓝牙 `setEnabled:` / `setPowered:` 无条件调用，getter 可能不存在 | 取不到状态时会把蓝牙「误开」 | 先校验 getter+setter 都存在才动手 |
| 5 | 底部横条用全局变量记录状态 | 多个横条视图时互相覆盖 | 改为每个视图各自的关联对象 |
| 6 | 「未知部件」过滤挂在所有设置页 | 可能误删别的页面含「无法验证」的正常行 | 只对类名含 battery/about/power/part/hardware 的页面生效 |
| 7 | 匹配词含「正品 Apple 电池」 | 原装电池用户会被隐藏正常信息 | 只匹配警告类字样 |
| 8 | 电池「供电状态」永远不显示 | `ExternalConnected/IsCharging` 是 CFBoolean，按 CFNumber 读恒为 -1 | 增加 CFBoolean 分支 |
| 9 | 重复挂载风险 | 插件被加载两次时会自己调自己 → 递归闪退 | `TBInstallHook` 检测目标 IMP 已是自己就跳过 |
| 10 | 资源库只关了两个 getter | 部分入口（搜索页/桌面设置）仍能看到资源库 | 补 `SBFloatingDockDefaults appLibraryEnabled`（与 AppLibraryDisabler 一致） |

---

## 一、功能与实现方式（含可靠度说明）

| 功能 | 实现方式 | 可靠度 |
|---|---|---|
| 禁用 App 资源库 | hook `SBIconController -isAppLibraryAllowed / -isAppLibrarySupported` + 摘掉首页末尾的附加页（`trailingCustomViewController/View`） | 高（与开源 AppLibraryDisabler 同款 hook） |
| 隐藏底部手势横条 | hook `SBHomeGrabberView -setAlpha: / -layoutSubviews`，只把指示条透明度置 0，不拦截手势 | 高（只隐藏视觉，上滑手势不受影响） |
| 控制中心真实关闭 Wi-Fi / 蓝牙 | 命中 `CCUILabeledRoundButton -buttonTapped:` 后调用 `SBWiFiManager` / `BluetoothManager` 的真实断电接口 | 中高（RealCC 同款思路；个别版本若系统限制断电调用，会退回普通行为，不报错） |
| 透明 Dock | hook `SBDockView`，把 `backgroundView` / `_highlightView` 隐藏 | 高（与开源 DockController 同款做法，随时可逆） |
| 禁用 Safari 地址栏网址自动补全 | 1.2.2 起分五层接管（同一个开关控制，关掉完全还原）：① `URLCompletionProvider` 的四个出口 + `CompletionList -topHitForString:`；② `UnifiedField` 的 top hit 反射；③ 类名含 `URLCompletion` 的 `getBestMatchesForTypedString…completionHandler:`；④ `URLCompletionDatabase` 兜底；⑤ **按关键字扫全进程**（不点名），命中即接管，含 `set…Completion…` 这类 void setter。**1.2.3 修掉真正的拦路石：Safari 沙盒读不到开关（channel=0），改用 `notify_set_state` 跨沙盒状态通道**；另有「Safari 探针」和「重启 Safari」两个按钮用于确认注入与刷新进程 | 中（前几版一直无效：方法名靠头文件猜、类名靠点名、开关在 Safari 里读不到 —— 三条都已修） |
| 隐藏「未知部件 / 无法验证」 | 在设置进程里过滤含「未知部件 / 无法验证 / 服务历史…」的 specifier 行 | 高（纯显示层过滤，带误伤保护：一次删超过 6 行就放弃） |
| 真实电池健康显示 | 直接读 IOKit `AppleSmartBattery`（设计容量 / 满充容量 / 循环 / 温度 / 序列号）显示在本插件页面 | 高（系统「电池健康」页面本身被硬件配对锁定时无法伪造） |

### 关于「未知部件」和电池健康的实话

「未知部件」来自电池的**硬件级配对校验**（序列号与主板不匹配），这个信息是系统写死的，
**任何软件插件都改不了**，只能：

1. 把设置里的提示文字隐藏掉（本插件做法）；
2. 在本插件页面里显示真实的容量/健康度（数据直接来自电池燃料计，比系统页更可靠）。

如果以后想让系统真的把电池认成「正品」，只能换原装电池或用专业写号工具（JCID / 千机等）
把电池序列号写回去，软件层面没有可靠办法。

---

## 一·五、Safari 禁用网址自动补全的实现原理

这一节单独写，因为它是整套插件里唯一一个**没有公开实现可参考**的功能：
SafariPlus 只支持到 iOS 14.8.1，Lynx 2 的 Safari 模块没有补全开关，
Flex 那类补丁打的是网页表单而不是地址栏。iOS 15 以后地址栏补全改了架构，
所以只能自己从运行时里把链路挖出来。

### 一句话结论

**它不是「关掉一个开关」，而是把「候选结果送到输入框」这条链上的每一个出口都堵住，
同时保证开关关掉时一行都不改。**

### 1. iOS 16 地址栏补全的真实链路

MobileSafari 进程内（这才是地址栏打字时真正跑的那条）：

```
UnifiedField（地址栏输入框，UIKit 层）
   └── CompletionList（候选列表模型）
          └── URLCompletionProvider（取数据的出口）
                 └── URLCompletionDatabase : WBSURLCompletionDatabase（进程内匹配）
```

另一条**跨进程**的（SafariServices、第三方 App 里的 SFSafariViewController 走这条，
MobileSafari 自己不走）：

```
WBSURLCompletionSessionProxy ──XPC──> com.apple.Safari.History 进程
                                        └── WBSHistoryURLCompletionSession
                                               └── WBSURLCompletionDatabase
```

最后一步叫 **top hit 反射**：系统挑出「最可能的那一条」，直接填进输入框。
这一步和上面两条链是**并列**的，由 `UnifiedField` 自己做：

```
-[UnifiedField _allowsReflectedTopHit]     能不能反射
-[UnifiedField _setTopHit:]                设置 top hit
-[UnifiedField setReflectedItem:]          设置被反射的候选
-[UnifiedField _topHitForCurrentText]      取当前 top hit
```

**为什么要分成这么多层**：因为只堵住其中一层，另一层照样能把候选送到眼前。
比如只让 `completionsForQuery:` 返回空数组，`CompletionList` 里缓存的 top hit
仍然可能被反射进输入框（1.1.2 之前就是这样：日志里「已接管」，地址栏照旧联想）。

### 2. 为什么「钩数据库」完全没用（1.0.9 / 1.1.0 的教训）

1.0.9 只钩了 `WBSURLCompletionDatabase` 的：

```
-getBestMatchesForTypedString:topHits:matches:limit:forQueryID:withSearchParameters:
```

结果装上了、状态里也有数字，地址栏一点变化都没有。原因有两条：

1. **进程不对**。`MobileSafari` 里跑的是**子类** `URLCompletionDatabase`，
   而它向上取数据走的是 `URLCompletionProvider`，根本不会调到基类那个方法；
   基类那个实例只活在 `com.apple.Safari.History` 里。
2. **出参不能写**。这个方法的 `topHits` / `matches` 是出参，头文件只写 `id *`，
   但实际可能是 `WTF::Vector<RefPtr<...>> *`。按 `id *` 写 `nil` 只会把
   `m_buffer` 清掉、`m_size` 还留着 3，调用方按 size 遍历就是野指针崩溃；
   按偏移改 size 又可能把指针写坏。

所以这一层现在的做法是：**开关打开时直接 `return`，一个字节都不写出参** ——
调用方传进来的本来就是空容器，不填就是「没有结果」，在两种内存布局下都安全。
它只是最下面那道保险，不承担主逻辑。

### 3. 现在的做法：五层接管

同一个开关控制，每一层都是「开关打开 → 返回空 / 返回 NO；开关关掉 → 原样转交系统」，
所以**任何一层被关掉都不会留下副作用**。

| 层 | 接管对象 | 开关打开时的行为 |
|---|---|---|
| ① 取数据出口 | `URLCompletionProvider` 的 `completionsForQuery:`、`completionsForQuery:isCFSearch:`、`findCompletionsForKey:isCFSearch:`、`_doUpdateForPrefix:withSearchParameters:`；`CompletionList -topHitForString:` | 数组出口返回 `@[]`；`_doUpdateForPrefix:`、`topHitForString:` 返回 `nil` |
| ② 地址栏反射 | `UnifiedField -_allowsReflectedTopHit`（BOOL）、`-_setTopHit:`、`-setReflectedItem:`、`-_topHitForCurrentText`、`-setCompletionText:` 这类 setter | BOOL 返回 `NO`；setter 整条吞掉（不设置 = 不补全）；取 top hit 返回 `nil` |
| ③ 跨进程客户端 | 类名含 `URLCompletion` 的 `-getBestMatchesForTypedString…completionHandler:` | 不回 XPC，直接异步回调 `(@[], @[], nil)` |
| ④ 进程内数据库 | `WBSURLCompletionDatabase -getBestMatchesForTypedString:topHits:…`（含 iOS 17 多一个 profile 参数的变体） | 直接返回，不写出参 |
| ⑤ 关键字全进程扫描 | 类名带 `CompletionProvider` / `URLCompletion` / `CompletionList` / `UnifiedField` / `URLField` / `AddressField`；方法名带 `completionsForQuery` / `findCompletionsFor` / `topHitForString` / `bestMatchForString` / `_allowsReflectedTopHit` / `_topHitForCurrentText` / `set…Completion…` | 按返回类型分别返回 `@[]` / `nil` / `NO`，或吞掉 setter |

**第 ⑤ 层是「不管苹果怎么改名字都能撞上」的那一层。**
前四层都是按真实类名「点名」的（`objc_getClass("URLCompletionProvider")`），
只要 iOS 小版本把类名换个前缀（`_SFURLCompletionProvider`、`WBSURLCompletionProvider`、
`SFUnifiedField`…），`objc_getClass` 返回 `nil`，然后**静默地一项都不装** ——
表现和「插件没注入」一模一样，日志里只留一个「接管 0 个」。
第 ⑤ 层改成扫一遍 `objc_copyClassList()`，按类名关键字 + 方法名关键字命中，
v1.2.2 起才真正稳定下来。

### 4. 三个「照抄就崩」的细节

这三个坑都是在真机上撞出来的，写在这里免得以后又踩：

**4.1 转发器的参数个数必须和原方法完全一致，且中间参数必须声明成 `void *`**

```objc
// iOS 16 的 proxy 方法：(self, _cmd, typed, limit, queryID, params, block)
static void tb_comp_n7(void *s, SEL c, void *a1, void *a2, void *a3, void *a4, void *h);
```

- 少写一个参数，就会把中间那个参数当成 block 去调用 → 崩；
- 中间参数**不能**声明成 `id`：里面混着 `unsigned long long`（limit）和
  `long long`（queryID），ARC 会把它当对象发 `objc_retain`，
  `objc_retain(10)` 立刻 `EXC_BAD_ACCESS`。`void *` 不参与 ARC，寄存器原样透传。

参数个数用 `method_getNumberOfArguments()` 运行时读，4~9 各准备一个转发器，
不硬编码 —— 这样 iOS 16.0~16.7 之间的签名微调也能兜住。

**4.2 返回类型不能混：数组给 `@[]`，单条 top hit 给 `nil`**

`completionsForQuery:` 返回数组，给 `@[]` 最自然；但 `topHitForString:`、
`bestMatchForString:` 返回的是**单条匹配对象**，塞一个 `NSArray` 进去，
调用方一旦对它发 `-urlString` 就是 `unrecognized selector`。
所以记录表里存一个 `nilResult` 标志，按方法名（`topHit` / `bestMatch`）决定返回哪种。
1.2.3 之前这两类一律塞 `@[]`，是那一版最容易崩的地方。

**4.3 回调 block 的签名必须先校验**

开关在 Safari 里读不到的那几版，「拦下补全、回调空结果」这条路**从未被执行过**，
所以我们对那个 block 的形状一无所知。1.2.3 开关能读到了，它第一次会被走到 ——
如果 block 带 C++ 结构体或基本类型参数，按对象调用就直接把 Safari 打崩。

block 的描述符是**变长**的，不能写死结构体（这点做过本机实测）：

```
flags 的 1<<25（BLOCK_HAS_COPY_DISPOSE）置位 → desc[2]=copy desc[3]=dispose，签名在 desc[4]
未置位                                      → 签名就在 desc[2]
```

一开始按「永远有 copy/dispose」去读，读出来是垃圾指针，于是所有回调都被判成
「不安全」—— 那只是解析错了，不是真的不安全。现在的规则：

- 只接受「返回 `void` + 参数全是对象」的形状；
- 校验不过就**不回调**。没有回调 = 没有补全结果，功能上仍然是禁用，但不会崩。

另外回调必须**异步**。原始实现是 XPC 回来才回调，调用方普遍假设
「这个 block 不会在方法返回前执行」（先置 `_isLoading = YES`、调用完再显示菊花），
同步回调会让它们的状态机错乱。所以 `dispatch_async` 到后台队列再回调，
并且 block 先拷到堆上（ARC 下赋给 `__strong` 的 block 变量会自动 `_Block_copy`）。

### 5. 真正的拦路石：Safari 读不到开关

前面四层全装好、日志里「接管 40 项」，地址栏还是照旧联想 —— 原因不在 hook，
而在**开关根本没读到**。诊断里那一行是关键：

```
SafariPref = { channel = 0; on = 0; }
```

`MobileSafari` 是沙盒进程，三条常规读法全断：

1. 读不到 `/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist`；
2. `CFPreferencesCopyAppValue` 拿不到别的域（返回 `nil`）；
3. `kCFPreferencesAnyUser / AnyHost` 同样拿不到。

于是 `TBool(@"DisableSafariAutoFill")` 永远是 `NO`，`if` 一次都不成立，
hook 装得再多也不会拦一次 —— 这就是 1.2.0 / 1.2.1 / 1.2.2 一直「不生效」的真正原因。

**解法是换一条不依赖文件系统的通道**：Darwin notify 的 64 位 state。

```
tbnetd（root，每 30 秒 + 收到变更通知）
SpringBoard（收到变更时）
        │
        │  把 9 个开关 + 最近使用数量打包成一个 uint64
        │  最高位 = TB_STATE_VALID（「这份状态有效」）
        │  notify_set_state() + notify_post()
        ▼
MobileSafari（沙盒内，任何 App 都能调 notify_get_state）
        │
        └── 读回来按位拆：bit0 网址补全、bit1 浮动 Dock、…、bit12~15 最近使用数量
```

两个细节：

- **最高位是「有效」标记**，用来区分「所有开关都关着」和「还没人发布过」。
  没有它，读到 0 就无法判断是「用户全关了」还是「通道还没就绪」。
- **0.5 秒内复用内存结果**。地址栏每敲一个键都会问好几遍开关，
  不能每次都打一次 Mach 调用。

读取顺序最终变成五级退让，诊断页显示的「通道 N」就是这个 N：

| 通道 | 来源 | 谁能走到 |
|---|---|---|
| 3 | 直读 plist（带 mtime 缓存） | 桌面、设置、tbnetd |
| 1 | `CFPreferencesCopyAppValue` | 桌面、设置 |
| 2 | `CFPreferencesCopyValue(AnyUser)` | 桌面、设置 |
| **4** | **跨沙盒 notify 状态（1.2.3 新增）** | **Safari（沙盒内）** |
| 5 | 沙盒兜底：仅在 Safari + 网址补全这一项、且通道尚未就绪时按「开」处理 | Safari |

**为什么要有通道 5**：用户装了插件、打开开关，却因为沙盒读不到而永远关不上，
这是不可接受的。它只在「通道还没就绪」的极短窗口内生效，
真正的值会在 1 秒内由通知通道送达（关掉时同样会变回 `NO`）。

### 6. 为什么「账户和密码自动填充」不受影响

两条独立保障：

1. **链路不同**。密码 / 通行密钥 / 信用卡的填充走 `SFAutoFillFeatureManager`
   和 WebKit 的凭据提供者，**完全不经过**上面那五层补全链路。
2. **名字白名单**。凡是 selector 名字里带
   `password` / `passwd` / `credential` / `passkey` / `keychain` / `credit` / `card` /
   `account` / `username` / `login` / `otp` / `verification` / `save` / `prompt`
   的，一律跳过，连扫都不扫。

反过来说，只有名字里带
`url` / `website` / `webaddress` / `addressbar` / `domain` / `contact` / `form` /
`autocomplete` / `suggest` / `field`
的才在接管范围内 —— 这份白名单是「宁可漏，不可误伤」的取舍。

### 7. 怎么确认它真的在工作

设置 → 诊断 → 诊断日志，看四个数字就够了：

| 位置 | 正常值 | 说明 |
|---|---|---|
| Safari 注入 | `有过记录 · 接管 N 项` | 插件确实进了 Safari 进程（走通知通道，不依赖写盘） |
| Safari 读到的开关 | `开 · 通道 4` | 4 = 跨沙盒通知通道正常；0 = 三条路全断，做什么都不会生效 |
| 分层接管（累计） | ① / ② / ③ / ③-b 有非零 | 哪一层撞上了；全 0 说明一个补全类都没匹配到 |
| 已拦截网址补全 | 打字后变大 | **硬指标**：只有 hook 真被系统调用、且开关判定为「开」才会累加 |

`Safari 日志不存在` **不等于**没注入 —— Safari 是沙盒进程，只能写自己容器的
`tmp`，再由 `tbnetd` 转发；转发服务看不到容器时这里就永远是空的。
判断有没有注入只看「Safari 注入」那一节。

### 8. 历史坑对照表（为什么以前「装了也像没装」）

| 症状 | 真实原因 | 哪一版修的 |
|---|---|---|
| 装上了、状态有数字、地址栏照旧联想 | 钩的是 `WBSURLCompletionDatabase`，MobileSafari 根本不调它 | 1.1.1 改为钩客户端入口 |
| 同上，且日志只有「接管 0 个」 | 类名点名失败（`objc_getClass` 返回 `nil`，静默不装） | 1.2.2 改为关键字全进程扫描 |
| hook 全装好（接管 20+ 项）但一次都没拦 | Safari 沙盒读不到开关，`if` 永远不成立 | 1.2.3 改用 notify 64 位状态通道 |
| 点「复制日志」闪退 | `NSSelectorFromString(@"tb_copy")` 少一个冒号 | 1.2.3 |
| 第一次真正拦下时 Safari 崩 | 回调 block 签名未校验 / `topHit` 塞了 `@[]` | 1.2.3 |

---

## 二、安装

1. 用 Sileo / Zebra 打开 `com.zengyong.ios16toolbox_1.5.1_iphoneos-arm64.deb` → 安装；
   或者 Filza 里点开 deb → 用 Sileo 打开。
2. 安装完成后**注销一次桌面**（Sileo 会提示「重启 SpringBoard」，或打开 Dopamine 点「注销」）。
3. 打开 `设置` → 最下方出现 **「iOS16 工具箱」**，逐项打开开关。
   - 全部开关默认关闭。
   - 「禁用 App 资源库」需要注销一次桌面才生效；其余开关拨完即生效。

卸载：Sileo 里卸载本插件 → 注销桌面，所有改动自动消失（不改动任何系统文件）。

---

## 二·五、诊断日志（1.2.0 新增，1.2.3 修好按钮）

设置 → iOS16 工具箱 → 诊断 → **诊断日志**，底部四个按钮：复制 / 分享 / 刷新 / 清空。

> 1.2.2 里点这四个按钮中的任何一个都会闪退：selector 少了冒号
> （`@"tb_copy"` vs 方法 `tb_copy:`）。1.2.3 已修好。

1.2.1 针对「点复制直接闪退」做了三件事：复制改到下一个主队列循环里做、
内容超过上限只复制尾部（一次性塞几百 KB 进粘贴板会把设置进程打崩）、
并且每次打开/刷新都会把同一份报告写成
`/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.diagnostics.txt`，
复制和分享都不可用时用 Filza 也能拿到。「分享」现在直接分享这个 txt 文件。

一段文本里包含：

| 内容 | 说明 |
| --- | --- |
| 日志文件状态 | 主日志、Safari 日志存不存在、多大、最后写入时间（Safari 那份为空**不代表**没注入） |
| hook 状态 | 每个进程接管了多少项，以及**具体接管了哪些类 / 哪些方法** |
| Safari 探针 | 有没有收到 Safari 的回应、它报告接管了几项（1.2.2 新增，不依赖写盘） |
| Safari 读到的开关 | **通道 4 = 跨沙盒通知通道，正常**；5 = 通道未就绪、按「开」兜底；0 = 读不到。1.2.4 起带「读到于」时间戳 |
| 分层接管 | 4 个层各装了几项，**累计值**（1.2.3 新增、1.2.4 改为累计，Safari 写不了盘，走通知上报） |
| 已拦截网址补全 | 真正拦下过几次 —— 功能生效的硬指标（1.2.3 新增） |
| 后台服务 | tbnetd 是否在跑、看到几个 App 容器、里面有几个 Safari 日志、最近一次转发的时间 |
| 主日志 | 桌面 / 设置两个进程的运行记录 |
| 操作记录 | 这一页自己做过哪些动作（1.2.2 新增，用于定位「点某个按钮会闪退」） |

日志里最关键的几行：

- `✔ Safari 探针有回应` —— 插件确实进了 Safari；`✘` 则是真没加载，
  先确认 Safari 正在运行，再点「重启 Safari」；
- `Safari 报告已接管 N 项 hook` —— N 为 0 说明插件在、但一个补全类都没匹配上；
- `插件已注入：MobileSafari · iOS 16.6.1` —— Safari 自己写的注入记录（可能要等转发）；
- `① URLCompletionProvider（取数据的出口）：接管 N 个` —— 每一层的命中情况；
- `---- 补全相关类清单 ----` 后面列出的类与方法 —— 这是设备上**真实存在**的 API；
- `已接管并拦截 -xxx` —— 有这一行才说明方法真的被系统调用了。

> 为什么要绕一圈转发：MobileSafari 是沙盒进程，写不进 `/var/mobile/Library/Preferences`；
> 它先把日志写到自己的 `tmp`，由 root 的 `tbnetd` 每 3 秒搬到
> `com.zengyong.ios16toolbox.safari.log`，设置才读得到。转发失败不影响任何功能。

## 三、排错

设置页最下面的「运行状态（诊断）」会显示：

```
桌面(SpringBoard)：9 个 hook 已挂载
设置：1 个 hook 已挂载
Safari：4 个 hook 已挂载
```

- 数字为 0：对应进程没加载到插件，注销桌面 / 重开 Safari 再看。
- **Safari 必须是「装好插件之后新起的进程」**：插件随进程加载，安装前就开着的
  Safari 还在跑旧进程（注销桌面不会杀掉它）。请从后台卡片上滑彻底关闭 Safari
  再重新打开，否则改多少次都不会生效 —— 这是前几版「Safari 功能永远没反应」
  最常见的原因。
- 桌面异常（图标错位等）：先注销一次桌面；仍然异常就卸载插件。

**不要同时安装**功能重叠的插件（RealCC、AppLibraryDisabler、DockController、
各种 Dock 美化插件），会互相抢同一个 hook。

---

## 四、源码结构

```
iOS16Toolbox/
├── Makefile                  # THEOS_PACKAGE_SCHEME = rootless
├── control
├── iOS16Toolbox.plist        # 注入白名单：SpringBoard / Preferences / MobileSafari
├── Tweak.m                   # constructor 入口，按进程分发
├── Toolbox.h / Toolbox.m     # 偏好读取、安全 hook、控制中心、Dock、诊断
├── Hooks.m                   # 全部手写 hook（class_replaceMethod）
├── prefs/                    # 设置面板（纯代码 PSListController，无 Cephei 依赖）
└── layout/Library/PreferenceLoader/Preferences/   # 设置入口 + 图标
```

### 安全性设计（为什么不会进安全模式）

1. 每个 hook 挂载前都校验：类存在、方法存在、参数个数一致、返回值类型匹配；
   不满足就**跳过**，绝不凭空往系统类里加方法。
2. 每个 hook 都保存原始 IMP，开关关闭时原样回落。
3. 私有 API / KVC 全部包 `@try`，偏好读取失败一律当作「关闭」。
4. 浮动 Dock 相关 hook **只在开关打开时才挂载**，关闭时桌面完全是原生状态。
5. 设置页没有「注销设备」按钮，避免任何自动重启循环；注销动作交给 Sileo / Dopamine。

---

## 五、自行编译

```bash
# 需要 macOS + Xcode + Theos + iPhoneOS16.5.sdk
export THEOS=~/theos
make package FINALPACKAGE=1
# 产物在 packages/*.deb
```

注意：

- 建议把工程放在 **APFS 分区**（如 `~/`）编译，ExFAT 外置盘会让 `dm.pl` 报
  `control directory has bad permissions`。
- 默认 `dm.pl` 用 lzma 压缩，Makefile 里已改成 gzip（macOS 一般没装 lzma）。
- 没有 `ldid` 时，可用 macOS 自带 `codesign -s -` 做 ad-hoc 签名（本包就是这样签的）。

---

## 六、装完设置里还是没有？按顺序排查

1. **确认版本是 1.0.0 且文件是新的**：Sileo → 软件包 → iOS16 Toolbox。
   建议先把旧版卸载，再装这个包，避免同名同版本覆盖时残留旧文件。
   装完先 **killall Preferences**（或直接注销一次），再打开设置。
2. **检查权限**（用 Filza / SSH，root 执行）：

```sh
ls -ld /var/jb/Library /var/jb/Library/PreferenceLoader/Preferences
# 期望：drwxr-xr-x ... 如果是 drwx------ 就是权限问题
chmod 755 /var/jb/Library /var/jb/Library/PreferenceLoader /var/jb/Library/PreferenceLoader/Preferences
chmod 755 /var/jb/Library/PreferenceBundles /var/jb/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle
chmod 644 /var/jb/Library/PreferenceLoader/Preferences/iOS16Toolbox.plist
chmod 644 /var/jb/Library/PreferenceLoader/Preferences/iOS16Toolbox.png
chmod 644 /var/jb/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/Info.plist
chmod 755 /var/jb/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/iOS16ToolboxPrefs
killall -9 Preferences
```

3. **确认 PreferenceLoader 在**：`dpkg -l | grep -i preferenceloader`。
   其他插件能显示设置项就说明它在，可以跳过。
4. **确认 bundle 能加载**：

```sh
ls -l /var/jb/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/
# Info.plist 必须 644，iOS16ToolboxPrefs 必须 755
```

5. **确认插件本体有没有被注入**：装好后打开 设置 → iOS16 工具箱，
   页面最下方「运行状态（诊断）」会写出各进程挂载的 hook 数量；
   如果整页都打不开，看 `/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.status.plist`
   是否生成（生成说明 SpringBoard 已加载插件）。

---

## 七、在 Filza 里怎么"执行命令"

Filza 没有终端窗口，所以 `ls -ld ...` 这类命令不能直接敲。三种办法，从省事到彻底：

### 办法 1（最省事，不用敲命令）：看安装日志

装完 1.0.1 后，用 Filza 打开这个文件：

```
/var/mobile/ios16toolbox-install.log
```

`postinst` 会把每一步都写进去：权限改没改成、ldid 在不在、签名成功还是失败、
最后的文件列表。**这个文件本身就等价于你想跑的那条 `ls -ld`。**

### 办法 2（推荐，能真正执行命令）：装 NewTerm 2

Sileo 里搜 `NewTerm 2` 装上，打开就是终端，然后：

```sh
ls -ld /var/jb/Library /var/jb/Library/PreferenceLoader/Preferences
```

想要 root：输入 `sudo -i`（Dopamine 的默认 root 密码是 `alpine`，改过就用你自己的）。

### 办法 3：用 Filza 建一个脚本文件来跑

1. Filza 进入 `/var/mobile/`；
2. 右上角「编辑」→ 新建文件 → 命名 `check.sh`；
3. 打开它，粘贴下面内容并保存：

```sh
#!/bin/sh
{
echo "== 目录权限 =="
ls -ld /var/jb/Library /var/jb/Library/PreferenceLoader/Preferences
echo "== 入口文件 =="
ls -l /var/jb/Library/PreferenceLoader/Preferences
echo "== dylib =="
ls -l /var/jb/Library/MobileSubstrate/DynamicLibraries
echo "== PreferenceLoader =="
dpkg -l | grep -i preferenceloader
echo "== 状态文件（存在=插件已被注入过） =="
ls -l /var/mobile/Library/Preferences/com.zengyong.ios16toolbox.status.plist
} > /var/mobile/check.txt 2>&1
```

4. 长按 `check.sh` → 更多 → 权限 → 设成 `755`；
5. 长按 `check.sh` → 执行（Execute）；
6. 打开 `/var/mobile/check.txt` 看结果。

Filza 执行脚本时不会显示输出，所以第 3 步里用 `> /var/mobile/check.txt` 把结果存成文件。

### 正常的结果长这样

```
drwxr-xr-x  /var/jb/Library
drwxr-xr-x  /var/jb/Library/PreferenceLoader/Preferences

-rw-r--r--  iOS16Toolbox.plist
-rw-r--r--  iOS16ToolboxPrefs.plist
-rw-r--r--  iOS16Toolbox.png
```

如果看到 `drwx------` 或 `-rwx------`，就是权限没生效 —— 重装一次 1.0.1，
`postinst` 会强制改回来。

---

## 八、版本与下载

仓库：<https://github.com/iPhone3Gssss/iOS16Toolbox>

所有安装包都在 [`packages/`](packages/) 目录里，点文件名即可下载（也可以在 Sileo 里
添加本地源 / 直接「用 Sileo 打开」下载下来的 deb）。

**推荐装最新版 1.5.1** —— 新增工作日（含调休）闹钟，并修掉 1.5.0 里 6 处会让它静默失效的问题。

| 版本 | 大小 | 说明 |
|---|---|---|
| **[1.5.1](packages/com.zengyong.ios16toolbox_1.5.1_iphoneos-arm64.deb)** | 187430 B | **推荐**。工作日闹钟的 6 处实现缺陷修正（枚举接口、重试、时序兜底、写回参数、定时器 run loop、状态比较） |
| [1.5.0](packages/com.zengyong.ios16toolbox_1.5.0_iphoneos-arm64.deb) | 184102 B | 新增工作日（含调休）闹钟；删除 Safari 探针与「重启 Safari」；文案精简（工作日闹钟有缺陷，仅存档） |
| [1.4.0](packages/com.zengyong.ios16toolbox_1.4.0_iphoneos-arm64.deb) | 169134 B | 移除浮动 Dock 与最近使用；Root.plist 仍有残留开关（仅存档） |
| [1.3.0](packages/com.zengyong.ios16toolbox_1.3.0_iphoneos-arm64.deb) | 190796 B | 浮动 Dock 按 FloatingDockXVI 重写（**仍错位**，仅存档） |
| [1.2.15](packages/com.zengyong.ios16toolbox_1.2.15_iphoneos-arm64.deb) | 193336 B | 样式应用延后一拍（**仍错位**，仅存档） |
| [1.2.14](packages/com.zengyong.ios16toolbox_1.2.14_iphoneos-arm64.deb) | 193012 B | 修掉切换最近使用开关偶发安全模式（仅存档） |
| [1.2.13](packages/com.zengyong.ios16toolbox_1.2.13_iphoneos-arm64.deb) | 191958 B | 只读几何自检（行为零变化，仅存档） |
| [1.2.12](packages/com.zengyong.ios16toolbox_1.2.12_iphoneos-arm64.deb) | 185396 B | 图标间距回归系统原值；`recentsEnabled` getter+setter 一起接管（**仍错位**，仅存档） |
| [1.2.11](packages/com.zengyong.ios16toolbox_1.2.11_iphoneos-arm64.deb) | 184798 B | `viewDidLoad` 前后纠正槽位 + 只读 ivar 自检（**仍错位**，仅存档） |
| [1.2.10](packages/com.zengyong.ios16toolbox_1.2.10_iphoneos-arm64.deb) | 182892 B | 撤回 1.2.9 的布局链 hook（**仍错位**，仅存档） |
| [1.2.9](packages/com.zengyong.ios16toolbox_1.2.9_iphoneos-arm64.deb) | 184460 B | **会导致安全模式，请勿安装**（仅存档） |
| [1.2.8](packages/com.zengyong.ios16toolbox_1.2.8_iphoneos-arm64.deb) | 182402 B | 对照 FloatingDockXVI 在 init 注入容量（**视图侧没装上**，仅存档） |
| [1.2.7](packages/com.zengyong.ios16toolbox_1.2.7_iphoneos-arm64.deb) | 187012 B | 摘掉飞行中的图标动画（**仍会错位**，仅存档） |
| [1.2.6](packages/com.zengyong.ios16toolbox_1.2.6_iphoneos-arm64.deb) | 183564 B | 删掉 1.2.5 自己引入的强制补布局（那是「闪」的来源）；开关/数量改 0.6s 快照；修日志乱码 |
| [1.2.5](packages/com.zengyong.ios16toolbox_1.2.5_iphoneos-arm64.deb) | 183092 B | 旋转补偿（**反而更花，已被 1.2.6 撤掉**，仅存档） |
| [1.2.4](packages/com.zengyong.ios16toolbox_1.2.4_iphoneos-arm64.deb) | 179734 B | Safari 诊断通道 4/5 回传修正、分层接管改累计 |
| [1.2.3](packages/com.zengyong.ios16toolbox_1.2.3_iphoneos-arm64.deb) | 178328 B | **Safari 禁用网址补全真正生效的第一版**（notify 64 位跨沙盒状态通道） |
| [1.2.2](packages/com.zengyong.ios16toolbox_1.2.2_iphoneos-arm64.deb) | 168476 B | 关键字全进程扫描、Safari 探针、Dock 增加「1 个」 |
| [1.2.1](packages/com.zengyong.ios16toolbox_1.2.1_iphoneos-arm64.deb) | 157468 B | 直读 plist（mtime 缓存），修多个功能不生效 |
| [1.2.0](packages/com.zengyong.ios16toolbox_1.2.0_iphoneos-arm64.deb) | 154324 B | 诊断日志页 |
| [1.1.2](packages/com.zengyong.ios16toolbox_1.1.2_iphoneos-arm64.deb) | 124266 B | provider 层 + 地址栏反射层 |
| [1.1.1](packages/com.zengyong.ios16toolbox_1.1.1_iphoneos-arm64.deb) | 115948 B | 改为钩客户端入口（不再钩数据库） |
| [1.1.0](packages/com.zengyong.ios16toolbox_1.1.0_iphoneos-arm64.deb) | 111680 B | 早期版本（Safari 部分无效，仅存档） |

### 校验下载到的包

```bash
shasum -a 256 com.zengyong.ios16toolbox_1.5.1_iphoneos-arm64.deb
# d61ef5aa3aa1ca03afe078d79b9ff523e847ded68a04d3de623723db795fb370
```

在 iPhone 上可以用 Filza 长按文件 → 属性查看大小，或直接用 Sileo 安装
（包损坏会提示 `dpkg` 错误，不会装坏系统）。

### 安装提醒

- 装完**必须注销一次桌面**；
- **Safari 必须是装好插件之后新起的进程**：从后台卡片上滑彻底关掉 Safari 再打开，
  否则它还在跑旧进程（插件随进程加载），改多少次都不会生效；
- 卸载即恢复：所有功能都是运行时 hook，不改动任何系统文件。
