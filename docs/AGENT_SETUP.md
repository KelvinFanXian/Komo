# 配置本机 Agent

这份指南以 Codex 为例。Komo 区分两种授权方式。直接授权时，Komo 核验操作并执行支持的查询、写入、结构变更或试连。程序授权时，Komo 首次启动时请求确认，每次启动重新核验许可，程序使用数据库账号的实际权限。支持本机 STDIO MCP 的其他客户端可以使用同一启动命令。

项目启动见[项目自管 Redis](#项目自管-redis)。Agent 直接访问仅对[本机免密 Redis](#本机免密-redis)免除许可。

**许可服务随 Komo 桌面应用启动。** 用完主窗口可以关闭它，让 Komo 留在菜单栏。按 ⌘Q 退出后，即使 Agent 仍能列出 MCP 工具，也无法获得许可或执行查询。命令行和 MCP 都不会自动启动 Komo。

从 0.2.2 或更早版本首次升级时，打开新版 Komo，再重新加载一次已有会话的 Komo MCP。此后在同一路径升级，桌面服务就绪后，MCP 会在下一条消息到达时自动切换，无需重启 ChatGPT。升级中断的请求不会自动重放。保留本机钥匙串中的登记密钥，旧版程序无法读取新格式。

**只在访问数据库时使用 Komo。** 查看 Git 远程分支、推送 GitHub、下载依赖、调用普通 API 都不需要 Komo 许可。Git 推送仍遵循用户指令和仓库规则。通过工具或脚本代为执行数据库操作时仍须核验许可。

## 授权机制与术语

| 术语 | 含义 |
| --- | --- |
| 连接 | 在 Komo 登记一次。Agent 用代号指明目标，凭据保存在本机钥匙串。 |
| 直接授权 | 盾牌入口。Komo 按读、写、DDL 分别核验许可，执行支持的单次操作。默认口令 `check`。 |
| 程序授权 | 矩形播放入口。固定程序复用已登记的连接，每次启动核验全部关系型数据源。默认口令 `program`。 |
| 许可 | 授权产生的记录。读、写、DDL、程序运行四种许可互不替代。 |
| 口令 | 匹配许可的用途标识，与数据库密码分开。 |
| 预检 | `program_check` 核对目标、许可和凭据登记，不取密码、不试连、不启动。 |
| 启动确认 | 首次信任项目目录。范围内的脚本共享一次确认，每次启动仍核验全部程序授权。 |

### 程序授权流程

```mermaid
flowchart TD
    R{"项目使用关系型数据库？"} -->|仅 Redis| L["项目自管，按用户要求本地启动"]
    R -->|是，排除 Redis| P["程序预检 · 不启动，不弹窗"]
    P -->|通过且用户要求启动| A["每次启动均由 Komo 核验关系型数据源"]
    A --> B{"许可有效？"}
    B -->|否| X["不启动"]
    B -->|是| C{"已确认此目录和授权范围？"}
    C -->|否| D["用户首次确认项目目录"]
    D -->|取消或超时| X
    C -->|是，免弹窗| E["取凭据前、启动前再次核验"]
    D -->|允许| E
    E -->|未通过| X
    E -->|通过| F["注入连接资料，启动程序"]
    classDef check fill:#eef2ff,stroke:#7665b2,color:#272455
    classDef ok fill:#e3f7f0,stroke:#279879,color:#095a48
    classDef stop fill:#fff1ef,stroke:#d66357,color:#992c26
    classDef ask fill:#fff6df,stroke:#db9a36,color:#764800
    class R,P,A,B,C,E check
    class F,L ok
    class D ask
    class X stop
```

从 0.5.7 起，Python、Node 和 Ruby 直接启动脚本时，首次确认整个项目目录，默认在授权期内跨会话和重启有效。目录及子目录内切换、新建、修改脚本或换批次不再弹窗。旧的单文件确认不会自动扩大到目录。

从 0.5.10 起，Java 使用项目内的 `java -jar` 入口。相同 JDK、相对 JAR 路径、启动参数和授权范围下，重新构建后复用首次确认。切换模块、改名、改 profile 或换工作区需重新确认。连接详情可查看 JAR、运行时和确认时间，并单独取消该入口的信任。其他启动方式保留固定命令确认。

**只信任你能控制的目录**。能改写其中代码的人也能影响后续运行。Komo 检查入口和参数，不隔离程序运行时行为。只读任务请使用只读数据库账号。更换目录、运行时、数据源、声明的读写范围或程序授权后重新确认。

在「连接许可」中点连接卡片的「程序授权」，每条许可下会按目录列出已记住的项目。可复制完整路径，查看确认方式、首次确认和最近使用时间。最近使用指 Komo 成功创建进程，不代表业务操作已完成。仅本次运行不会新增信任记录。

从 0.5.7 升级时保留原确认指纹。旧记录在下一次匹配并成功启动后自动补上项目详情，不用重新确认。首次确认时间显示「旧版未记录」。仅限原会话的确认仍在会话结束时失效。

「取消信任」只移除所选目录或 Java 入口的确认，同一启动涉及的其他数据源同步移除相同指纹。其他项目和连接许可不受影响。若需清除该连接的全部确认（包括未识别的旧指纹），使用「重置全部启动确认」。暂停、收回、过期或凭据不可用都会阻止后续启动，不会结束已启动进程。Komo 未运行时无法启动受管程序。

## 让 Agent 帮你接入

Komo 安装到「应用程序」后，可以把这句话交给要接入的本机 Agent。

> 我本机装了 Komo。请读取 `/Applications/Komo.app/Contents/Resources/AGENT_SETUP.md`，按这份指南检查并配置本机 MCP 和项目的 Agent 规则。已有配置就验证。如果需要我在 Komo 登记连接或授权，请告诉我在哪操作。

Agent 可以先检查是否已注册 `komo`，接着按客户端的配置方式完成注册并合并项目规则。数据库资料和凭据由用户在 Komo 窗口登记。MCP 加载后，Komo 会在握手时向客户端提供许可和口令规则。注册是让客户端收到这些规则的入口。

## 1. 在 Komo 登记连接和授权

两种方式共用连接登记，可以分别授权。只需要[启动项目程序](#启动项目程序)时，完成前两步后直接进入程序授权，无需另开读写许可。

### 直接授权

1. 将 Komo 安装到「应用程序」目录并打开。选择「连接许可 → 新增连接 → PostgreSQL」。已有连接可以直接打开相应卡片。
2. 填写「连接代号」「访问地址」「数据库」「账号」，在「本机钥匙串 → 新凭据」填写数据库凭据并保存。下面用 `demo-pg` 作为示例代号，请使用自己的测试库代号。
3. 在该连接的卡片上点盾牌图标「直接授权」，将许可类型设为「数据库读」，口令填 `check`，设置有效期并点「保存授权」。用已有授权时，按登记的口令原样填写。
4. PostgreSQL 工具需要本机的 [Homebrew libpq](https://formulae.brew.sh/formula/libpq)。尚未安装时，在终端运行 `brew install libpq`。

「口令」是 Komo 用来匹配授权的值，对应请求字段 `purpose`。数据库密码只在「本机钥匙串」处输入。连接地址、账号和凭据留在本机。

### SQL Server 只读查询

从 0.5.0 起，在「连接许可」登记 SQL Server，选择数据库读并给专用的只读登录名授权。默认验证系统信任链和证书主机名，使用固定 TCP 端口，默认 1433。驱动和运行时随应用提供。目标为 SQL Server 2016 及以上版本，数据库兼容级别至少 130，权限检查使用 `OPENJSON`。不会修改数据库设置。首次升级后若工具参数仍是旧版，重新加载 MCP 工具列表。

`database_read` 仍接受原来的三个字段。以下示例使用可选参数，命令行入口 `Komo database read` 从标准输入接收同一 JSON，只转发给桌面应用。

```json
{
  "connection": "demo-sqlserver",
  "purpose": "check",
  "sql": "SELECT [id], [code] FROM [dbo].[items] WHERE [id] > @after ORDER BY [id]",
  "parameters": [{"name":"after","type":"bigint","value":"10000"}]
}
```

- SQL 最多 16 KiB。最多绑定 64 个参数，名称省略 `@`，值为文本或 JSON null。类型可用 bigint、int、decimal、bit（0 或 1）、nvarchar（最多 4000 个 UTF-16 单元）、date、datetime2、datetimeoffset。日期用 ISO 8601，日期时间用 T 分隔，偏移写作 +08:00。参数须与 SQL 一一对应。PostgreSQL 沿用原调用。
- 使用实际大小写的 `dbo.表名` 和显式字段。结构查询可用 `INFORMATION_SCHEMA` 下的 TABLES、COLUMNS、TABLE_CONSTRAINTS、KEY_COLUMN_USAGE 和 REFERENTIAL_CONSTRAINTS。主键和唯一约束按约束目录、架构、名称关联键列，按 ORDINAL_POSITION 排序。独立唯一索引不在约束视图内。
- 支持 TOP、筛选、排序、INNER/LEFT JOIN、子查询、非递归 CTE、UNION ALL、GROUP BY、HAVING、COUNT_BIG、SUM、ROW_NUMBER、CASE、CAST/CONVERT 等常用表达式。拒绝多语句、注释、通配投影、存储过程、写入、锁提示、跨库、外部表、用户视图、同义词、计算列及自定义函数。凭据、联系方式等字段名在条件、表达式和排序中也受限。名称过滤不能识别业务自定义的隐含敏感字段，须在库端只授予所需表和列的 SELECT。
- 每次连接使用 TLS 并验证证书、目标库和登录身份。拒绝检测到可修改数据或执行用户模块的账号。每页独立检查许可，发起连接和执行查询前、返回结果前复核。连接和单条命令各限 5 秒，锁等待 2 秒，组件总时限 18 秒。MCP 可发送 `notifications/cancelled` 取消读取。超时、取消或断连后停止，保留上一页边界。
- 每页最多 100 行、128 列，按完整行计算约 32 KiB JSON 预算。单元格上限 4096 个 UTF-16 单元，二进制最多 2048 字节并按十六进制返回。值为文本或 null，保留空串、空格、长整数和小数精度，时间保留原小数位和偏移。返回 columns、columnTypes、rows、returnedRows、truncated、truncationReason、requestId、readAt 和 consistency。
- 优先省略 TOP，由 Komo 多探一行。truncated 为 true 时，按最后一条完整行的唯一键续查，原因可为 rows、bytes 或 cell。单行无法容纳时返回 row_too_large 或 cell_too_large，缩小字段范围。自行指定 TOP 时，即使未截断也要继续翻页至空集。复合键可用 `WHERE dt > @time OR (dt = @time AND id > @id) ORDER BY dt,id`，结束后核对同范围总数、唯一键和缺失项。
- 每次请求使用 READ COMMITTED。不同请求不共享快照，读写并发时不能保证跨页、跨表一致。正式切换应使用停写窗口或另行验证的快照。不要以 NOLOCK 绕过锁等待。

### SQL Server 证书核对

默认保持系统验证。0.5.3 起，可以直接在桌面端获取内网 SQL Server 出示的服务器证书，无需先准备证书文件。

1. 打开「连接许可」→ 对应 SQL Server 连接 →「编辑连接和凭据」→「SQL Server · TLS」→「从服务器获取」。
2. 查看目标、证书主题、有效期和 SHA-256 指纹。在可信网络确认目标无误后点「信任并保存」。新连接或还有其他编辑时，点「使用此证书」后再保存草稿。取消不会更改原有信任。
3. 保存后在对应连接上查看「服务器证书已保存并回读确认」，并检查「连接资料」的「只读 TLS」为「仅信任指定证书」。若看到「TLS 设置尚未保存」，请在编辑页点「保存」。显示「系统验证」表示当前连接没有固定证书，先核对连接代号及保存结果。
4. 后续按原读许可查询。换证时会停止读取，重新获取可对照新旧指纹。已匹配则显示一致。选择「更多」→「恢复系统验证」后保存即可移除固定证书。

**首次信任的边界**　取得证书只能说明对方出示了这张证书。首次连接若被冒充，直接信任可能固定错误的证书。目标或换证原因存疑时先取消，通过独立可信渠道核对指纹。已知证书也可从「更多」→「从文件导入…」选择单张 DER 或 PEM 服务器公钥证书，扩展名 .cer、.crt、.der 或 .pem。不要使用私钥、PFX、证书链或 CA 根证书。

获取操作由用户在桌面端发起，组件只接收主机和端口，使用 TDS 7.x 预登录协商 TLS，取得证书后中止握手。不会发送账号、密码或 SQL，不测试登录，不自动重试。只支持直接 TCP 端点。超时、不支持加密、证书过期或尚未生效均停止。

固定后仍强制加密，驱动以证书精确匹配替代系统链和主机名校验，Komo 另查有效期。仅作用于当前连接的 Komo 只读查询，副本随登记加密保存。仅调整证书保留原有凭据和授权，更改目标会清除固定证书并使原授权失效。

Agent 收到证书错误应停止并引导用户使用「从服务器获取」。不要代为获取或确认，不索取证书、指纹、密码或私钥。用户明确要求后才按原读许可复查。

### PostgreSQL 写入与 DDL

在盾牌菜单按需授予写或 DDL。已有同类授权继续有效，无须重复登记。Agent 按用户要求生成业务 SQL，Komo 在本机检查语句、核对许可、读取凭据并执行。读、写、DDL 和程序运行分别授权。

| 工具 | 支持范围 |
| --- | --- |
| `database_write` | `INSERT ... VALUES` 支持多行；`ON CONFLICT DO UPDATE SET` 支持 `EXCLUDED.列名` 赋值，以及由 `AND` 连接的 `目标表.列名 = EXCLUDED.列名` 条件。`UPDATE` 和 `DELETE` 必须带 `WHERE`。支持常量赋值、简单比较、`IN`、`IS NULL` 等条件。 |
| `database_ddl` | 常见的建表、改表、删表、创建或删除索引、表／列／索引注释，以及 `ALTER SEQUENCE 名称 RESTART WITH 正整数`。 |

以下是两个独立的工具参数示例。写入前先明确修改范围，能预知影响行数时传入 `expectedRows`，不符即回滚。

`database_write`

```json
{"connection":"demo-pg","purpose":"check","sql":"UPDATE items SET active = true WHERE id = 1","expectedRows":1}
```

`database_ddl`

```json
{"connection":"demo-pg","purpose":"check","sql":"CREATE INDEX items_label_idx ON items (label)"}
```

批量同步时可在一条语句中写多组 `VALUES`，并给冲突更新添加字段一致性保护。例如：

```sql
INSERT INTO items (id, code, label) VALUES (1, 'A', '新名称')
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label
WHERE items.code = EXCLUDED.code
```

序列调整使用单独的 DDL 调用，例如 `ALTER SEQUENCE public.items_id_seq RESTART WITH 1001`。Komo 检查目标值为正整数，不自动判断是否只向上调整；调用前应先核对当前序列状态和表中最大 ID，避免回退发号。

- 每次调用限单条 SQL，UTF-8 最多 96 KiB，整条 MCP 消息最多 128 KiB。语句超时 5 秒，锁等待上限 2 秒。分批调用各自提交，后续失败不会撤回先前已提交的批次。
- 采用限定语法。不接收文件、多语句、SQL 注释、子查询、`WITH`、`INSERT ... SELECT`、`RETURNING`、`DO`、存储过程、事务命令、`TRUNCATE` 或 `CASCADE`。需要复合操作时先评估事务边界，不要自动拆分。
- Komo 执行前和提交前复核目标与许可。只有 `committed: true` 表示提交成功。写入回执的 `affectedRows` 是数据库报告的直接影响行数，不含触发器等间接变更。按需使用独立读许可对账。
- `commit_unknown` 仍表示提交结果无法确定；不要重试，先通过独立读许可回读核对。连接许可页面的「诊断日志」可查看时间、操作、结果代码、耗时和固定语法分类。日志不记录 SQL、连接代号、口令、地址、账号、凭据或查询结果，最多保留 300 条；它不能充当提交回执。
- 使用最小权限数据库账号。Komo 无法推断已有触发器、规则或默认值的所有副作用。事务回滚也不保证撤回序列递增和数据库外的副作用。回执不返回业务行、SQL、数据库原始错误或凭据。

### 本机免密 Redis

确认 Redis 在本机运行、使用默认用户且无须认证时，Agent 可直接访问。仅适用于 localhost、127.0.0.1 和 ::1。代理、隧道、端口转发、远端集群和需要密码的 Redis 不适用。Komo 不会通过探测推断服务是否免密或是否存在转发。

### 项目自管 Redis

从 0.5.9 起，所有 Redis 均由项目管理，包括远端、需要认证和已在 Komo 登记的实例。Komo 不为程序核验 Redis，不读取其目标或密码，也不注入 Redis 连接变量。旧的 Redis 程序授权仅供查看历史。此前依赖 Komo 注入 Redis 变量的程序，启动前须确认项目已自行提供这些配置。不要要求用户把密码交给 Agent。

| 项目依赖 | 启动方式 |
| --- | --- |
| 仅 Redis | 无需程序预检或确认。用户要求启动时，按项目原方式启动一次。 |
| Redis 和关系型数据库 | `sources` 只列全部关系型数据源，`access` 与其顺序一致。预检和启动逐一核验这些源。Redis 变化不改变确认范围。 |
| Agent 直接试连或访问 Redis | 仍按直接授权规则办理，只有上面的本机免密例外。禁止借项目程序绕过拒绝。 |

旧客户端仍传 Redis 时，返回的 `ignoredRedisCount` 表示忽略数量，分项错误中的 `sourceIndex` 保留原下标。仅含 Redis 时，`launchLocally: true` 表示 Komo **没有启动程序**。仅预检时禁止启动。已有纯关系型项目继续沿用原确认。旧版确认范围包含 Redis 时，首次按新范围启动可能需要确认一次。

### MySQL 和受管 Redis

在「新增连接」中选择类型。MySQL 填数据库名和账号，默认端口 `3306`。Redis 填非负整数库编号和 ACL 用户，默认端口 `6379`、库编号 `0`、用户 `default`。Redis 仅提供读、写直接授权。MySQL 的程序授权需单独设置。

两者均可登记、授权、暂停、撤销和测试连接。试连需要有效的读许可。MySQL 需要 `brew install mysql-client`，Redis 需要 `brew install hiredis`。安装驱动后重新打开 Komo。Redis 试连使用普通 TCP，仅在可信网络使用，不支持 TLS。

点击连接卡片上的眼睛，再点击读许可旁的闪电。也可以明确要求 Agent 使用 `database_probe`，只传 `connection` 和 `purpose`。试连只检查身份验证、选库和连通性，不查询业务记录。许可通过不代表已有相应的查询或写入工具。

### 删除连接与旧登记升级

点卡片标题展开「连接资料」，点击垃圾桶并确认。该连接的全部授权和历史会一起移除，独用凭据会从本机钥匙串清理。重新使用同一代号需要重新授权。

升级会自动删除 Komo 中的旧 API 连接、关联授权和分组设置，保留数据库登记与授权。应用在本机临时备份，写入并检查新登记后再清除备份。请勿手动修改登记文件。

### 数据任务怎么选执行方式

对复杂任务，首次查写前先读工作区的 AGENTS.md、README 和已有脚本入口。对跨库全量对账、批量迁移等任务，先说明选用哪个固定项目、核对范围和产物，或为什么没有适用项目。口令只用于核验。比如核对一张大表的总行数，优先让数据库聚合，无需把所有明细搬到本机。

| 现场情况 | Agent 的下一步 |
| --- | --- |
| 普通查询、试连或受支持的单条变更 | 直接使用对应的数据库 MCP 工具，按操作分别核验许可 |
| 脚本更合适，且已有适用的固定脚本项目 | 核实入口、范围和密码注入方式，声明全部关系型数据源，先调用 `program_check` |
| 无适用项目，包括依赖旧凭据、环境不符或无法确认全部目标 | 保守使用已有 MCP 能力，例如聚合、稳定键分页。禁止临时编写脚本或自行改造项目 |
| MCP 无法满足必要条件 | 先停止，说明具体缺口并提示升级 Komo。例如要求跨页同一快照时，独立分页不能保证一致性 |
| 许可拒绝、暂停、取消、超时或结果不明 | 停止并按原路径核实问题，不切换入口、不试其他口令、不自动重放 |

**预检失败怎么提示。** 从 0.5.1 起，能逐项核验的失败会保留第一项失败的 `decision`，同时返回 `sources`。每项的 `sourceIndex` 是原请求从 0 开始的序号，`status` 是状态，`nextAction` 是处理建议。按原请求中的已知代号或业务角色向用户说明，不猜测登记信息。全局请求格式错误或桌面服务不可用时，按顶层错误处理。

从 0.5.5 起，预检分项失败时，顶层 `grantReviewIndexes` 只列需要核对程序授权的源，`otherBlockingIndexes` 列出其他阻塞源。两者均从 0 开始，按原请求映射。同一连接不重复要求授权。例如第一个源暂停、第二个源缺许可，需要分别处理。缺目标配置、项目不支持变量、预检尚未进行都不能推断为缺许可。

- `ready` 和 `project_redis` 无需补许可。任一关系型数据源未通过，整个程序均不能启动。
- 仅对 `no_valid_grant` 提示核对口令和有效期，缺少时创建「程序授权」。暂停、停用、缺凭据、目标不匹配或有歧义时，分别按[常见问题](#常见问题)处理。
- 一次说明所有需处理的源。用户确认已配置后再按原请求复检。仅预检不启动。程序已启动还需核实业务结果，例如对账报告是否完整、是否覆盖预期范围。

例如固定的「库存核对」项目需要两个数据源，只有目标端缺程序授权，可以这样提示用户。

> 本次用「库存核对」项目比对两端库存，只读数据。请在 Komo 的「连接许可」中找到目标端连接，核对程序授权口令和有效期。如果还没有「程序授权」，请点矩形播放图标，选择「程序授权」并保存。程序拥有账号的实际权限，建议使用只读账号。你确认配置后，我会重新预检。启动前还需你在 Komo 确认。

### 固定脚本复用已登记的连接

Komo 0.5.5 起，先看程序实际支持哪种输入。已确认源端和目标端的代号、类型且脚本支持以下五项变量时，优先复用登记。无需复制地址、库名或账号，也不需要额外的授权类型。绿色「程序授权」标识表示已有程序授权记录，本次是否匹配由预检判定。旧会话若仍把 `config` 列为必填，先刷新 MCP 工具列表。

以下为虚构的双源 `program_check` 请求，不能直接用作真实目标。只用已有项目的工作目录和已确认的代号。目标不明时只询问需要使用的代号。

```json
{
  "directory": "/example/audit",
  "sources": [
    {"kind": "sqlServer", "connection": "source-example", "envPrefix": "KOMO_SOURCE"},
    {"kind": "postgresql", "connection": "target-example", "envPrefix": "KOMO_TARGET"}
  ]
}
```

- 普通变量模式同一源仅允许 `kind`、`connection`、`envPrefix` 和可选 `purpose`。前缀满足 `KOMO_[A-Z][A-Z0-9_]{0,47}`，各源不得重名。
- 以第一项为例，程序从 `KOMO_SOURCE_HOST`、`KOMO_SOURCE_PORT`、`KOMO_SOURCE_DATABASE`、`KOMO_SOURCE_USER`、`KOMO_SOURCE_PASSWORD` 读取目标和密码。端口为数字文本。不得在变量缺失时回退到文件或其他目标。程序自行处理驱动、TLS 与身份核验，Komo 的直接查询证书设置不自动传给程序。
- 预检不取密码、不启动。通过后仅在用户要求启动时保留原请求并增加 `command`。Komo 展示程序、目标、变量名，首次确认，每次复核后才注入。不要打印、落盘或向 Agent 回传变量值。收到 PID 后核实本批报告、范围、行数和失败项。
- 旧程序已有完整配置时可继续按配置模式预检。若程序只从文件取目标且尚未配置，应说明需要适配变量接口，不让用户重复录入，不替用户改项目，不伪造配置或只改预检参数。按任务评估现有 MCP 能否满足要求。请求被拒后不得改换模式。

例如两个连接都已登记，但固定项目只支持从文件读取目标，可这样反馈。

> 现有脚本只接收密码变量，仍从本地文件读取两端目标。尚未预检。建议给固定入口增加从 Komo 读取两端环境变量的支持，完成后再预检，无需重填连接或重新授权。

### Java 与 Spring Boot

0.5.10 支持 PostgreSQL 登记连接。先确认程序使用 Spring Boot 标准配置或 dynamic-datasource，已核对实际 profile、全部关系型源、写入范围、定时任务和外部调用。以下为虚构的 `program_check` 示例。

```json
{
  "directory": "/example/project",
  "sources": [
    {"kind":"postgresql","connection":"example","springBoot":{"binding":"dynamic","name":"master","primary":true}}
  ]
}
```

| 绑定 | 要求 |
| --- | --- |
| 标准单源 | `springBoot` 只传 `{"binding":"standard"}` |
| 动态源 | 每个源各传一项，名称以小写字母开头，只含小写字母和数字，最多 48 位。名称唯一，恰好一个主源 |
| 注入 | 通过子进程的 `SPRING_APPLICATION_JSON` 一次注入 URL、用户名、密码、PostgreSQL 驱动和动态主源。不得打印、转存或向无关子进程传递 |
| 限制 | 同一次启动不混用三种绑定。使用驱动默认参数，不传 `jdbcOptionsProfile`。需要指定 TLS、schema、时区或其他 JDBC 选项时停止，不能忽略原有要求 |

仅在预检通过且用户要求启动时，保留原请求，加入以下字段。使用本机实际 JDK 的绝对路径。访问范围按程序真实行为填写，账号权限仍由数据库约束。

```json
{
  "command": ["/example/jdk/bin/java", "-Dflowable.eventregistry.enabled=false", "-Dflowable.database-schema-update=false", "-jar", "server/target/server.jar", "--spring.profiles.active=local", "--server.address=127.0.0.1", "--server.port=8080"],
  "access": ["readWrite"],
  "idempotencyKey": "example.local.start.001"
}
```

```mermaid
flowchart TD
    A["预检全部关系型源"] --> B{"登记和程序授权有效？"}
    B -->|否| C["按 sourceIndex 处理，禁止改换通道"]
    B -->|是且用户要求启动| D["核实 JDK、JAR、参数和配置范围"]
    D --> E{"已确认同一入口和范围？"}
    E -->|否| F["用户选择确认方式"]
    E -->|是| G["每次重验入口和授权"]
    F -->|同意| G
    G -->|通过| H["注入环境并创建进程"]
    H --> I["查询执行状态，核对监听、健康和实际目标"]
```

- 单次启动检查项目内普通 JAR。拒绝路径逃逸、符号链接、未审核参数、命令行连接覆盖和未声明的动态源。支持单一 profile、回环地址、端口、受限 JVM 内存参数、UTF-8、上例两个 Flowable 关闭选项和项目内日志目录。不要为通过检查删除原有覆盖文件、放宽安全开关或改用其他启动方式。
- 启动检查 JAR 内 Jackson 依赖、常规 application 配置和选定 profile。默认外部配置、配置导入或无法确定的覆盖需先由项目适配。静态检查无法证明自定义 DataSource、远程配置、程序代码和驱动最终采用的目标。存在这些机制时，须先在项目端确保在初始化连接池前核验实际目标，否则停止。
- `invalid_target_config` 按 `stage`、源下标、`field` 和 `reason` 排查静态配置。仅 `no_valid_grant` 提示核对程序授权。遇到 `spring_config_unverified` 或 `undeclared_spring_source`，先核对生效配置和源清单。含占位符或加密表达式的凭据会被拒绝。
- `launch_not_confirmed` 的 `reason` 区分取消、超时和确认占用。明确指定端口时，`program_status` 的 `listener` 为 `listening` 或 `unconfirmed`。后者表示进程已创建但未确认就绪。仍须核对应用健康与实际连接身份，禁止自动重启。

### 启动项目程序

仅在用户要求运行需要受管数据库的本机项目时使用。无需数据库的构建、前端和脚本按原方式运行。不会限制编程语言，程序需能从指定的环境变量读取密码。在对应连接上点矩形播放图标「程序授权」，核对数据库和账号，设置有效期并点「保存授权」。默认口令为 `program`。原有读、写和 DDL 许可不会自动获得这项能力。点卡片上的「程序授权」可以单独暂停、恢复、调整或收回程序授权。

1. 确认要运行的项目、工作目录、实际生效的配置、全部关系型数据源及程序接受密码的变量名。不要读取、输出或复制密码。若程序会忽略注入的密码、使用其他目标或凭据，先停止并说明差异。
2. 对固定脚本数据任务先去掉 `command`、`access`、`idempotencyKey` 调用 `program_check`。预检通过且用户要求启动时，带原启动参数调用 `program_run`。预检只核对目标、许可和凭据是否已登记，不试连、不启动、不返回连接资料，也不能替代启动核验。
3. 登记模式按代号和类型使用唯一登记目标。配置模式按类型、主机、端口、数据库名、账号匹配登记。所有声明的数据源均须通过核验。首次启动由用户在桌面端核对程序、参数、目录和数据源，24 秒内手动确认。取消或超时不启动、不记住确认。相同程序和范围后续免弹窗，每次仍重新核验。
4. 确认后 Komo 重新读取目标并复核授权，从钥匙串取密码，在创建子进程前再次核验。程序只收到所选模式声明的变量和基础运行环境，不继承 Agent 终端的全部变量。Komo 不通过 shell 拼接命令，标准输入、输出与错误流均接到空设备。返回的 `pid` 仅表示进程已创建，另行核对预期端口、进程或健康状态。通信中断时先核对是否已启动，不自动重放。

### 项目目录与执行记录

- `directory` 固定为可信项目根目录，沿用同一解释器、源顺序和注入方式。脚本可用项目内相对路径，不需要维护清单。不要选主目录、共享临时目录、上级工作区或符号链接入口。Python、Node、Ruby 按脚本目录信任，Java 按项目内 JAR 入口信任。不要调整原命令绕过核验。
- 默认「仅首次确认」保存在本机加密登记。也可选「本次会话免确认」（当前 MCP 进程与桌面端都未重启）或「仅允许这一次」。程序授权与系统钥匙串提示相互独立。
- `program_run` 可传 `access`，按源顺序填写 `readOnly` 或 `readWrite`。这是给用户核对的用途声明，不能限制数据库账号权限。批次号使用字母或数字开头，后续允许字母、数字、下划线和短横线，最多 96 位。SHA256 参数要求 64 位十六进制。禁止内联代码、路径逃逸或传递敏感参数。
- 每个独立执行给一个非敏感的 `idempotencyKey`，例如 `project-a.check.001`。同键同请求只回原记录（`replayed: true`），同键不同请求返回 `idempotency_conflict`。预检和仅含 Redis 的本地启动不产生执行记录。禁止自动重发或换键重试。
- 受管启动返回 `executionId`。未收到回执时先查原键。进程退出码不能说明业务事务已提交，仍须核对本次输出和业务结果。

| 工具 | 入参 | 行为 |
| --- | --- | --- |
| `program_status` | `executionId` 或 `idempotencyKey` 二选一 | 查单次执行 |
| `program_history` | 可选 `limit`，1～100，默认 20 | 最近执行在前，不返回命令、目标、输出或凭据 |
| `program_cancel` | `executionId` | 仅按用户要求阻止待启动任务，或请求终止本次直接子进程，不回滚事务 |

状态依次可能为 `checking`、`waiting`、`running`。取消中为 `cancelling`。结束时查看 `succeeded`、`failed`、`cancelled` 和退出码。桌面端重启后未结束的记录标为 `unknown`，不按历史 PID 发信号。状态查询成功只表示查到记录，务必检查 `status`。本机执行记录只保留必要状态及去重摘要。

以下为配置模式的虚构本机请求示例。把 `directory` 和 `command` 换成实际工作目录和原来的非敏感启动参数。只传相对配置路径和字段名，不传数据库参数值。

```json
{
  "directory": "/example/project",
  "command": ["/usr/bin/java", "-jar", "build/app.jar"],
  "sources": [{
    "kind": "postgresql",
    "config": "config/application-local.yml",
    "urlKey": "spring.datasource.url",
    "accountKey": "spring.datasource.username",
    "passwordEnv": "SPRING_DATASOURCE_PASSWORD"
  }]
}
```

- `command` 第一项为可执行文件绝对路径，其余参数逐项传入。Python、Node、编译后的程序等使用同一接口。工作目录应与正常启动时一致。不可传密码、连接串、内联代码或 shell 命令。
- `sources` 含 1 至 16 个数据源。每项的 `kind` 为 `postgresql`、`sqlServer` 或 `mysql`。在配置模式下，账号使用 `accountKey`。目标可用不含凭据的 `urlKey`（包括常见 JDBC URL），或分别指定 `hostKey`、`portKey`、`resourceKey`。没有端口字段时使用该类型的默认端口。匹配多条时可用 `connection` 指定代号，仍须匹配完整目标。
- `config` 是工作目录内不超过 1 MiB 的静态 JSON、简单缩进式 YAML、等号分隔的 properties 或 .env 文件。嵌套字段用点分隔。只支持可明确读取的静态值，不合并配置层、不执行表达式或变量替换。遇到配置覆盖、动态路由或不支持的格式时，先确认可核验的实际配置，禁止猜测或复制目标另造配置。
- 每个 `passwordEnv` 要与程序实际读取的变量名一致且互不重复，以 PASSWORD、PASS、PWD 或 SECRET 结尾。确认程序会使用该变量，不回退到文件内的密码。口令 `purpose` 可在请求顶层指定，也可由单项覆盖。未提供时使用 `program`，拒绝后不得换口令重试。
- 仅当旧会话尚未加载新增工具时，可将相同 JSON 通过标准输入交给 `Komo program check` 或 `Komo program run`。使用已安装的同一应用可执行文件。命令行也需要运行中的桌面端和相同确认。已被拒绝或请求结果不明时不得换入口重试。

**只批准可信程序。** Komo 校验声明的配置，无法推断任意程序执行时是否另读配置或改变目标。程序及其子进程能读取注入的密码，并拥有数据库账号本身的权限。若只允许读，请使用由数据库强制只读的专用账号并只给该账号授予程序运行许可。Komo 的读、写、DDL 开关不会约束已取得密码的进程。请使用最小权限账号，禁止打印环境、转存密码、借程序入口运行临时查库脚本或数据库客户端。暂停、收回、过期会阻止后续启动，不会断开已有连接或撤回已交付的密码。需要立即终止时另行停止程序并按需轮换凭据。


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

在客户端的 MCP 设置中添加 STDIO 服务器，使用上表的命令和两个参数。保存后重新加载会话，确认工具列表里能看到 `database_read`、`database_write`、`database_ddl`、`database_probe`、`program_check`、`program_run`、`program_status`、`program_history` 和 `program_cancel`。客户端需要在运行 Komo 的这台 Mac 上启动该进程。

## 3. 让 Agent 默认走 Komo

把下面的规则追加到 Codex 的全局 `~/.codex/AGENTS.md`，或放到需要接入的项目根目录下的 `AGENTS.md`。其他 Agent 可以把规则填到对应的用户或项目指令中。更新后新开会话。 [Codex 指令文件官方文档](https://learn.chatgpt.com/docs/agent-configuration/agents-md)

```markdown
## 数据库访问

- 数据库任务先选执行方式。普通查询、聚合和单次操作使用 Komo 数据库 MCP。跨库全量对账、批量迁移等更适合脚本时，首次查写前先查工作区 AGENTS.md、README 和固定入口，核实实际环境、读写范围、全部生效数据源、变量注入和结果核对方式，说明选择理由。没有适用固定脚本项目时保守使用现有 MCP，能力不足就停止、说明缺口并提示升级 Komo。禁止临时写脚本、擅自改造项目或按口令选路径。
- Java 项目使用可信根目录、实际 JDK 和项目内固定 JAR 入口。Komo 0.5.10 起，确认标准 Spring Boot 项目支持时，用 kind=postgresql、connection、springBoot 预检全部关系型源。标准单源 binding=standard。动态源 binding=dynamic，name 用实际小写字母数字名称，恰好一个 primary=true。不传 envPrefix、文件、凭据或 Redis。核对 profile、外部配置、连接池覆盖、写入及任务开关，不确定就停止。仅用户要求启动时用 program_run。复用同一入口，重新构建无需逐次授权。收到 PID 后查 program_status 并独立验证就绪。
- 固定脚本项目先用 program_check 预检全部关系型数据源，不传 command。Komo 0.5.5 起，已明确目标且项目支持登记模式时，优先用 kind、connection 和 envPrefix（如 KOMO_SOURCE，程序须读取 _HOST、_PORT、_DATABASE、_USER、_PASSWORD 五项）复用登记，不索取或重复填写连接资料。配置模式仍核对完整目标。项目未适配应指出具体缺口，不能当成缺许可。按 sourceIndex（从 0 开始）一次说明全部阻塞项。仅对 no_valid_grant 说明程序、原因、已知代号或源角色、读写范围和账号实际权限风险，请用户在 Komo 核对程序授权口令及期限，确实缺少才创建「程序授权」。其他问题按原因停止。用户确认处理后按原请求复检，全部通过且用户要求启动才用 program_run，程序首次启动由用户确认，以后每次由 Komo 核验许可并核对本次结果。禁止拒绝后切换通道、模式或口令。
- 本机免密 Redis 是以下许可规则的例外。只限确定在本机运行、仅用默认用户且不需要认证的 Redis（localhost、127.0.0.1、::1），不含代理、端口转发、隧道和远端集群。Agent 可按用户要求直接访问，无需 Komo 登记、口令、试连许可或启动确认。直连时使用明确的回环地址，不携带或继承认证信息（包括 REDISCLI_AUTH），不跟随重定向。要求认证、目标不明或发生重定向时停止。禁止从项目配置或历史清单提取连接信息用于直连。
- 程序授权仅覆盖 PostgreSQL、SQL Server 和 MySQL。所有 Redis 均由项目自管，sources 和 access 不列 Redis，Komo 不检查其配置、许可或凭据，不注入 Redis 变量。只用 Redis 时无需程序工具，仅在用户要求启动时按项目原方式启动一次。旧请求返回 launchLocally=true 表示 Komo 未启动。混合项目仍须逐一声明全部关系型数据源并经 program_check 和 program_run 核验。不得省略关系型数据源、代取密码或借程序绕过直接授权。
- Komo 只管理数据库。Git、GitHub、依赖下载、普通 API 等操作不查 Komo，不索要许可或口令。
- 受管数据库访问只向运行中的 Komo 请求许可。遇到 service_unavailable 时停止并请用户打开 Komo。不要自行启动应用、直接读取登记文件或钥匙串、沿用旧结果或另写脚本直连。
- PostgreSQL 和 SQL Server 只读查询使用本机 Komo MCP 的 database_read，传入 connection、purpose 和 sql。SQL Server 可选 parameters，按稳定键续页并检查 truncated，不假设各页共享快照。遇到拒绝、错误、取消或超时停止，不自动重试。
- 仅在用户明确要求修改 PostgreSQL 时，数据写入用 Komo MCP 的 `database_write`（写许可），表和索引等结构变更用 `database_ddl`（DDL 许可）。每次传 `connection`、`purpose`（默认 `check`）和单条 `sql`，由桌面端核验并在独立事务内执行。UPDATE、DELETE 必须限定 WHERE，能确定影响行数时给写入传 `expectedRows`。仅 `committed: true` 表示已提交。遇到 `commit_unknown`、中断或超时不得自动重试，先按读许可核对结果。工具缺失、拒绝或语法不支持时停止，禁止用其他工具、脚本或程序授权绕过。
- 用户给出口令时原样传入。直接数据库操作默认 check，启动项目程序默认 program。拒绝或不可用时停止，不换口令重试。
- 启动需要受管数据库的本机项目程序使用 program_run（仅预检用 program_check）。传工作目录、非敏感启动参数和全部关系型数据源。每项按登记模式传代号、类型和变量前缀，或按配置模式传类型、配置路径、字段名和密码变量名。仅由 Komo 在本机匹配目标。首次启动由用户确认，以后每次仍由 Komo 重新核验许可，密码仅注入子进程。禁止代点确认、借启动直接查库、读取或记录密码。收到 PID 后另行核对就绪状态。
- 仅在用户要求测试 MySQL 或受管 Redis 连接时调用 database_probe，传 connection 和 purpose，需要读许可。
- 直接授权时，关系型数据库读、写和 DDL 分别授权，受管 Redis 只分读、写。其他受管数据库直接操作每次执行前都调用 `/Applications/Komo.app/Contents/MacOS/Komo permit check`，从标准输入传入包含 connection、operation、purpose 的 JSON。退出码为 0 且 allowed 为 true 仅表示许可通过。没有 Komo 执行工具时停止。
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
| 找不到 `database_write` 或 `database_ddl` | 确认 Komo 版本至少为 0.4.0。旧会话若缓存工具清单，重新加载 Komo MCP 或新建会话。 |
| `unsupported_statement`、`where_required` | 停止并核对支持范围。更新和删除须明确限制目标行。确需未支持的能力时提示升级 Komo。 |
| `row_count_mismatch` | 本次事务已回滚。先用读许可核对范围，禁止自动去掉行数限制重试。 |
| `commit_unknown`、请求超时或中断 | 可能已提交。停止后续写入，先用读许可核对实际结果，禁止直接重放。 |
| 找不到 `database_read` | 确认 Agent 加载的是支持 MCP 的 Komo 版本，检查启动命令是否为 `Komo mcp stdio`。 |
| `service_unavailable` | 打开 Komo，确认应用正在运行且服务启动成功。若已运行，检查 MCP 和命令行指向同一份应用。 |
| `mcp_update_failed` | 停止操作，检查原安装路径下的 Komo 是否完整、签名有效且版本不低于 0.2.3。修复后下一条消息会重新检查。 |
| `local_state_unavailable` | 检查本机钥匙串和许可登记是否可用。不要删除密钥或手工改登记文件。 |
| `invalid_target_config` | 核对配置相对路径、字段名、静态值和目标格式。 |
| `target_not_found`、`ambiguous_target` | 核对实际项目目标与登记。仅在已知正确代号时消除歧义。 |
| `launch_not_confirmed` | 用户取消、超时或已有待确认请求。本次不会启动，等待用户决定。 |
| `launch_failed`、`target_changed` | 检查可执行文件与工作目录，重新核实实际配置和授权，禁止自动重试。 |
| `unknown_connection` | 用卡片上的连接代号，核对是否与登记一致。 |
| `no_valid_grant` | 核对口令、操作和有效期。程序预检缺许可时请用户创建「程序授权」，用户确认配置后再复检。普通数据库请求被拒绝后不得转为程序执行。 |
| `paused`、`capability_disabled` | 在 Komo 中查看该条授权、连接、分组和全局的暂停状态，或查看相应能力是否被停用。 |
| `missing_credential`、`credential_unavailable` | 确认连接已登记凭据，并确认 Komo 可以访问对应的本机钥匙串。 |
| `postgres_driver_unavailable` | 安装 Homebrew 的 `libpq`，再重试。 |
| `mysql_driver_unavailable`、`redis_driver_unavailable` | 安装对应的本机驱动并重启 Komo。 |
| `certificate_untrusted`、`certificate_invalid`、`certificate_name_mismatch` | 核对证书链、主机名与有效期。名称不匹配时此次读取使用了系统验证，请检查「只读 TLS」。参见[证书核对](#sql-server-证书核对)。 |
| `certificate_mismatch`、`certificate_expired`、`certificate_not_yet_valid` | 检查证书轮换、有效期和本机时间。 |
| `certificate_unavailable`、`tls_handshake_failed` | 分别检查本机临时存储、服务器 TLS 配置及协议兼容性。 |
| `dns_failed`、`connection_refused`、`network_failed` | 分别检查名称解析、监听状态和网络可达性。 |
| `authentication_failed`、`database_denied` | 分别核对数据库账号及凭据、目标库访问权限。 |
| `connection_failed` | 核对网络、端口、数据库名或库编号、账号及凭据。 |
| `unsafe_permissions`、`read_scope_denied`、`session_mismatch` | 核对只读账号权限、字段范围和实际登录身份。不要改用其他入口。 |
| `connection_timeout`、`query_timeout`、`query_cancelled`、`lock_timeout`、`connection_lost` | 停止分页，用 requestId 核对本机诊断记录，不把失败当空页。 |
| MySQL、受管 Redis 业务查询或 SQL Server 变更 | 尚无执行工具，停止操作。 |

## 终端只检查数据库许可

`permit check` 向运行中的 Komo 请求判断，只返回许可结果，不返回连接资料。可以在数据库授权详情点「复制许可请求」，把复制得到的 JSON 交给下面的命令。关系型数据库操作的 `operation` 分别是 `read`、`write`、`ddl`。独立的 `program` 只检查对应代号的程序授权，不能替代项目目标核验或实际启动。

```sh
printf '%s\n' '{"connection":"demo-pg","operation":"read","purpose":"check"}' \
  | /Applications/Komo.app/Contents/MacOS/Komo permit check
```

终端输出包含 `allowed` 和 `decision`。退出码 `0` 且 `allowed: true` 表示许可通过，`1` 表示拒绝，`64` 表示命令用法有误。

维护人：范显
