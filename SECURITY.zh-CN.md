[English](SECURITY.md) | [简体中文](SECURITY.zh-CN.md)

# 安全策略

## 支持的版本

Zarnet 处于 1.0 之前阶段。安全修复面向最新 `main` 分支，不承诺为旧提交提供长期支持或回移。

## 报告漏洞

**请不要为安全漏洞公开提交 GitHub issue。**

请通过 GitHub 私下报告：打开仓库 [chy3xyz/zarnet](https://github.com/chy3xyz/zarnet/security) 的 Security 标签页；若界面提供 **Report a vulnerability**（私下漏洞报告）入口，请直接提交。若未显示该入口，请先通过 GitHub 联系维护者 [@chy3xyz](https://github.com/chy3xyz) 建立私下渠道，再提供利用细节。

请尽量包含：

- 受影响的版本/提交与构建模式（Debug / ReleaseFast / ReleaseSafe）；
- 操作系统与架构；
- 复现步骤或 PoC；
- 影响评估（认证绕过、内存安全、DoS、数据丢失等）；
- 如已有修复建议请一并说明；
- 是否计划公开披露及时间计划。

## 范围

在范围内（示例）：

- 协议解析缺陷、越界访问、算术溢出、内存泄漏或释放后使用；
- 认证绕过或 `requirepass` 处理问题；
- 通过慢客户端、超大帧、病态命令或锁饥饿导致的拒绝服务；
- AOF 回放/路径处理问题导致逃逸配置的 `--dir` 或数据损坏；
- sidecar 持久化解析漏洞。

不在范围内（示例）：

- 文档中明确说明尚未实现的功能（TLS、ACL、集群、复制、Lua、Streams、RDB 快照、AOF 重写）；
- 在公网暴露接口且未开启认证——请使用默认 `--bind 127.0.0.1` 或配置 `--requirepass`；
- 第三方 Redis 客户端问题；
- 社会工程或物理访问攻击。

## 处理预期

- 我们力争在数天内确认收到报告，但本项目为社区项目，处理能力有限。
- 请在修复与协同披露完成前不要公开细节。
- 除非你要求匿名，我们会在修复或发布说明中致谢报告者。

## 加固提示

- Zarnet 默认监听 `127.0.0.1:6379`。绑定到公网接口且未设置 `--requirepass` 会暴露未认证的数据存储。
- 慢客户端限制可通过 `--client-output-buffer-limit-hard`、`--client-output-buffer-limit-soft` 与 `--client-output-buffer-limit-soft-seconds` 配置。
- `CONFIG SET requirepass` 可运行时轮换密码，默认不持久化到磁盘。
