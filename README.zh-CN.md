> **Languages / 语言：** [English](README.md) · **简体中文**

# Codex Quota

<a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-green.svg" alt="License: MIT"></a>

面向多 Codex 账号的本地 CLI：一眼对比各账号配额，并在不重复完整登出/登录流程的情况下切换 Codex Desktop 凭据。

凭据保存在本机 `~/.codex-quota/`；Codex Desktop 仍照常使用 `~/.codex/auth.json`。

## 项目目的

当你维护多个 Codex 账号时，这个工具主要解决两个日常问题：

1. **下一个该用哪个账号？**  
   账号一多，很容易搞不清每个计划还剩多少。`codex-quota status` 会展示重置时间、剩余配额（5 小时与周窗口）、可用重置次数、订阅计划以及认证告警，帮助你快速做出选择。

2. **在 Codex Desktop 里切换账号很麻烦。**  
   常规流程是：登出 → 认证新账号 → 2FA → 再跳回 Desktop。本工具将这一流程压缩为：退出 Codex Desktop → 激活下一个已保存账号 → 重新打开 Desktop：

   ```text
   退出 Codex Desktop  →  activate 下一个账号  →  重新打开 Codex Desktop
   ```

> [!IMPORTANT]
> 执行 `activate` 前请先退出 Codex Desktop，切换完成后再重新打开或刷新 Desktop。若 Desktop 仍在运行，仅在能接受「可能要重启后才生效」时使用 `activate --force`。

## 环境要求

