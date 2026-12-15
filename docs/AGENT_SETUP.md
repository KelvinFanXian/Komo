# 配置本机 Agent

这份指南以 Codex 为例。完成后，可以让 Agent 通过 Komo 查询已授权的 PostgreSQL。Komo 在本机核验许可、从钥匙串取凭据并执行只读查询。支持本机 STDIO MCP 的其他客户端可以使用同一启动命令。

**许可服务随 Komo 桌面应用启动。** 用完主窗口可以关闭它，让 Komo 留在菜单栏。按 ⌘Q 退出后，即使 Agent 仍能列出 MCP 工具，也无法获得许可或执行查询。命令行和 MCP 都不会自动启动 Komo。

从 0.2.2 或更早版本首次升级时，打开新版 Komo，再重新加载一次已有会话的 Komo MCP。此后在同一路径升级，桌面服务就绪后，MCP 会在下一条消息到达时自动切换，无需重启 ChatGPT。升级中断的请求不会自动重放。保留本机钥匙串中的登记密钥，旧版程序无法读取新格式。

**只在访问数据库时使用 Komo。** 查看 Git 远程分支、推送 GitHub、下载依赖、调用普通 API 都不需要 Komo 许可。Git 推送仍遵循用户指令和仓库规则。通过工具或脚本代为执行数据库操作时仍须核验许可。

## 让 Agent 帮你接入

Komo 安装到「应用程序」后，可以把这句话交给要接入的本机 Agent。

> 我本机装了 Komo。请读取 `/Applications/Komo.app/Contents/Resources/AGENT_SETUP.md`，按这份指南检查并配置本机 MCP 和项目的 Agent 规则。已有配置就验证。如果需要我在 Komo 登记连接或授权，请告诉我在哪操作。

Agent 可以先检查是否已注册 `komo`，接着按客户端的配置方式完成注册并合并项目规则。数据库资料和凭据由用户在 Komo 窗口登记。MCP 加载后，Komo 会在握手时向客户端提供许可和口令规则。注册是让客户端收到这些规则的入口。

## 1. 在 Komo 登记连接和授权

