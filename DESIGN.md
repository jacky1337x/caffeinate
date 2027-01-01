---
name: Caffeinate for macOS
description: 用显示器排列和系统读数说明当前工作站状态，在原生控件中调整防休眠策略。
colors:
  awakeAmber: "rgb(85% 47% 4%)"
  shieldIndigo: "rgb(24% 46% 86%)"
  secureGreen: "rgb(13% 62% 34%)"
  lockCrimson: "rgb(80% 22% 20%)"
  warningOrange: "rgb(88% 48% 8%)"
typography:
  title3:
    fontFamily: system-ui
    fontWeight: 600
  body:
    fontFamily: system-ui
    fontWeight: 400
  reading:
    fontFamily: system-ui
    fontWeight: 500
  callout:
    fontFamily: system-ui
    fontWeight: 400
  caption:
    fontFamily: system-ui
    fontWeight: 400
rounded:
  group: "14pt"
  destination: "10pt"
  symbol: "6pt"
  displayLabel: "7pt"
spacing:
  detailInset: "28pt"
  overviewGap: "20pt"
  sectionGap: "18pt"
  panelInset: "16pt"
  moduleGap: "14pt"
  rowGap: "10pt"
  rowInset: "9pt"
  timerGap: "6pt"
components:
  destination:
    rounded: "{rounded.destination}"
    padding: "0 10pt"
  display-map:
    height: "144pt"
    spaciousHeight: "228pt"
    padding: "0 6pt"
  display-map-expanded:
    height: "184pt"
  session-controls:
    rounded: "{rounded.group}"
    padding: "0 16pt"
  mode-symbol:
    size: "42pt"
  module:
    rounded: "{rounded.group}"
    padding: "14pt"
  panel:
    width: "376pt"
    padding: "{spacing.panelInset}"
    modeSymbolSize: "34pt"
    rowSymbolWidth: "18pt"
  toggle-row:
    padding: "9pt 0"
    typography: "{typography.body}"
  button-lock:
    typography: "{typography.body}"
  button-dashboard:
    typography: "{typography.body}"
  button-link:
    typography: "{typography.callout}"
  notice:
    typography: "{typography.body}"
---

# Design System: Caffeinate for macOS

## Overview

**Creative North Star: "工作站一览"**

离开工位前，用户要看清哪几块屏幕在线、Mac 是否接电、定时何时结束。控制台把显示器按实际位置排开，接着给出供电、上盖和锁屏读数，再列出可修改的防休眠设置。

菜单栏面板把同一会话压缩到一次点击内。窗口、工具栏和控件沿用 macOS 外观。蓝色海浪只出现在显示器示意图内，帮助用户识别主屏和相邻桌面。

**Key Characteristics**

- 显示器可逐块查看，镜像成员共享一个入口。
- 实测状态和用户选择分开显示。
- 常用操作始终可达，诊断细节按需展开。

## Colors

### Primary

侧栏选中行使用系统 `controlAccentColor`。链接、主要按钮和拖放目标跟随系统强调色。模式图标和事件提示使用 [CaffeinateTheme](SharedUI/DesignTokens.swift) 的 sRGB 色值。

- **琥珀色**（`awakeAmber`）标识标准防休眠，**靛蓝色**（`shieldIndigo`）标识合盖护盾。关闭时使用 `.secondary`。
- **绿色**（`secureGreen`）表示已生效的资源或成功事件。**橙色**（`warningOrange`）提示断连、待恢复或其他异常。**深红色**（`lockCrimson`）用于锁屏事件和错误。

### Neutral

窗口采用 `windowBackgroundColor`。主次文字使用 `.primary` 和 `.secondary`。分组在浅色下叠加 3.1% 主色，在深色下叠加 5.5% 白色。

控制台和后台服务的 `MacNoticeLabel` 只给警告符号着色。消息正文使用 `.primary`，允许多行显示，确保两种外观下都能读清故障原因。

## Typography

沿用 SwiftUI 系统字体、字级和行高，中文随系统字形回退。标题用 `.title2`，模式名与面板标题用 `.title3`，均为半粗体。分组标题用 `.headline`，设置行用 `.body`。读数用中等字重的 `.callout`，标签和截止时间用 `.caption`。倒计时、百分比和数量使用 `.monospacedDigit()`。

## Layout

尺寸单位为 macOS 逻辑点。主窗口按屏幕可用宽度的 85% 和高度的 90% 打开，初始尺寸上限 1360 × 920，最小为 800 × 550，小屏优先适应可用区域。统一工具栏下使用 `NavigationSplitView`，侧栏推荐宽度 222，可在 200–278 之间调整。详情居中并纵向滚动，总览最大宽度 1060，其余页面为 920。详情区域宽高均达到 800 时，总览的显示器排列图增高至 228，分组间距从 20 增至 26。

按组件可用宽度调整布局。会话控件窄于 625 时将模式分段选择器换为菜单。模块区窄于 620 时改为单列，宽屏可并排放置两个半宽模块。服务窗口初始为 620 × 640，最小为 510 × 440，共用会话控件。

## Elevation & Depth

侧栏和服务窗口底栏使用 `.bar` 材质。分组依靠填色和分隔线区分层次。显示器外壳下方的黑色阴影不透明度为 16%，半径 3，下移 2。镜像和虚拟屏图标的黑色阴影不透明度为 45%，半径 2，下移 1。

## Shapes

分组和侧栏选中行使用连续圆角。分组内描边宽 1，主色不透明度为 6.6%，开启增强对比度时升至 38%。拖放目标改用宽 2 的强调色描边。控制台用 42 点圆形底图搭配 21 点的 SF Symbol。菜单栏面板用 34 点圆形底图搭配 16 点咖啡杯或 18 点盾牌。

## Components

- **侧栏**将主机名置于应用名下方，机型和系统版本置底。导航行最低 37 点，悬停时叠加 6.5% 主色。选中行标题加粗，图标底色转白，支持上下方向键切换。
- **[显示器排列](Apps/CaffeinateMac/Views/DisplayOverview.swift)** 按 Quartz 坐标等比绘制，保留竖屏与负坐标。实体主屏有菜单栏，虚拟屏用虚线。空间足够时悬停显示名称和分辨率，点击可查看详情。辅助功能标签包含每个成员的名称、角色和分辨率。
- **[会话控件](Apps/CaffeinateMac/Views/MacControls.swift)** 将模式、定时、显示器常亮和适用的合盖策略放在同组。设置行最低 42 点，左侧图标占 20 点，右侧保留原生菜单和小号开关。关闭防休眠时停用常亮开关。
- **[菜单栏面板](Apps/CaffeinateMac/Views/MenuBarPopoverView.swift)** 顶部显示模式和剩余时间。时长按钮允许点击同一选项重新计时。只有可选模块区滚动，高度上限 222 点。底部保留锁屏、控制台和编辑入口。锁屏待确认或已锁定时停用锁屏按钮。
- **[后台服务](Apps/CaffeinateMac/Views/ServiceDashboardView.swift)** 在断连时标注上次同步时间，旧读数只读。底栏分别说明关闭界面和完全退出的影响。

## Do's and Don'ts

### Do:

- **Do** 在控制台操作区上方显示故障及可用的重试操作，面板中的告警放在可滚动模块之外。
- **Do** 保留键盘焦点与文字状态。开启减弱动态效果时取消悬停和模式切换动画。

### Don't:

- **Don't** 把读取失败显示为零台设备，或在系统确认前显示已锁屏。
- **Don't** 以虚拟屏在线推断任务仍在运行，也不要读取用户桌面生成示意图。
