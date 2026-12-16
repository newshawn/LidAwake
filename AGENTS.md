# LidAwake 专属注意事项

轻量级 macOS 原生防休眠与合盖低功耗菜单栏工具（纯 AppKit + IOKit，零外部依赖）。

## 电源状态安全红线

- 咖啡因模式下的合盖防休眠与 `-b/-c` 低功耗模式由持久化账本管理（`PowerEngine.swift` / `SessionController.swift`），任何改动必须保持退出清理、崩溃恢复与电量/过热保护逻辑完整，严禁跳过恢复路径导致系统休眠设置锁死。
- 输入法保护（`InputSourceGuard.swift`）仅在密码框安全输入或锁屏结束且系统停留在 ABC 时切回原输入法，不干预用户平时手动切换 ABC。

## 构建、测试与安装

- 仅依赖 macOS Command Line Tools（Apple Silicon）：运行 `./build.sh --test` 执行 `Tests/` 单元测试，`./build.sh --test-tsan` 运行 ThreadSanitizer 并发检测，`./build.sh` 编译、签名并安装到 `/Applications/LidAwake.app`（`--build-only` 仅构建不安装）。
- 产物安装至 `/Applications/LidAwake.app`，自启配置位于 `~/Library/LaunchAgents/com.local.lidawake.plist`；替换前先退出运行中实例并备份旧包。
