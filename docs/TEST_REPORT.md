# Komo 验证记录

维护人：范显

## 2026-12-14：连接许可与 MCP

- `swift test --disable-sandbox`：29 项通过（连接许可 16 项、MCP 1 项、开发服务 12 项）。
- 连接许可测试覆盖用途、有效期、数据库读写和 DDL 口令及旧授权兼容、能力停用、目标变更、暂停与恢复、授权调整和撤销、显示名称、组内排序、旧登记读取、私有文件权限与失效关闭。
- MCP 测试使用临时登记和注入的凭据读取器：用途不符或连接暂停时，在读取凭据前拒绝；恢复后才进入凭据读取。未连接真实 PostgreSQL，也未验证安装版界面。

## 2026-12-09 及更早：开发服务

- 2026-12-09：现场核对两个 Java 进程指向同一工作目录、同一 JAR 和 48092 端口配置。PID 43065 正在监听 48092，PID 66757 未监听；后者启动更早。旧版只扫描 `TCP LISTEN`，因此漏掉 PID 66757。
- 新版增加未监听 Java JAR 发现及停止前启动身份复核。`swift test --disable-sandbox` 的 11 项测试通过；携带真实 PID 66757 与端口 48092 的现场扫描测试通过。另以临时 Java JAR 进程验证单项停止和退出，共 12 项测试；没有对两个业务进程发送停止信号。
- `./Scripts/build-app.sh` 的 Release 构建与签名校验通过。更新 `/Applications/Komo.app` 后重新启动，安装版与构建产物主程序 SHA-256 一致。
- 之后复查时 PID 66757 已自行退出，PID 43065 仍监听 48092；因此安装版此刻只会显示仍存活的进程。未手动停止旧进程。

- `swift test --disable-sandbox`：7 项通过，含 lsof 多端口解析、进程身份变化拒绝、默认范围与真实端口扫描。
- 48090：识别 `ym2fog-api-dev` worktree 为 `dev_yunbiao`。
- 5180：识别 `ym2fog-admin-ui-history` worktree 为 `feature/yunbiao-history`；与静态启动配置的条目不同。
- 用户走查发现 Homebrew 的 Redis 6379 无需显示；收紧默认范围后，本机复验 6379 不在服务列表中，5180 仍被正确识别。新增可恢复的单项隐藏。
- 58991：在本项目目录启动临时 Python HTTP 服务，更名前的 KMonitor 二次扫描后发送 SIGTERM，端口退出；原有业务服务未受影响。
- `./Scripts/build-app.sh`：Release 构建、`AppIcon.icns` 生成、ad-hoc 签名和 `codesign --verify --deep --strict` 通过。
- 更名前使用 `open .build/app/KMonitor.app`，进程保持运行。
- 更名前将应用安装至 `/Applications/KMonitor.app`：签名校验通过，主程序 SHA-256 与构建产物一致，进程从安装路径启动。
- 本次用 58992、58993 两个临时 HTTP 服务验证“关闭分支服务”：两项均在 `feature/branchscope`，逐个复核后停止，两个端口均不再监听；其他业务服务未操作。
- 从 `/Applications` 启动 Release 应用并截取窗口：顶部搜索居中，右上角无刷新按钮；分支标题、折叠箭头和“关闭分支服务”均可见。
- 相隔约 2 秒截取安装版窗口，底栏更新时间由 10:31:27 变为 10:31:29，确认自动轮询持续工作。
- 更名为 Komo 后，`swift test --disable-sandbox` 的 7 项测试通过，Release 构建及签名通过；`/Applications/Komo.app` 与构建产物主程序 SHA-256 一致，并从安装路径启动。
- 用真实键鼠事件和辅助功能焦点状态复核：启动为 `AXWindow`，⌘F 为 `AXTextField`，框内点击保持 `AXTextField`，框外点击与 Esc 均回到 `AXWindow`。
- 在搜索框输入 `abc` 后右侧显示 ×；真实点击 × 后输入清空，焦点仍为 `AXTextField`，过滤结果随之恢复。
- 服务目录末尾的复制图标已完成窗口视觉检查；真实点击后，剪贴板字符串与该服务完整 worktree 路径一致。
- 圆框双眼新版图标：图像生成后清理外围透明边缘；128 px 缩略图确认双眼仍清晰。Release 打包、`codesign --verify --deep --strict` 通过；安装版 `.icns` 与构建产物逐字节一致，并从 `/Applications/Komo.app` 启动。
- 服务类型图标与图形化操作：`swift test --disable-sandbox` 的 7 项测试通过，Release 构建及签名通过；安装版窗口中实测 Node.js 显示绿色六边形、Java 显示橙色咖啡杯、Redis 显示红色层叠图标，服务和分支操作按钮均为图标样式。
- 无当前分支目录：现场核对两个 worktree 的 `git branch --show-current` 均为空、worktree 记录为 detached；端口 5180 与 48091 的扫描测试分别确认分支为空。新版不再构造“游离 HEAD · 哈希”，改用独立目录分组；新增回归测试确保两个目录不会合并，全部 8 项测试通过。原临时 worktree 随后被清理，安装版窗口未能复现这两个目录的标题；构建、签名与安装启动通过。
- 已将完成的首版快进合入 `main`，通过 SSH 首次推送到 `KelvinFanXian/Komo`；后续按 `AGENTS.md` 在 `main` 中文提交并推送。

## 仍需验证

- 在安装版中走查「连接许可」的新增连接、授权、暂停、组内排序和悬停提示；当前只有自动测试结果。
- 使用明确获许可的测试库，验证 `database_read` 的真实连接、只读事务和返回限制；本次没有对任何数据库发起连接。
- 对由父进程或进程管理器自动重启的开发服务，观察手动停止后的再出现行为。已有停止测试只针对可控临时服务，没有停止现有业务服务。
