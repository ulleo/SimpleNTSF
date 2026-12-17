# 卷查询样例

## 模拟数据

`info-ntfs.plist` 和 `list-single.plist` 用于模拟字段结构，没有使用真实磁盘或 macOS 12 的输出。

本机 `diskutil` 手册列出了 `list -plist`、`info -plist` 和 `apfs list -plist`。字段拼写已对照本机的 `diskutil` 程序核实，嵌套结构和可选字段仍需用真实介质验收。测试覆盖了缺少可选字段的情况。必填的身份信息格式错误时，程序应报告异常，不能自行生成卷 UUID。

## 实机记录

`captured-macos27-*.plist` 摘录自 2026 年 10 月 19 日 Apple Silicon Mac 上的 `diskutil info -plist` 输出。系统版本为 macOS 27.0.1（26A434）。NTFS 卷通过 ntfs-3g 2022.10.3 和 macFUSE 挂载，HFS+ 和 exFAT 卷沿用当时的挂载状态。

样例中的设备标识、UUID、卷名和路径已替换，保留了原始字段名、值类型、文件系统名称与可写标志，省略了无关字段。回放测试中的空间用量仍为模拟数据。

这些样例只验证上述系统和卷格式的详情解析。完整磁盘枚举、其他文件系统和 macOS 12 兼容性仍需单独验证。