1. 将 Komo 安装到「应用程序」目录并打开。选择「连接许可 → 新增连接 → PostgreSQL」。已有连接可以直接打开相应卡片。
2. 填写「连接代号」「访问地址」「数据库」「账号」，在「本机钥匙串 → 新凭据」填写数据库凭据并保存。下面用 `demo-pg` 作为示例代号，请使用自己的测试库代号。
3. 在该连接的卡片上点盾牌图标「授权」，将能力设为「数据库读」，口令填 `check`，设置有效期并点「保存授权」。用已有授权时，按登记的口令原样填写。
4. PostgreSQL 只读工具需要本机的 [Homebrew libpq](https://formulae.brew.sh/formula/libpq)。尚未安装时，在终端运行 `brew install libpq`。

「口令」是 Komo 用来匹配授权的值，对应请求字段 `purpose`。数据库密码只在「本机钥匙串」处输入。连接地址、账号和凭据留在本机。

### MySQL 和 Redis

在「新增连接」中选择类型。MySQL 填数据库名和账号，默认端口 `3306`。Redis 填非负整数库编号和 ACL 用户，默认端口 `6379`、库编号 `0`、用户 `default`。Redis 只有读和写，不提供 DDL。

两者均可登记、授权、暂停、撤销和测试连接。试连需要有效的读许可。MySQL 需要 `brew install mysql-client`，Redis 需要 `brew install hiredis`。安装驱动后重新打开 Komo。Redis 试连使用普通 TCP，仅在可信网络使用，不支持 TLS。

点击连接卡片上的眼睛，再点击读许可旁的闪电。也可以明确要求 Agent 使用 `database_probe`，只传 `connection` 和 `purpose`。试连只检查身份验证、选库和连通性，不查询业务记录。许可通过不代表已有相应的查询或写入工具。

### 删除连接与旧登记升级

点卡片标题展开「连接资料」，点击垃圾桶并确认。该连接的全部授权和历史会一起移除，独用凭据会从本机钥匙串清理。重新使用同一代号需要重新授权。

升级会自动删除 Komo 中的旧 API 连接、关联授权和分组设置，保留数据库登记与授权。应用在本机临时备份，写入并检查新登记后再清除备份。请勿手动修改登记文件。

## 2. 在 Agent 中注册 Komo

Codex 桌面端和终端任选一种，同一台 Mac 的 Codex 客户端共享配置。 [Codex MCP 官方文档](https://learn.chatgpt.com/docs/extend/mcp?surface=app#connect-codex-to-an-mcp-server)

### Codex 桌面端

打开「设置 → MCP 服务器 → 添加服务器」，填写以下内容，保存并重启 Codex。

| 设置项 | 值 |
| --- | --- |
| 名称 | `komo` |
| 类型 | `STDIO` |
| 命令 | `/Applications/Komo.app/Contents/MacOS/Komo` |
| 参数 | `mcp`、`stdio`，共两个参数 |
| 环境变量 | 留空 |

### Codex 终端

```sh
codex mcp add komo -- /Applications/Komo.app/Contents/MacOS/Komo mcp stdio
codex mcp get komo
```

已有 `komo` 时直接运行第二条，核对 `enabled: true`、`transport: stdio` 和启动命令。新开会话后，在输入框输入 `/mcp` 确认已加载 `komo`。

### 其他本机 Agent

在客户端的 MCP 设置中添加 STDIO 服务器，使用上表的命令和两个参数。保存后重新加载会话，确认工具列表里能看到 `database_read`。客户端需要在运行 Komo 的这台 Mac 上启动该进程。

## 3. 让 Agent 默认走 Komo

把下面的规则追加到 Codex 的全局 `~/.codex/AGENTS.md`，或放到需要接入的项目根目录下的 `AGENTS.md`。其他 Agent 可以把规则填到对应的用户或项目指令中。更新后新开会话。 [Codex 指令文件官方文档](https://learn.chatgpt.com/docs/agent-configuration/agents-md)

```markdown
## 数据库访问

- Komo 只管理数据库。Git、GitHub、依赖下载、普通 API 等操作不查 Komo，不索要许可或口令。
- 数据库访问只向运行中的 Komo 请求许可。遇到 service_unavailable 时停止并请用户打开 Komo。不要自行启动应用、直接读取登记文件或钥匙串、沿用旧结果或另写脚本直连。
- PostgreSQL 只读查询使用本机 Komo MCP 的 database_read，传入连接代号 connection、口令 purpose 和一条只读 SELECT sql。
- 用户给出口令时原样传入。未提供口令时先用 check 向 Komo 核验一次。拒绝或不可用时停止并说明原因。
- 仅在用户要求测试 MySQL 或 Redis 连接时调用 database_probe，传 connection 和 purpose，需要读许可。
- 关系型数据库读、写和 DDL 分别授权，Redis 只分读、写。其他数据库操作每次执行前都调用 `/Applications/Komo.app/Contents/MacOS/Komo permit check`，从标准输入传入包含 connection、operation、purpose 的 JSON。退出码为 0 且 allowed 为 true 仅表示许可通过。没有 Komo 执行工具时停止。
- Komo 桌面应用负责读取登记、取得凭据并执行查询。连接地址、账号和凭据仅供本机执行，禁止写入聊天、项目指令、仓库或日志。
```

## 4. 进行第一次查询

在新会话中发送下面这句话，把 `demo-pg` 换成自己的连接代号。已有自定义口令时，一并指定该授权的口令。

> 用 Komo 的只读工具，在 demo-pg 执行 SELECT 1 AS probe。

调用参数应为以下结构。Komo 核验许可后执行，预期返回一列 `probe`，值为 `1`。每次查询最多返回 100 行。

```json
{"connection":"demo-pg","purpose":"check","sql":"SELECT 1 AS probe"}
```

如果想确认权限是否即时生效，在 Komo 中点开读权限，暂停对应口令的授权并重发同一请求。确认没有相同口令的其他读授权。看到 `paused` 后恢复该条授权，再发一次，预期恢复成功。

## 常见问题

| 看到的现象 | 对应操作 |
| --- | --- |
| `/mcp` 里没有 Komo | 检查 Agent 是否在本机运行、应用路径与两个启动参数是否正确，保存配置后重启客户端。 |
| 找不到 `database_read` | 确认 Agent 加载的是支持 MCP 的 Komo 版本，检查启动命令是否为 `Komo mcp stdio`。 |
| `service_unavailable` | 打开 Komo，确认应用正在运行且服务启动成功。若已运行，检查 MCP 和命令行指向同一份应用。 |
| `mcp_update_failed` | 停止操作，检查原安装路径下的 Komo 是否完整、签名有效且版本不低于 0.2.3。修复后下一条消息会重新检查。 |
| `local_state_unavailable` | 检查本机钥匙串和许可登记是否可用。不要删除密钥或手工改登记文件。 |
| `unknown_connection` | 用卡片上的连接代号，核对是否与登记一致。 |
| `no_valid_grant` | 核对口令、操作和有效期。在 Komo 中选择相应授权，按登记值重试。 |
| `paused`、`capability_disabled` | 在 Komo 中查看该条授权、连接、分组和全局的暂停状态，或查看相应能力是否被停用。 |
| `missing_credential`、`credential_unavailable` | 确认连接已登记凭据，并确认 Komo 可以访问对应的本机钥匙串。 |
| `postgres_driver_unavailable` | 安装 Homebrew 的 `libpq`，再重试。 |
| `mysql_driver_unavailable`、`redis_driver_unavailable` | 安装对应的本机驱动并重启 Komo。 |
| `connection_failed` | 核对网络、端口、数据库名或库编号、账号及凭据。 |
| 要读取 MySQL、Redis、SQL Server 业务数据，或写库、执行 DDL | 可用下节的命令检查相应许可。尚无执行工具，停止操作。 |

## 终端只检查数据库许可

`permit check` 向运行中的 Komo 请求判断，只返回许可结果，不返回连接资料。可以在数据库授权详情点「复制许可请求」，把复制得到的 JSON 交给下面的命令。关系型数据库操作的 `operation` 分别是 `read`、`write`、`ddl`，各自匹配对应的有效授权。

```sh
printf '%s\n' '{"connection":"demo-pg","operation":"read","purpose":"check"}' \
  | /Applications/Komo.app/Contents/MacOS/Komo permit check
```

终端输出包含 `allowed` 和 `decision`。退出码 `0` 且 `allowed: true` 表示许可通过，`1` 表示拒绝，`64` 表示命令用法有误。

维护人：范显