- macOS
- [Codex CLI](https://github.com/openai/codex)（`codex` 已在 `PATH` 中）
- `bash`、`jq`、`curl`

## 快速开始

### 1. 克隆仓库

```bash
git clone <repository-url> codex-quota
cd codex-quota
```

### 2. 将 CLI 加入 PATH

把项目 `bin` 目录追加到 shell 配置中：

```bash
# zsh (~/.zshrc)
export PATH="/path/to/codex-quota/bin:$PATH"
```

重新加载 shell 后验证：

```bash
codex-quota --help
```

首次运行命令时，会在 `~/.codex-quota/` 下创建本地存储。

## 使用场景

### 添加账号

注册本地账号名称。此步骤只创建 profile 目录，不会登录。

```bash
codex-quota add work_plus
codex-quota add personal_free
codex-quota list
```

若只需 CLI 隔离 profile（独立 `CODEX_HOME`，不用于 Desktop 切换）：

```bash
codex-quota add lab_cli --cli-isolated
```

### 登录账号

通过 device-auth 登录，并将凭据仅保存到该 profile。不会自动切换 Desktop。

```bash
codex-quota login work_plus
```

Desktop 向 profile 登录完成后，需要切换 Desktop 时再执行 `activate`。

**另一种方式：** 若你已在 Codex Desktop 中登录目标账号，可在不登出的情况下导入当前 live 凭据：

```bash
codex-quota import-active work_plus --create
```

### 查看各账号状态

展示每个已注册账号的认证状态、计划、订阅到期、配额窗口与告警：

```bash
codex-quota status
```

示例输出（数值仅供说明）：

```text
Codex Account Quota
Local time: 2026-06-16 21:42 CST

ACCOUNT       EMAIL                 ACTIVE  MODE                AUTH  ACCESS  REFRESH  PLAN  SUB EXPIRES  5H LEFT  5H RESET     WEEKLY LEFT  WEEKLY RESET  AVAIL RESET  WARN
work_plus     user.work@example.com yes     desktop_preserving  yes   yes     yes      plus  2026-06-22   86%      06-17 02:08  23%          06-18 11:05   1            desktop-running
personal_free personal@example.com  no      desktop_preserving  yes   yes     yes      free  2026-07-03   99%      06-17 02:42  34%          06-18 14:33   1            
team_shared   team@example.com      no      desktop_preserving  yes   yes     yes      plus  2026-07-08   45%      06-17 05:15  12%          06-21 11:42   0            
```

主要列说明：

| 列名 | 含义 |
| --- | --- |
| `5H LEFT` / `5H RESET` | 短窗口剩余配额与重置时间 |
| `WEEKLY LEFT` / `WEEKLY RESET` | 周窗口剩余配额与重置时间 |
| `AVAIL RESET` | 可用重置次数（对应 Desktop「可用重置」） |
| `WARN` | 精简告警标签，逗号分隔（见下表） |

配额在凭据允许时从 Codex usage API 拉取；无法获取时显示 `-`，不会猜测数值。

#### WARN 标签说明

同一账号可能同时出现多个标签，以逗号连接（例如 `no-auth,quota-stub`）。

| 标签 | 含义 | 建议处理 |
| --- | --- | --- |
| `no-auth` | profile 缺少 `auth.json`，或其中没有可用的 access token。 | 执行 `codex-quota login <account>` 或 `import-active <account>`。 |
| `corrupt-auth` | 存在 `auth.json` 但不是合法 JSON。 | 从备份恢复或重新登录。 |
| `active-drift` | `active.json` 记录该账号为 active，但 live `~/.codex/auth.json` 已与 profile 不一致；`ACTIVE` 显示 `?`。 | 若 Desktop 正在使用该账号，执行 `import-active <account>`；否则用 `activate <account>` 明确切换。 |
| `desktop-running` | 检测到 Codex Desktop 正在运行；表格每一行都会附加此标签。 | `activate` 前先退出 Desktop，切换后再重新打开。 |
| `jq-unavailable` | 未安装 `jq`；token 列可能显示 `?`，配额无法解析。 | 安装 `jq` 后重新运行 `status`。 |
| `curl-unavailable` | 未安装 `curl`；无法调用 usage API。 | 安装 `curl` 后重新运行 `status`。 |
| `quota-unavailable` | 配额查询失败：缺少 OAuth 字段、网络/代理错误，或 refresh 后 usage API 仍失败。 | 检查网络/代理，重新登录并执行 `import-active <account>`。 |
| `quota-partial` | 已使用ID Token读取到订阅计划和到期时间，但是usage配额无法获取（常见于凭据过期）。 | 重新登录并执行 `import-active <account>`。 |
| `quota-stub` | 没有可用于查询的 profile `auth.json`；配额列保持 `-`。 | 为该账号登录或 import 凭据。 |

表格下方还可能打印汇总提示：例如所有账号都无法获取配额，或部分账号出现 `quota-partial`。

### 为 Codex Desktop 激活账号

将 Desktop 切换到已保存的 profile。替换前会先为当前 `~/.codex/auth.json` 创建带时间戳的备份。

```bash
# 1. 退出 Codex Desktop
codex-quota activate work_plus

# 2. 重新打开 Codex Desktop，确认账号正确
```

若 Desktop 仍在运行：

```bash
codex-quota activate work_plus --force
```

### 登出与删除凭据

删除某个账号的本地凭据：

```bash
# 在该 profile 下执行 codex logout，并删除其 auth.json
codex-quota logout work_plus

# 或仅删除已保存的 auth.json（不调用 codex logout）
codex-quota delete-auth work_plus
```

彻底移除账号注册项与 profile 目录：

```bash
codex-quota remove work_plus
```

> [!NOTE]
> `logout` 与 `delete-auth` 不会修改 `~/.codex/auth.json`，除非它仍与 profile 副本一致。Desktop 会继续使用当前 live 文件中的凭据。

## 典型工作流

**从 Desktop 导入第一个账号（当前已登录）：**

```bash
codex-quota import-active main --create
codex-quota status
```

**添加第二个账号并切换 Desktop：**

```bash
codex-quota add backup
codex-quota login backup
# 退出 Codex Desktop
codex-quota activate backup
# 重新打开 Codex Desktop
codex-quota status
```

**以指定 profile 运行 Codex CLI，不影响 Desktop：**

```bash
codex-quota use lab_cli -- codex --help
```

## 存储结构

```text
~/.codex-quota/
  accounts/<account>/auth.json    已保存的 profile 凭据
  accounts/<account>/profile.json 账号元数据（mode、email 等）
  active.json                     最近 import/activate 的 profile
  backups/                        activate 前的 auth.json 备份

~/.codex/auth.json                Desktop / 默认 CLI 的 live 凭据
```

## 配置

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CQ_HTTP_PROXY` | `http://127.0.0.1:7897` | 配额与 token 刷新请求的 HTTP 代理。设为 `0`、`off` 或 `false` 可禁用。 |
| `CQ_QUOTA_USAGE_URL` | ChatGPT wham usage API | 覆盖 usage 接口地址。 |

## 命令速查

```bash
codex-quota add <account> [--cli-isolated]
codex-quota import-active <account> [--create]
codex-quota login <account>
codex-quota activate <account> [--force]
codex-quota logout <account>
codex-quota delete-auth <account>
codex-quota remove <account>
codex-quota list
codex-quota status
codex-quota use <account> -- <command...>
```

完整选项说明请运行 `codex-quota --help`。

## 安全说明

- 不会打印 access token、refresh token 或 ID token。
- 每个账号独立保存凭据文件，不会合并到单一明文 token 存储。
- `activate` 在替换 live `auth.json` 前始终会先备份。
