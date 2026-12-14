<p align="center"><img src="Resources/AppIcon.png" width="160" alt="Komo 图标"></p>

# Komo

Komo 是 macOS 原生的 Agent 开发监控台。主窗口提供「开发服务」和「连接许可」两个同级模块，可查看 Agent 开发期间的本机服务状态，核对和管理数据库与 API 的访问许可。

## 监控模块

### 开发服务

- 自动发现当前用户在主目录下 Git 工作区中的 TCP 监听进程，以及同范围内未监听端口的 Java JAR 进程；有当前分支时按分支分组，没有时按目录分组；默认排除 Homebrew 等系统目录。
- 显示 worktree、PID、端口和监听地址；Node.js、Java、Redis 进程显示类型图标，其他进程使用通用图标，悬停可查看进程名；目录旁可复制完整路径；每秒自动刷新，可搜索，也可从菜单栏手动刷新；分组可点击折叠。
- 可选择工作区目录过滤；可隐藏不需要看的服务并随时恢复。
- 从菜单栏快速查看服务数量并打开主面板。
- 通过图标按钮打开地址、停止或隐藏服务；按钮悬停显示说明。分组标题右侧可关闭该组中显示的服务；停止前会再次确认进程归属。

#### 开发服务监控流程

```mermaid
flowchart LR
    A["Agent 启动本地服务"] --> B["扫描当前用户的 TCP 监听进程与 Java JAR 进程"]
    B --> C{"属于监控目录中的 Git worktree？"}
    C -- "否" --> X["不显示"]
    C -- "是" --> D["读取实际 worktree 与分支"]
    D --> E["按当前分支或目录展示项目、端口、PID 和监听状态"]
    E --> F["搜索、隐藏或打开服务地址"]
    E --> K["复制完整工作目录"]
    E --> G["单项停止或关闭当前分组服务"]
    G --> H{"再次核对 PID、启动命令、工作目录和监听状态？"}
    H -- "一致" --> I["发送 SIGTERM 并刷新状态"]
    H -- "已变化" --> J["取消停止并提示"]
```

完整边界与验收场景见 [规划与边界](docs/PLAN.md)。

### 连接许可

在 Komo 主窗口点击「连接许可」，新增连接并在本机钥匙串登记凭据。每项授权单独配置操作、用途和有效期。数据库读、写和 DDL 分开授权。API 连接只登记描述和代号，授权只选读或写。数据库许可按连接代号、操作和口令核验。撤销授权、暂停连接或更改目标后，下一次查询会按最新状态判断。

连接以数据库和 API 分组。卡片列出当前已授权且未被单独停用的能力。点「授权」可以增加数据库读、写、DDL 或 API 读写权限。卡片标题显示「连接描述（代号）」，描述可在连接设置中编辑。账号和数据库显示在首层。历史账号会单独标注。悬停在能力图标上可看名称与状态，点击可查用途、到期时间或调整授权。拖动卡片的手柄可调整组内顺序。单个连接、分组和全局都可暂停。

连接地址、账号和授权记录保存在本机用户的 Application Support（目录权限 0700，记录权限 0600），凭据存入不启用同步的本机钥匙串。可在应用内登记连接和授权。导入的原授权记录保留在本机，Komo 执行许可由当前授权决定。

Agent 在本机以 JSON 标准输入调用应用的 `Contents/MacOS/Komo` 可执行文件。以下是示例请求：

```bash
printf '%s' '{"connection":"example","operation":"read","purpose":"fixture"}' \
  | /Applications/Komo.app/Contents/MacOS/Komo permit check
```

数据库授权详情中的「复制许可请求」会生成包含连接代号、操作和口令的 JSON。请求字段 `purpose` 填写 Komo 登记的口令。API 读写授权用于登记能力。实际调用仍需登记目标和凭据并取得具体接口许可。已有的接口级许可继续以 `route` 和 HTTP 方法校验。退出码 0 表示当前允许，1 表示拒绝，64 表示命令用法错误。标准输出只包含 `allowed` 和 `decision`，供本机工具判断。

#### Codex 本机只读 MCP

安装 Komo 后，使用 `codex mcp add komo -- /Applications/Komo.app/Contents/MacOS/Komo mcp stdio` 注册，或在 Codex 的 MCP 设置中以 STDIO 类型添加同一命令。PostgreSQL 查询需要本机安装 Homebrew 的 `libpq`，可运行 `brew install libpq`。

`database_read` 传入连接代号、Komo 已登记的用途代码及一条 PostgreSQL 查询。Komo 在本机核验当次许可，从本机登记和钥匙串取得连接资料，确认数据库、会话账号和事务只读状态后执行查询。结果最多返回 100 行。每次调用重新读取许可，暂停和撤销会作用于后续调用。目前只有 PostgreSQL 只读查询接入 MCP；SQL Server 查询、数据库写入和具体 API 调用尚未接入执行工具。

示例参数使用下列虚构代号和用途。

```json
{"connection":"example","purpose":"fixture","sql":"SELECT 1 AS probe"}
```

## 构建

需要 macOS 15+ 与 Xcode 27 或兼容的 Swift 6.2+ 工具链。

```bash
swift test --disable-sandbox
./Scripts/build-app.sh
open .build/app/Komo.app
```

桌面监控和许可检查不依赖第三方运行库。`lsof`、`ps` 与 `git` 使用 macOS 上的系统命令。首次打开时会自动发现当前用户在主目录下开发 worktree 中的监听进程和未监听的 Java JAR 进程；其他目录可手动选择。

## 安装到当前 Mac

退出正在运行的 Komo 后，将构建好的应用复制到系统“应用程序”目录：

```bash
ditto .build/app/Komo.app /Applications/Komo.app
open /Applications/Komo.app
```

## 开发服务使用说明

1. 启动由 Codex 或其他 Agent 开发的本地服务。
2. 打开 Komo，在分支或目录分组下核对服务所在 worktree 和端口；服务类型图标悬停可看进程名，目录旁的复制图标可复制完整路径。
3. 未监听端口的 Java JAR 进程以橙色标出；如果同目录、同 JAR 还有监听进程，会显示重叠图标供人工核对。点击分组标题可折叠；需要停止时点对应卡片的方形图标，或分组右侧的电源图标，并核对弹窗中的 PID。Komo 会再次核对 PID、用户、worktree、监听状态和 Java 启动命令。
4. 按 ⌘F 聚焦右上角搜索框；输入时可点框内右侧的 × 清除过滤，按 Esc 或点击搜索框以外的窗口区域可退出焦点。

如果某进程被父进程或进程管理器自动重启，它会在刷新后重新出现。Komo 不会根据年龄自动停止疑似重复进程，也不会自动强制杀进程。未监听端口不代表进程无用；端口监听也不代表业务接口健康。

## 文档

- [更新记录](docs/CHANGELOG.md)
- [规划与边界](docs/PLAN.md)
- [开发状态](docs/STATUS.md)
- [验证记录](docs/TEST_REPORT.md)

作者：范显
