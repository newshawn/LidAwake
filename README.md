# LidAwake

轻量级 macOS 原生菜单栏工具（纯 AppKit，无外部依赖），用于一键控制合盖不休眠，并内置 macOS 全局菜单栏图标间距调节器。

## 功能

- **合盖不休眠切换**：通过 `pmset -a disablesleep` 控制 MacBook 合盖后保持运行，支持一键切换与真实状态校验。
- **定时保持清醒**：支持设定 1、2、4、8 小时后自动恢复正常休眠。
- **拔电自动恢复**：从外接电源（AC）切回电池供电时自动恢复正常休眠，防止装进包里忘记关。
- **可选免密切换**：按最小权限原则写入 `/etc/sudoers.d/lidawake`（仅放行 `pmset -a disablesleep 0/1`），随时可一键移除。
- **登录自启**：通过用户级 `LaunchAgents` 配置登录时自动启动。
- **系统菜单栏间距调节**：内置快捷档位（系统默认、`8 / 8`、`6 / 6`、`4 / 4`）与双滑块自定义弹窗，直接读写当前主机全局偏好 `NSStatusItemSpacing` 和 `NSStatusItemSelectionPadding`，支持一键恢复系统默认。

## 构建与安装

需要 macOS 13 及以上系统（Apple Silicon），安装 Xcode Command Line Tools 即可：

```bash
./build.sh
open -a "/Applications/LidAwake.app"
```

## 说明

调整系统菜单栏间距后，系统控制中心图标会立即刷新；已运行的第三方菜单栏应用在启动时读取间距，重启对应应用或注销重新登录后即可全量对齐。
