# Windows (Weasel) 功能对齐清单

本仓库的 macOS 前端定制在 Windows `lanPC` 上由 Weasel fork 一比一还原。这份清单是两边的对账表：
`scripts/check-windows-parity.sh` 读取下面第一张表，对每一行执行
`git log <已移植至>..HEAD -- <macOS 源文件>`，有新提交就列为「待移植」并以非零退出。

- Weasel fork：`/Users/lan/Documents/vibecoding/IT/weasel`，分支 `personal-fast-windows`（基于上游 `78ca35b`，移植提交 `77714af`）。
- 配置同步：`/Users/lan/Documents/vibecoding/IT/IT-specialist/configs/lanpc/rime/`（`sync.sh`、`app-map.tsv`、`weasel.custom.yaml`）。
- 构建与部署：在 fork 里运行 `scripts/build-deploy-lanpc.sh`；实机回归 `scripts/test-lanpc.sh`。

## 需要对齐的功能

「已移植至」是 Windows 端已经跟上的 squirrel 提交。改完 Windows 端（或确认该次改动与 Windows 无关）后，把这一列更新为当时的 `git rev-parse --short HEAD`。

| 功能 | macOS 源文件 | 已移植至 | Weasel 实现 | 状态 |
| --- | --- | --- | --- | --- |
| `/` 命令、Unix 路径、`@` 引用直通状态机 | `sources/SlashCommandTracker.swift` | `fe41cc5` | `include/parity/SlashCommandTracker.h`、`test/TestParity/TestParity.cpp` | 已还原 |
| 应用输入策略（`ascii_apps` / `launcher_apps` / `chinese_apps` / `address_bar_apps`、手动覆盖、单键切中文） | `sources/AppInputPolicy.swift` | `fe41cc5` | `include/parity/AppInputPolicy.h`、`RimeWithWeasel/Parity.cpp` | 已还原 |
| 按键路径接线（直通早退、前文与光标查询、提交后光标采样、焦点与地址栏探测） | `sources/SquirrelInputController.swift` `sources/SquirrelApplicationDelegate.swift` | `fe41cc5` | `WeaselTSF/Passthrough.cpp` 及 `KeyEventSink.cpp`、`Compartment.cpp`、`ThreadMgrEventSink.cpp`、`TextEditSink.cpp`、`EditSession.cpp`、`LanguageBar.cpp` 的挂钩 | 已还原 |
| 候选窗外观（28pt 高、7pt 圆角、贴边蓝色高亮、细边、配色） | `sources/SquirrelTheme.swift` `sources/SquirrelView.swift` `sources/SquirrelPanel.swift` | `fe41cc5` | IT-specialist `configs/lanpc/rime/weasel.custom.yaml`（纯配置，未改 WeaselUI 源码） | 已还原 |

`~/Library/Rime/squirrel.custom.yaml` 里的 `slash_command` 与 `auto_switch` 不在本仓库内，由 `sync.sh` 每次运行时按 `app-map.tsv`（bundle ID → exe 名）转换后写入 `weasel.custom.yaml`，不需要手工对账。新增 `auto_switch` 里的应用时，只需在 `app-map.tsv` 补一行。

## 平台差异（有意为之）

| macOS | Windows | 说明 |
| --- | --- | --- |
| Caps Lock 在 `ABC` 与鼠须管之间切换 | `Ctrl+Shift` 开关 Weasel 的英文直通；Caps Lock 保持大写锁定 | Weasel 常驻且是唯一输入法，英文态在 TSF 层早退，不经过命名管道；`en-US` 键盘已移除（处于 `en-US` 布局时 `Ctrl+Shift` 无效） |
| 直通态单按 Caps Lock 切中文（`CapsToggler`，50 ms 延迟 + 重试） | 直通态单按 `Ctrl+Shift` 切中文 | Windows 上是进程内状态翻转，没有输入源切换，因此没有延迟与重试 |
| 输入源是系统全局的 | 服务端 `GlobalModeState`（english + epoch） | 每次线程获得焦点做 1 次 `WEASEL_IPC_POLICY` 往返取回模式、应用角色和斜杠配置 |
| `Cmd` 快捷键 | GUI 应用里 `Ctrl` / `Win` | `Ctrl+Backspace` / `Ctrl+Delete` 按 `Option` 处理（删词而非清行） |
| 终端里的 `Ctrl` | `slash_command/terminal_apps` 列出的应用里 `Ctrl` 仍是 Control | Windows 专有配置键，由 `sync.sh` 生成 |
| 地址栏：`validAttributesForMarkedText` + 光标坐标 | 地址栏：`GUID_PROP_INPUTSCOPE`（URL / SEARCH / PRIVATE）+ `GetTextExt` 光标位置 | 无痕窗口和网页 `<input type=search>` 靠几何确认 |
| IMK `selectedRange` 读光标 | 只读同步 edit session 读前文与光标 | transitory 上下文（经典 Edit 控件、Chromium）位置不可信，退回影子尾巴 |
| `os.Logger` 诊断 | `HKCU\Software\Rime\weasel` 的 `ParityLog=yes` → `%TEMP%\weasel-parity.log` | 默认应关闭 |

