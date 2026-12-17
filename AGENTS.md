## Agent skills

### Issue tracker

本项目使用 GitHub Issues。创建、读取或更新任务及依赖前，阅读 [任务跟踪约定](docs/agents/issue-tracker.md)。

### Triage labels

分类任务或变更状态前，阅读 [标签映射](docs/agents/triage-labels.md)。

### Domain docs

本项目采用单一领域上下文。探索代码或编写领域相关内容前，阅读 [领域文档约定](docs/agents/domain.md)。

## NTFS 驱动、授权与实机操作

处理 NTFS 挂载、授权或安装说明前，先读[驱动来源、更新策略和实机注意事项](docs/ntfs-acceptance.md)。本项目使用 `ntfs-3g-mac` 提供的 `mount_ntfs` 脚本及其参数，另需 macFUSE。受限助手使用经过校验的独立文件，禁止直接以管理员权限跟随 Homebrew 软链接。

用户曾在频繁读写 NTFS 卷时遇到 Finder 卡住，重启后才恢复。操作真实 NTFS 卷前，先完成代码检查和模拟测试，确认允许的操作范围。不要在用户的数据盘上压测或循环重试。
