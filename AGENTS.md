# Komo 项目约定

- 本项目以 `main` 为日常开发与交付分支。用户已明确要求 Komo 自动推送，此授权仅适用于本仓库，后续任务无需逐次确认。
- 每次改动完成并验证后，在 `main` 用中文提交，自动推送到 `origin/main`，再核对远程分支与本地提交一致。若用户当次明确要求暂不推送，则按当次要求执行。
- 临时分支的改动须先验证并合入 `main`，再按上述规则提交和推送；操作前仍须核实实际 Git 状态。
- 提交前核实实际分支、工作区状态、`git diff --stat`、`git diff --check` 和关键文件差异。
- 文档署名统一为「范显」。
- 配置保存在用户的 Application Support，不提交本机路径、令牌或运行日志。

## 指令文件

- 本仓库只维护 `AGENTS.md`；开始项目任务先阅读本文件。原 `CLAUDE.md` 只有指向本文件的说明，迁移后删除。

## 数据库许可协作

- SQL Server 只读查询使用现有 `database_read`，按登记类型路由。仅按用户要求读取已获许可的范围，参数通过 parameters 绑定，检查 truncated 并按稳定唯一键续页。各页独立读取，失败或取消时停止。禁止 SQL Server 写入、DDL、存储过程或绕过桌面端直连。

- 本机免密 Redis 是以下许可规则的例外。只限确定在本机运行、仅用默认用户且不需要认证的 Redis（localhost、127.0.0.1、::1），不含代理、端口转发、隧道和远端集群。Agent 可按用户要求直接访问，无需 Komo 登记、口令、试连许可或启动确认。直连时使用明确的回环地址，不携带或继承认证信息（包括 REDISCLI_AUTH），不跟随重定向。要求认证、目标不明或发生重定向时停止。禁止从项目配置或历史清单提取连接信息用于直连。
- 程序仅使用上述免密 Redis 时，按普通本机程序启动，无需 Komo 确认，不读取或注入密码。需要由 Komo 核对项目配置时，使用 program_check。免密源声明 kind=redis、config 和目标字段名，省略 passwordEnv、connection 和该源的 purpose。返回 launchLocally=true 表示 Komo 未启动程序，仅在用户要求启动时按原方式启动一次。混合项目仍须声明全部数据源并走 program_run，其他数据源逐一核验、逐次确认，仅为受管数据源注入密码。禁止在拒绝后改报免密。
- 仅运行中的 Komo 桌面端可以核验登记和读取钥匙串。MCP 与命令行只转发请求。Agent 直接访问默认口令 `check`，PostgreSQL 只读用 `database_read`，用户明确要求的 MySQL 或受管 Redis 试连用 `database_probe`。许可通过不授权另行直连。服务不可用、拒绝或结果不明时停止。
- 仅在用户明确要求修改 PostgreSQL 时，数据写入用 Komo MCP 的 `database_write`（写许可），表和索引等结构变更用 `database_ddl`（DDL 许可）。每次传 `connection`、`purpose`（默认 `check`）和单条 `sql`，由桌面端核验并在独立事务内执行。UPDATE、DELETE 必须限定 WHERE，能确定影响行数时给写入传 `expectedRows`。仅 `committed: true` 表示已提交。遇到 `commit_unknown`、中断或超时不得自动重试，先按读许可核对结果。工具缺失、拒绝或语法不支持时停止，禁止用其他工具、脚本或程序运行许可绕过。
- Agent 通过程序访问时，启动需要受管数据库的项目程序使用独立的 `program` 许可，默认口令 `program`。按[接入说明](docs/AGENT_SETUP.md#启动项目程序)使用 `program_check` 核验或 `program_run` 启动。仅传项目配置路径和目标键名，全部数据源匹配后每次由用户在本机确认。禁止自动确认、借启动执行直接查库或输出环境。密码仅注入目标子进程，不进入 MCP 返回值、命令行参数、日志或仓库。
- 使用合成登记、模拟凭据和临时项目测试。保留原有 MCP 工具及其调用方式，新增工具时同步核对升级测试和接入说明。
