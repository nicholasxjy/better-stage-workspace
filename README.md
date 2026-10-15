# better-stage-workspace

macOS 工作区管理器：多工作区快捷键切换 + Stage Manager 风格的实时预览 sidebar。

- 每块显示器一条 sidebar，实时预览本屏所有工作区并高亮当前工作区；各屏独立切换。
- 窗口区默认 BSP 平铺，可按工作区切换为 niri 式的滚动列布局或浮动布局；间距可配置。
- 快捷键切换工作区、迁移窗口；按应用规则分配新窗口；浮动规则排除不适合平铺的窗口。

## 安装与运行

需要 macOS 26+ 和 Xcode 27（Swift 6.2+）。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/build-app.sh          # 生成 dist/Better Stage.app
open "dist/Better Stage.app"
swift test                      # 运行核心模型测试
./scripts/e2e.sh                # 端到端放置测试：辅助应用在主屏上开真实窗口，需要终端有辅助功能权限
```

首次启动需授予“辅助功能”（管理窗口）和“屏幕录制”（实时预览）权限，并关闭系统“台前调度”。ad-hoc 签名每次重新构建后可能要重新授权，设置 `SIGN_IDENTITY` 使用固定证书可避免。

不授予权限也可以用模拟窗口预览界面：

```sh
swift run BetterStage --demo                  # 模拟窗口，支持 BSP、滚动列与全部快捷键
swift run BetterStage --demo --cycle          # 每 1.2 秒自动切换工作区
swift run BetterStage --demo --position top   # sidebar 放在顶部
```

## 配置

配置文件：`~/.config/better-stage/config.json`。首次启动自动生成示例；保存后自动重新加载，也可用菜单栏“重新加载配置”。所有字段均可省略，省略即用默认值；无效条目会被跳过并列在菜单栏“配置提示”中。

重新加载时，已有工作区的 BSP 树、滚动列和布局模式保持不变，新的间距、默认布局和规则用于之后的操作。

### 完整示例

```json
{
  "theme": "system",
  "dimInactiveWindows": true,
  "dimAmount": 0.25,
  "layout": { "default": "bsp" },
  "workspaces": [
    { "name": "代码" },
    { "name": "设计", "layout": "float" },
    { "name": "资料", "display": "secondary", "layout": "scroll" },
    { },
    { }
  ],
  "appRules": [
    { "bundleId": "com.apple.dt.Xcode", "workspace": "代码", "follow": true },
    { "bundleId": "com.apple.Safari", "workspace": "资料" }
  ],
  "floatRules": [
    { "bundleId": "com.apple.systempreferences" },
    { "bundleId": "com.tinyspeck.slackmacgap", "title": "Huddle" }
  ],
  "gaps": { "outer": 12, "inner": 8 },
  "sidebar": { "position": "left", "size": 212, "showWallpaper": true, "livePreview": true },
  "hotkeys": {
    "ctrl+alt+b": "balance",
    "alt+shift+cmd+1": "move-window-follow 代码",
    "ctrl+alt+r": "none"
  },
  "previewFPS": 8
}
```

### 字段一览

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `theme` | `system` / `dark` / `light` | `system` | sidebar 与菜单的外观 |
| `dimInactiveWindows` | bool | `true` | 同屏非聚焦应用的窗口变暗 |
| `dimAmount` | 0.05–0.8 | `0.25` | 变暗程度 |
| `layout.default` | `bsp` / `scroll` / `float` | `bsp` | 工作区的默认布局 |
| `workspaces` | 数组 | 5 个未命名工作区 | 见下文 |
| `appRules` | 数组 | 无 | 新窗口归属规则，见下文 |
| `floatRules` | 数组 | 无 | 不参与平铺的窗口，见下文 |
| `gaps.outer` | 0–64 | `12` | 屏幕可见区域边缘、sidebar、窗口区之间的距离 |
| `gaps.inner` | 0–64 | `8` | 相邻平铺窗口之间的距离 |
| `sidebar.position` | `left` / `right` / `top` | `left` | sidebar 位置 |
| `sidebar.size` | 96–480 | `212`（顶部为 `150`） | 宽度；位于顶部时为高度 |
| `sidebar.showWallpaper` | bool | `true` | 预览卡片是否绘制桌面背景 |
| `sidebar.livePreview` | bool | `true` | 其他工作区的预览是否实时更新 |
| `hotkeys` | 对象 | 见默认键位 | 合并到默认键位之上，已配置命令的默认键位会释放，见下文 |
| `previewFPS` | 1–15 | `8` | 实时预览帧率上限 |

数值超出范围时取最近的边界值。旧字段名 `strip` 仍可代替 `sidebar`，但会在“配置提示”里提示改名。

### `workspaces`

按数组顺序创建工作区，序号从 1 开始。每项可选：

- `name`：显示名称，也可在规则和命令中引用。省略时显示序号。名称重复、或与其他工作区的序号冲突（例如第 3 个叫 `"1"`）时改用序号。
- `layout`：`bsp`、`scroll` 或 `float`，覆盖 `layout.default`。运行中可用 `layout` 命令、`toggle-layout` 或菜单栏切换。
- `display`：指定显示器。可选值：
  - `main`（或 `primary`）：主显示器
  - `secondary`：第一个非主显示器
  - 数字：按从左到右排列的第 N 块显示器
  - 其他文本：显示器名称中包含该文本（不区分大小写）

  未指定或该显示器不存在时，工作区放在主显示器；指定的显示器断开后工作区移到主显示器，重新连接时迁回。没有工作区的显示器会借用一个未指定 `display` 的工作区，无可借用时新建一个。

### `appRules`

决定应用**新打开的窗口**进入哪个工作区；之后仍可手动迁走，启动时已存在的窗口不受影响。没有匹配规则的新窗口进入当前工作区。

- `bundleId`：应用的 Bundle ID，可用 `osascript -e 'id of app "Xcode"'` 查询。
- `workspace`：工作区名称或序号。
- `follow`：默认 `false`，新窗口被送到其他工作区时不切换；为 `true` 时切换过去。

### `floatRules`

匹配的窗口不参与平铺，浮动在平铺窗口之上。

- `bundleId`：必填。
- `title`：可选，窗口标题包含该文本即匹配（不区分大小写）；省略则匹配该应用的所有窗口。

不可调整尺寸的窗口自动浮动；应用最小尺寸放不进格子时，窗口也会自动转为浮动并记入“配置提示”。滚动布局中只是宽度放不下时，改为把所在列加宽到窗口宽度（不超过窗口区宽度），不转为浮动。只有应用对多次放置都回以同一个更大的尺寸（约 1 秒）才算放不进；应用忙、尚未完成调整或把窗口挪回原位时会重新放置，不会转为浮动。

### 滚动布局（`scroll`）

仿 [niri](https://github.com/YaLTeR/niri) 的滚动平铺：工作区的平铺窗口排成一条向右无限延伸的列带，屏幕上的窗口区是这条列带的视口。

- 每列宽度是窗口区宽度的比例，新列默认 1/2，所以两列正好铺满；列内多个窗口上下均分高度。
- 新窗口在聚焦列的右侧新开一列。
- 视口跟随焦点：焦点落到视口外的窗口上（快捷键、⌘Tab、点击露出的部分、新开窗口）时，列带滚动到刚好把整列露出来；关闭窗口后不留空白。
- 完全滚出视口的列像其他工作区的窗口一样停放在屏幕角落，预览照常采集；部分露出的列照常显示，被屏幕边缘截断，但如果露出部分会越到另一块显示器上就改为停放。
- 工作区预览卡片显示视口内的内容。

### `sidebar.livePreview`

- 开启：其他工作区的预览持续实时更新。
- 关闭：工作区离开屏幕时拍一张画面，之后保持不变，节省采集资源。

当前工作区的卡片始终不采集（窗口就在屏幕上），切走后再恢复。采集失败时卡片保留最近一张画面，从未采集过的窗口显示应用图标。菜单栏“实时预览”可直接切换并写回配置。

### `hotkeys`

格式为 `"组合键": "命令"`，合并到默认键位之上：同一组合键以配置为准，命令写 `"none"` 表示解绑默认键位。为某个命令配置了键位后，该命令的默认键位全部释放（例如 `"ctrl+alt+b": "balance"` 会让 ⌃⌥0 不再绑定；`"cmd+alt+h": "focus left"` 同时释放 ⌃⌥← 和 ⌃⌥H）。命令按解析结果比较，`workspace 代码` 与 `workspace 1` 视为同一命令；无效命令和 `"none"` 不释放任何命令的默认键位。

**组合键写法**：修饰键与按键用 `+` 连接，至少包含一个修饰键。

- 修饰键：`ctrl` / `control`、`alt` / `opt` / `option`、`shift`、`cmd` / `command`，也可写符号 `⌃⌥⇧⌘`（如 `⌥⇧tab`）。
- 按键：字母、数字、符号 `-` `=` `[` `]` `;` `'` `,` `.` `/` `\` 和反引号、`left` `right` `up` `down`、`tab` `space` `return` `delete` `escape`、`f1`–`f12`。加号键请写 `=`。按键位置按美式 ANSI 布局识别。

