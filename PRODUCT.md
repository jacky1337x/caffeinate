# Caffeinate

<!-- impeccable:product-schema 1 -->

## Platform

adaptive

## Users

Mac 工作站用户和开发者需要离开工位后继续运行任务，也需要通过 iPhone 确认 Mac 的实际状态。

## Product Purpose

Caffeinate 管理防休眠、显示器和合盖保护。重点场景是外接供电的 MacBook 合盖接入扩展坞时，短暂的外屏断线可能触发休眠。虚拟屏挂载成功本身不能证明任务持续运行。

## Operating Context

菜单栏和控制台共用当前会话。独立服务可在关闭界面后继续运行。外部工具可以通过配置、CLI 或可选 MCP 进行管理。完整约束和功能状态见 [产品需求](docs/PRD.md)。

## Capabilities and Constraints

Mac 使用 SwiftUI 与 AppKit，支持 macOS 14 及以上。iPhone 伴侣使用 SwiftUI，支持 iOS 17 及以上。界面跟随系统语言和外观，支持英语、简体中文、繁体中文。离线、未知、待确认和失败必须分别如实显示。保留电池保护、恢复重试和信任校验。

## Brand Commitments

用户要求现代原生 macOS 体验。本轮改动集中于 Mac。暂以菜单栏快速操作和控制台观察工作站为主要使用路径，依据现有[交互规范](docs/UI_DESIGN.md)。