## 只属于 macOS、不需要对齐

菜单栏 / 光标胶囊图标拆分（`resources/squirrel_hans.tiff`）、thin `arm64` 打包与签名、Sparkle 更新开关、
`MacOSKeyCodes.swift`、`InputSource.swift`、`BridgingFunctions.swift`、`ReservedProperty.swift`、`SquirrelConfig.swift` 的缓存、
`Main.swift` 的启动流程、Google Drive `custom_dicts_backup/` 同步。

## Windows 端已知取舍

- 切换键是同时按下再松开 `Ctrl+Shift`（中间不夹其他键，先后顺序和快慢不限，按住超过 0.8 秒不算）。`Ctrl+Shift+字母` 等快捷键不受影响；`Ctrl+Shift+鼠标点击` 如果在 0.8 秒内完成会被当成切换。
- 系统自带的 `Ctrl+Space` 输入法开关热键已由 `scripts/lanpc/deploy.ps1` 在注册表里停用（重新登录后生效），`Ctrl+Space` 归还给应用。
- 语言栏在直通态显示为英文（A）；任务栏的系统输入法指示器仍是 Weasel。任务栏上的两个图标（中/英状态 + 小狼毫标志）是 Windows 对所有输入法的标准显示，不是两个输入法。
- 没有文本框获得焦点时（桌面、列表、托盘）按键不经过输入法，`Ctrl+Shift` 由 `WeaselTSF/Passthrough.cpp` 的线程级键盘钩子识别（只在本线程有焦点时安装，进程内运行，不吞任何按键）。
- 切到直通态时正在输入的拼音被清除，不上屏。
- Windows Terminal 等没有文本存储的应用读不到前文，行首判断完全靠影子尾巴（与 macOS 终端同级）。
- 不走 TSF 的应用不会上报焦点，角色沿用上一次的结果。
- `slash_command/idle_timeout` 在 Windows 上只支持 1–255 的整秒，超出会被截断并在 WeaselServer 日志里告警。
- 部署新 DLL 后，已经在运行的应用要重启才会加载新版本。
- 字体不同（Noto Sans SC / 微软雅黑 vs 苹方），外观还原到几何与配色，不含字形。
- 候选窗 `max_width: 0`，横排永不换行，所以不存在 macOS 那种序号孤立或邮箱拆行的问题。

## 新增或修改 macOS 功能后的流程

1. 在本仓库改完并通过 `./scripts/test-local.sh`。
2. 运行 `./scripts/check-windows-parity.sh`，看哪些行被列为「待移植」。
3. 在 Weasel fork 里移植：纯逻辑进 `include/parity/*.h` 并在 `test/TestParity/TestParity.cpp` 补对应用例；平台接线进 `WeaselTSF/Passthrough.cpp` 或 `RimeWithWeasel/Parity.cpp`。
4. `scripts/build-deploy-lanpc.sh`，再 `scripts/test-lanpc.sh`；配置有变动则运行 IT-specialist 的 `sync.sh`。
5. 把上表对应行的「已移植至」更新为当前提交；如果是全新的功能就加一行。
6. 再跑一次 `./scripts/check-windows-parity.sh`，退出码应为 0。

## 回滚

官方 Nightly 安装包与原始二进制备份在 lanPC 的 `D:\Backups\weasel-official\`。重新运行官方安装包，再跑一次 `sync.sh`
（检测不到 `parity-build.txt` 时会自动恢复 `recognizer/patterns/path` 并跳过 `slash_command` / `auto_switch` 段）。
