# teleport-pro
## A Virtual KVM for macOS

[![Release](https://img.shields.io/badge/release-v1.4.16-blue)](https://github.com/Zomnus/teleport-pro/releases/latest)
[![Platform](https://img.shields.io/badge/platform-macOS%2012%2B-lightgrey)](#installation)

Use one keyboard and pointing device to control multiple Macs.

> Forked from [johndbritton/teleport](https://github.com/johndbritton/teleport).
> This repository is maintained independently; the upstream is no longer updated and this project does not sync with it.

---

## 本次优化说明（v1.4 → v1.4.16）

本仓库 fork 自 [johndbritton/teleport](https://github.com/johndbritton/teleport)（原始作者 [abyssoft](https://github.com/abyssoft)）。上游已停止维护，本项目独立维护、不再与上游同步，仅保留来源记录。针对两台 Mac 之间切换键鼠时的「顺滑度」完成了一轮性能优化与稳定性修复，当前版本为 **v1.4.16**。

完整的技术分析、延迟拆解、风险与实施记录见：

**[Teleport 技术架构与「切换顺滑度」优化研究报告](docs/teleport-架构与切换顺滑度研究报告.md)**

### 已实施内容

#### 阶段一：线程模型与传输层

- 事件采集迁移到专用线程（自带 RunLoop），主线程仅负责启动/停止；失败时回退主 RunLoop 并使用 `kCFRunLoopCommonModes`，菜单、拖拽、模态窗口期间不再丢事件。
- TCP 发送改为有界异步写队列 + 专用写线程，`sendData:` 只入队不再阻塞调用方；新增 `SO_SNDTIMEO`、`SO_KEEPALIVE`。
- TLS 写入改为覆盖 `_writeData:`，`errSSLWouldBlock` 重试而非直接断线；delegate 挂载前收到的数据先缓存、挂载后回放。
- 虚拟光标改为纯增量积分并缓存屏幕几何，仅在显示器参数变化时重建。
- 每个事件附加 8 字节「事件年龄」，接收端据此恢复时间戳（`PROTOCOL_VERSION` 20）。

#### 阶段二：事件合并与边界体验

- 鼠标移动按 4ms 窗口合并、累积 delta 后一次发送（自检：200 个快速事件合并为 28 条消息）。
- 热区激活可取消，光标快速划过边缘不再遗留激活状态；默认抑制期 0.2s → 0.1s。

#### 阶段三：修饰键与协议

- `flagsChanged` 透传 keyCode，修复部分应用中修饰键识别异常（`PROTOCOL_VERSION` 21）。
- 版本号升级至 1.4。

#### v1.4.1 热修复：反复切换后失去控制

- event tap 改为进程级常驻，非控制期间原样放行事件，不再反复 enable/disable。
- 仅对 `kCGEventTapDisabledByTimeout` 重新启用；`kCGEventTapDisabledByUserInput` 保持系统状态。
- 新增会话代际号（`_sessionGeneration`），过期停止请求不会终止新会话。
- 热区 `activate` 不再轮询：光标仍在边缘时保持激活中，离开边缘时立即武装。

#### v1.4.2 修复：边缘切换偶发不灵敏

- 热区宽度 `BORDER_SIZE` 由 1pt 调整为 3pt，仍只覆盖屏幕最外缘。
- 激活期间进入不再丢弃：记录为 pending fire，武装后光标仍在边缘或已越界则补发，已退回本屏则丢弃。
- 停止控制时落点向屏幕内移动 `BORDER_SIZE + 2`，避免光标停在热区内导致无法武装。
- 服务端新增越界钳制检测，不再单纯依赖 AppKit 的 `mouseEntered`。

#### v1.4.3 修复：长时间运行 / 锁屏后的可靠性与手感

- 控制请求增加 2 秒超时：连接僵死时自动断开并用新连接重试一次，不再卡在「连接中」导致后续切换全部失效。
- 服务端只响应当前控制连接的断开事件，旧连接被系统回收时不再误杀正在使用的会话。
- 服务端补上已接受连接的释放逻辑，修复每次重连都会滞留一个连接对象的问题。
- 重复控制请求直接确认，不再重复创建热区窗口和事件源。
- TCP 连接改为后台异步建立，对端睡眠或不可达时主线程不再阻塞；同时用 5 秒看门狗兜底。
- keepalive 调为 60 秒空闲 + 10 秒 × 3 次探测，死连接可被发现且不易误断健康的空闲连接。
- 控制期间每秒检查 event tap 状态，被系统禁用时自动恢复（安全输入和锁屏期间不强行恢复）。
- 申请 `NSActivityUserInitiatedAllowingIdleSystemSleep`，避免 App Nap 降低事件转发线程的优先级。
- 显示参数变化时同时刷新实际使用的 Direct 事件控制器，避免会话中途光标位置漂移。
- 保持 1.4.2 的宽事件掩码：触控板手势等私有事件类型必须继续被捕获，否则手势会落在本机执行。
- Settings 选项卡底部显示当前版本号。

#### v1.4.4：服务端注入移出主线程

- 接收端的事件解码、虚拟光标积分与 `CGEventPost` 从 CFSocket 回调所在的主 RunLoop 移到专用串行队列（`QOS_CLASS_USER_INTERACTIVE`），主线程忙于 UI 或显示重配时不再推迟注入。
- 屏幕几何只在主线程查询，注入队列读取不可变快照；越界回切检测涉及 AppKit，仍交回主线程执行。
- `startPostingEvents` / `stopPostingEvents` 与光标 warp 用同步派发，保证与事件严格同序。

#### v1.4.5：切换过渡期补发 + 可选 UDP 指针通道

- 越过边缘发出控制请求时即开始缓存移动（上限 80ms / 48 条），控制确认后按原时间戳顺序补发；失败、超时或被拒绝则丢弃。只补发移动，点击和按键不补发，不会重复输入。
- 新增可选 UDP 指针通道（`COMMAND_PORT + 2`）：键、点击、滚轮仍走 TCP 保证有序，**悬停移动**可走 UDP，单个丢包不再阻塞后续输入。
  - 协商方式：服务端在原有的控制成功消息里附带每次会话随机的 token，旧客户端会忽略这段附加数据。
  - 自愈回落：客户端发 HELLO 等待 ACK（最多约 400ms），收不到就整场继续走 TCP；防火墙拦截或对端版本不支持时行为与之前完全一致。
  - 接收端按序号丢弃过期/乱序包，并在应用任何 TCP 事件之前排空已到达的移动，保证点击落在用户看到的位置。
- `PROTOCOL_VERSION` 仍为 21，1.4.2 ~ 1.4.6 可互通。

#### v1.4.6 修复

- 按住鼠标的拖拽重新走 TCP：UDP 增量包无法还原原始按键标志与严格顺序，1.4.5 会导致窗口拖不动。悬停移动仍走 UDP。
- 控制期间每秒检查一次光标可见性：被全屏应用或 Space 切换重新显示时再次隐藏；隐藏次数计入恢复计数，结束控制时按次数还原，不会出现控制结束后光标消失的问题。

#### v1.4.7：项目更名为 teleport-pro

- 应用名、可执行文件、偏好设置窗口与关于窗口中的名称统一改为 **teleport-pro**，图标沿用原设计。
- 发布产物更名为 `teleport-pro-<version>-macos.zip`。
- 仓库已退出上游 fork 网络并重命名为 `teleport-pro`，仅在 About 与 README 中保留 "Forked from johndbritton/teleport" 的来源记录。
- 本次仅改名，未改动事件转发与网络协议，`PROTOCOL_VERSION` 仍为 21，与 v1.4.2 ~ v1.4.6 可互通。

#### v1.4.8 修复：菜单栏与弹出菜单点击无响应

- 现象：远程控制时，菜单栏状态下拉菜单、弹出菜单中的条目可以悬停高亮，但点击无反应（例如点击 Teleport 状态栏菜单的 `Configure…` 打不开偏好设置）。
- 根因：直通路径把源 Mac 的完整 CGEvent 归档原样传输，其中私有字段 107（WindowServer 连接标识）保留了发送端的值。该值在受控 Mac 上不属于任何本地连接，WindowServer 仍按坐标跟踪悬停并分发普通窗口点击，但 NSMenu 会丢弃连接标识不匹配的点击。macOS 27.2 收紧了该校验后问题暴露。
- 修复：接收端在 `CGEventCreateFromData` 之后、注入之前将该字段清零，由本机 WindowServer 重新盖章，行为与旧的手写序列化路径一致；普通窗口、拖拽、键盘与滚动不受影响。
- 协议未变，`PROTOCOL_VERSION` 仍为 21，可与 v1.4.2 ~ v1.4.7 互通。

#### v1.4.9 修复：Shift + 受控 Mac 本机触摸板无法连选

- 现象：用 MacBook Air 的键盘按住 Shift、同时用 Mac mini 的触摸板点击时，访达无法 Shift 连选，文档内无法 Shift 选字；键盘与触摸板都使用 Air 时正常。
- 根因：修饰键状态分 HID 与 session 两层。注入的 `flagsChanged` 只投到 session tap，只更新 session 状态；受控 Mac 的**本机硬件点击**的修饰标志由 HID 状态生成，因此看不到远程按下的 Shift。
- 修复：接收端把 `flagsChanged` 改投到 HID event tap（其他事件仍走 session tap），直通与手写序列化两条路径同时生效；协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.10 修复：远程修饰键未作用于受控 Mac 的本机硬件点击

- v1.4.9 把 `flagsChanged` 改投 HID tap 只能短时间改变 HID 状态，受控 Mac 的触摸板/键盘一旦产生真实 HID 事件，系统会用本机硬件键盘状态重新盖章，远程按下的 Shift 仍然丢失。
- 修复：接收端在会话期间安装一个本地事件 tap，记录发送端当前按住的修饰键（Shift/Control/Option/Command），并仅对**本机真实硬件输入**的鼠标按下/抬起/拖拽事件补上这些标志；注入事件与普通输入不受影响。
- 现在「Air 键盘 Shift + mini 触摸板」也能正常连选文件与选字；Air 触摸板 + Air 键盘的组合行为不变。协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.11 修复：睡眠锁屏约 1 小时后唤醒无法与另一台 Mac 通讯

- 现象：两台 Mac 同时 sleep + lock 约一小时后，Air 的菜单里 mini 仍显示在线、本机光标正常，但鼠标移到屏幕边缘无法切换到 mini；重启 Air 上的 Teleport 立即恢复。
- 根因：唤醒路径只恢复了「作为服务端」的共享，没有恢复「作为客户端」的链路；并且所有失败分支都是静默的，于是一次异常就会一直保持到重启进程：
  - `computerDidWake` 只重启共享与触发器，不重启 Bonjour 浏览、不丢弃睡眠前缓存的 TCP 连接、不重建 hot border 与事件 tap；
  - 事件 tap 只有 `CGEventTapEnable` 一条自愈路径，端口被系统 invalidate 后无法复活；锁屏状态只靠分布式通知，丢一条通知就会永久阻止重新使能；
  - `TPClientController` 在「非在线 / 非空闲 / 连接无法创建」时直接 `return NO`，既不提示也不记录；
  - Bonjour 解析只取第一个 IPv4 地址，双网卡的对端（如 mini 同时有有线和 Wi-Fi）可能解析到不可达的那条。
- 修复：
  - 唤醒（含显示器唤醒）后统一执行一次恢复：重查锁屏状态、复位客户端状态机、丢弃缓存连接、重建全部 hot border、销毁并重建事件 tap；系统唤醒还会重启 Bonjour 浏览并重建监听 socket 与广告。
  - Bonjour 解析保留全部 IPv4 候选，优先与本机同子网的地址；连接失败时自动切换到下一个候选，并把实际可用的地址提升为首选。
  - 所有切换失败分支补上 `NSLog` 与可见提示（连接失败沿用原有弹窗），不再静默。
- 协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.12 修复：macOS 27 升级后的键盘失灵、唤醒后鼠标回不去与排查取证

- 现象一（键盘失灵）：Air→mini 切换后触摸板正常、键盘完全无响应，切换前台应用后才恢复。
  - 根因：macOS 27 上前台应用可通过 `NSRemoteView` 注册「键盘焦点转发规则」（viewbridge key window），此后所有经 `kCGSessionEventTap` 注入的键盘事件都被投递到该 token 指向的内嵌视图；目标视图休眠时按键就静默消失。鼠标事件不在这条转发链上，故不受影响。
  - 修复：键盘事件（KeyDown / KeyUp / FlagsChanged）改从 `kCGHIDEventTap` 注入，并配 HID 状态的事件源；走硬件层正常焦点路由，绕开转发链。鼠标事件保持原路径不变。
- 现象二（鼠标回不去）：mini 被控期间显示器息屏→唤醒后，光标在 mini 屏幕边缘推移永远无法触发回切，只能重启 app。
  - 根因：被控端的「回切热边框」tracking 窗口跨息屏/锁屏周期后静默失效；v1.4.11 的唤醒自愈只覆盖了客户端侧。
  - 修复：服务端记录回切边框的创建参数，唤醒恢复时若正被控则整体销毁并重建边框（`rearmReturnBorderAfterWake`）。
- 现象三（排查取证难）：统一日志把动态内容脱敏为 `<private>`，每次断连复盘都缺少证据。
  - 修复：新增持久化明文日志 `~/Library/Logs/teleport-pro.log`（1 MB 自动轮转），记录唤醒/息屏/锁屏/会话切换事件、控制会话起止、边框重建、连接成败等关键节点，同时镜像到统一日志。
- 附带修复：模态错误弹窗加 60 秒自动关闭（弹窗不可见时主线程永久卡死的「假死」路径）；Bonjour 探活 ping 的逐行输出从 `NSLog` 降级为调试日志，不再刷屏。
- 协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.13 修复：通用控制残留的隐藏光标与中途断连的透明重连

- 现象一（鼠标不见了）：上一次通过通用控制从 mini 返回 Air，下一次用 teleport 从 Air 切到 mini 时，指针已经能在 mini 上悬停、点击，但光标不可见，只有触摸板手势后才出现。
  - 根因：Universal Control 在 mini 上持有一个私有的「Hide Pointer Assertion」（WindowServer 日志：`Obscured cursor (connection)`）；断言期间 `CGDisplayShowCursor` 被忽略，teleport 无法恢复系统光标。同时旧会话在 UC 返回后仍保持「被控」状态，下一次切换命中重复请求分支，不重建会话也不重置光标，问题因此必然复现。
  - 修复：切换瞬间（新建会话与重复请求两条路径）强制 `CGDisplayShowCursor` 并执行一次真实光标 warp；若 WindowServer 仍拒绝显示，则在被控端渲染一个置顶、点击穿透的软件光标，按 hotspot 对齐、60Hz 跟随真实光标位置，系统光标恢复可见或会话结束时自动移除。被控期间每 0.25 秒检查一次，兼顾显示器唤醒、全屏应用与 Space 切换。
- 现象二（中途断连）：AWDL/通用控制与 Wi-Fi 分时共享射频时，连接偶发短暂中断，旧逻辑直接结束会话并把用户丢回本机。
  - 修复：客户端在会话中连接断开时后台重连（1 秒间隔、最多 6 次），服务端复用仍然存活的会话；重连期间不播放切换音、不重复显示 bezel、不重复传输剪贴板/文件。连接关闭原因（对端 FIN、发送 errno、本地关闭）写入持久化日志，便于复盘。
- 构建：`MACOSX_DEPLOYMENT_TARGET` 提升到 12.0（Xcode 27 支持的最低版本，与 README 声明一致）；Hardened Runtime 下为 ad-hoc 内嵌的 Sparkle 增加 `com.apple.security.cs.disable-library-validation`，否则启动时 dyld 会以 Team ID 不匹配拒绝加载。
- 协议兼容：重连请求仅追加一个可选键，旧服务端会忽略；`PROTOCOL_VERSION` 仍为 21。

#### v1.4.14 功能：与通用控制共存（Takeover 静默 / 激活）

- 背景：通用控制与 Teleport 默认都会在屏幕边缘触发切换，同一条边会互相抢占。实测表明基于「停留时长 + 光标可见性」的自动仲裁不可行——UC 的指针归属由 WindowServer 私有断言管理，对外不可及时观测。
- 新增全局 Takeover 状态，设置页顶部与菜单栏图标菜单均可切换：
  - **Silent（默认）**：不创建 Teleport 前向热区，屏幕边缘完全交给通用控制；
  - **Active**：启用 Teleport 边缘切换。
  - 两端都 Silent 时所有边缘归 UC；任一端设为 Active，即可从该端发起接管（对端无需配置）。切换实时生效，无需重启。
- 锁屏保持共享：屏幕锁定时服务端不再停止监听与 Bonjour 广播，另一端可以将锁屏 Mac 唤醒显示，并在锁屏界面进行鼠标控制（锁屏键盘受 macOS Secure Input 限制）；快速用户切换仍会停止共享。
- 设置页顶部的 “Synchronize pasteboard” 勾选项与菜单栏同名项已移除，为 Takeover 控制让位；剪贴板同步逻辑保留（默认开启）。
- 协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.15 修复：静默模式下的锁屏 / 睡眠同步与剪贴板默认关闭

- 现象：Takeover 设为 Silent 后，两台 Mac 之间已配置的「Sync lock status / Sync sleep status」不再生效。
  - 根因：同步消息只会通过控制连接（`currentConnection`）发送，而静默模式不越过屏幕边缘，从不建立该连接；同时锁屏处理先停止控制、后判断连接，锁屏消息从未发出。此外 v1.4.13 引入的透明重连会在锁屏 / 休眠时尝试重新接管对端。
  - 修复：新增按配对在线主机维护的按需状态通道，没有控制连接时也能送达锁屏、息屏与唤醒消息；锁屏 / 休眠改为直接结束会话（不触发重连），唤醒恢复时重建通道并通知对端点亮屏幕。
- 剪贴板：“Synchronize pasteboard” 配置已移除，剪贴板同步默认关闭（仍可在单台主机的 Options 中按需开启）。
- 协议未变，`PROTOCOL_VERSION` 仍为 21。

#### v1.4.16 调整：Takeover 改为勾选式配置

- 设置页顶部与菜单栏中的「Takeover: Silent/Active」由选项 / 子菜单改为勾选框，与其它开关保持一致：勾选为 Active，不勾选为 Silent，默认不勾选。
- 行为不变：任一端勾选 Active 即可从该端发起接管；两端都静默时屏幕边缘完全交给通用控制。
- 协议未变，`PROTOCOL_VERSION` 仍为 21。

### 兼容性提示

- `PROTOCOL_VERSION = 21`：两台 Mac 必须同时升级到 v1.4.x，否则会提示协议版本不匹配（预期行为，避免新旧混用导致事件格式错乱）。
- v1.4.4 ~ v1.4.16 均未改动协议，与 v1.4.2 / v1.4.3 可互通。
- UDP 指针通道是可选项：两端都升级时自动启用，任一条件不满足（旧版本、防火墙、端口占用）都会自动回落到纯 TCP，不需要手动配置。
- 首次运行仍需在「系统设置 → 隐私与安全性 → 辅助功能」中授权。

---

### Key Features

* __Client__ - Control the keyboard and pointing device of another Mac.
* __Server__ - Allow another Mac to control the system's keyboard and pointing device.
* __Pasteboard Synchronization__ - Copy and paste across Macs.

### Installation

1. Download the [latest release](https://github.com/Zomnus/teleport-pro/releases/latest).
2. Unzip the archive.
3. Drag `teleport-pro.app` to `/Applications`.

The release archive is a universal binary (`arm64` + `x86_64`), ad-hoc signed, and requires macOS 12 or later.

### Project status

Teleport is a legacy project that was once closed source. After the software was discontinued, the original author made the source available to the public and passionate users have been making things work on an ad-hoc basis.

As of [`v1.2.2`](https://github.com/abyssoft/teleport/releases/tag/v1.2.2) All of the key features are known to work on macOS Big Sur.

Teleport previously allowed for file drag and drop between Macs, encrypted network traffic, and status information displays. These features likely work right now, but are unsupported and subject to removal if they break.

Our top priority is to keep the key features working smoothly on the lastest macOS operating system. We are not planning to add any new features, but [contributions are welcome](CONTRIBUTING.md).

#### Current Maintainer

__John Britton__ (@johndbritton)
* [GitHub](https://github.com/johndbritton)
* [Twitter](https://twitter.com/johndbritton)

#### Original Author

__Julien Robert__ (@abyssoft)
* [GitHub](https://github.com/abyssoft)