**命令与默认键位**：

| 命令 | 作用 | 默认键位 |
| --- | --- | --- |
| `workspace <名称或序号>` | 切换到工作区 | ⌥1–9 |
| `move-window <名称或序号>` | 把聚焦窗口移过去，自己留在原处 | ⌥⇧1–9 |
| `move-window-follow <名称或序号>` | 把聚焦窗口移过去并跟过去 | 未绑定 |
| `workspace-back-and-forth` | 回到上一个工作区 | ⌥⇥ |
| `workspace-next` / `workspace-prev` | 本屏下一个 / 上一个工作区 | ⌥] / ⌥[ |
| `move-workspace-to-next-display` | 把当前工作区移到下一块显示器 | ⌃⌥⌘→ |
| `focus left/down/up/right` | 按方向切换焦点 | ⌃⌥ ←↓↑→，或 ⌃⌥ H/J/K/L |
| `swap left/down/up/right` | BSP：与该方向的平铺窗口交换；滚动：左右移动整列，上下在列内移动 | ⌃⌥⇧ ←↓↑→ |
| `resize grow` / `resize shrink` | BSP：当前拆分比例 ±5%；滚动：当前列宽 ±10% 窗口区宽度 | ⌃⌥= / ⌃⌥- |
| `balance` | BSP：均分所有拆分；滚动：所有列恢复 1/2 宽 | ⌃⌥0 |
| `rotate` | 聚焦窗口所在子树旋转 90°（仅 BSP） | ⌃⌥R |
| `consume-or-expel left/right` | 滚动：独占一列的窗口并入该侧相邻列的底部；与其他窗口同列时移出为该侧的新列 | ⌃⌥[ / ⌃⌥] |
| `cycle-column-width` | 滚动：当前列宽在 1/3、1/2、2/3 之间循环 | ⌃⌥W |
| `layout bsp/scroll/float` | 当前工作区改用指定布局 | 未绑定 |
| `toggle-layout` | 当前工作区在浮动与上次使用的平铺布局（BSP 或滚动）之间切换 | ⌃⌥Space |
| `toggle-float` | 聚焦窗口单独浮动 / 回到平铺 | ⌃⌥F |

`swap`、`resize`、`balance`、`rotate`、`consume-or-expel`、`cycle-column-width` 只作用于平铺窗口，在不适用的布局中不做任何事。滚动布局下 `focus` 左右沿列移动（进入一列时回到该列最近聚焦的窗口）、上下在列内移动，并把目标列滚入视口；浮动布局下 `focus` 按窗口中心找最近的邻居。超出工作区数量的默认 ⌥N 键位会被忽略。

## 其他交互

- **鼠标**：拖动平铺窗口落到另一个平铺窗口上会交换，落空则弹回原格子，拖到另一块屏会并入那里的当前工作区；拖动平铺窗口的边缘只移动被拖动那条边的拆分线；滚动布局中拖动左右边缘改变列宽，拖左边缘时右边缘保持不动。只有在窗口上（或其边缘附近）按下的鼠标才算拖动，应用自己挪动窗口不会被当成拖动。
- **布局保持**：每次放置后都会回读窗口位置，应用没跟上、把窗口挪回原位或之后自己移动窗口时会重新放回格子（同一窗口 10 秒内最多纠正 3 次，避免与不断调整尺寸的应用拉锯）；停放的窗口被移回屏幕时会重新停放。关闭的窗口即使漏发通知也会被定期清理，不留空格子。
- **隐藏与全屏**：应用被隐藏（⌘H）或窗口进入原生全屏时，它的格子让给其他窗口；恢复显示或退出全屏后重新插入布局。
- **菜单栏**：可切换当前工作区的布局、“实时预览”“淡化其他应用窗口”“主题”（只改写配置中的对应一项）和“开机启动”（需从应用包运行），以及重新加载配置、查看配置提示、“恢复所有窗口并退出”。
- **窗口恢复**：非当前工作区的窗口被停放在屏幕角落。正常退出时会全部放回；工作区归属、BSP 树和滚动列运行中持续写入 `~/Library/Application Support/BetterStage/recovery.json`，崩溃后重新启动可据此恢复。

## 限制与验证状态

- 原生全屏窗口只让出格子，不管理它所在的 Space；不处理系统 Spaces、弹窗与子窗口；需要关闭系统“台前调度”。
- 已验证：核心模型测试全部通过；`--demo` 下 sidebar 渲染、实时帧管线与切换正常；端到端测试（`scripts/e2e.sh`）用真实窗口验证了放置、回读重试、最小尺寸判定、字符网格、无响应应用、连续放置只执行最后一次、停放与纠正次数上限，以及滚动布局下列的停放与滚回、被屏幕边缘截断的列（macOS 保留屏外位置）和越到相邻显示器时改为停放。
- 尚未在授权后的真机上完整验收：拖动交换与边缘调整、隐藏应用与原生全屏、停放窗口的持续采集、双屏行为，以及滚动布局在完整应用中的使用（焦点跟随滚动、拖动列宽）。
- 滚动布局没有滚动动画：列滚入视口时窗口直接出现在新位置；列内窗口只能均分高度。

## 代码结构

- `Sources/WorkspaceCore`：不依赖 AppKit 的状态模型、BSP 树、滚动列（`ScrollColumns`）、配置解析与几何计算，由 `Tests/WorkspaceCoreTests` 覆盖。
- `Sources/BetterStage/Platform`：Accessibility 窗口跟踪、放置与回读校验（`PlacementSupervisor`）、全局快捷键、权限、恢复文件、配置监听。`Tests/BetterStageE2ETests` 用 `Tests/E2EWindowHost` 的真实窗口端到端验证放置。
- `Sources/BetterStage/Preview`：ScreenCaptureKit 逐窗口采集。
- `Sources/BetterStage/UI`：各显示器的 sidebar（SwiftUI + Liquid Glass）。
