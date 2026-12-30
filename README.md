# Orange Agent

面向个人的 AI 助手。先让一台 Mac 在断网时完成本地任务，再连接自己的 GPU，最后验证可信算力共享。

**V0.6.4 个人版 · 开发候选**　当前源码版本为 [`0.6.4+132`](apps/desktop/apps/desktop/pubspec.yaml)。打包和验收均读取此版本。请通过安装包清单中的 Git 提交识别对应源码。此仓库提供源码，模型权重、安装包、测试资料和开发机配置单独管理。

在「项目与会话」的输入框下方选择本机或已配对设备。点星标设置项目首选，已有会话保留各自模型。输入问题后选「＋ → 后台执行这一轮」核对文本和目标，按需启用本机 Codex。标题栏「后台任务」可查看进度或回到原会话。详见[会话与多任务](apps/desktop/docs/studio-preview.md#后台执行与任务中心)。

明确的工程、调研和销售请求可以直接打开核对界面，选「仅聊天」可改回对话。编程操作通过同版 Orange-Project（协议 7）连接本机项目，先审阅变更，再批准写入。[个人设备配对与撤权](network/network-coordinator/README.md)介绍默认中继、可选私网直连和断网后的恢复。真实异地网络与外部支付渠道仍待验证，个人交易仅使用[美元测试账本](server/docs/personal-checkout.md)，以整数微美元记账。官方公共和好友付费算力按实扣收取 5%，独立自建、本机、自有设备和免费共享免抽成。Orange 测试卡和赠卡无需用户绑卡，不开放真实收付款或提现。

在「项目与会话 → 任务进度」中可[绑定个人记忆、继续已有任务](apps/desktop/docs/personal-agent.md)。[Codex 适配器开发预览](apps/desktop/docs/codex-adapter.md)支持本机与远程文本推理、五步角色协作、MCP 检索和 Flutter 局部测试驱动的自动修订。项目文件写入须单独批准。默认仍使用 Orange。可按需[独立构建稳定版 Codex](engines/codex/README.md)。

在「项目与会话」点「＋ → 预览任务」，可以[逐步执行长任务、调整剩余计划或安排周期摘要](apps/desktop/docs/personal-agent.md)，也可以[编排本机插件工作流](apps/desktop/docs/local-extensions.md)。销售分析支持将 CSV 和 XLSX 汇总为 Excel 和 Word 报告。点「＋ → 文档与网页」可[查阅文件、搜索公开网页和下载小型文本](apps/desktop/docs/research.md)。

多 Agent 草稿可查询空闲设备并分配步骤。混合分工在前台执行，逐步批准，结果不明时只查原请求。需要退出桌面后继续执行时，请在原会话选择独立后台支持的任务并另行委托。核对清单引用的项目记忆仅留在桌面，重新连接时需核对原版本。

项目工具还可以[隔离测试与修复 Rust、Dart、Python 和 TypeScript 工程](apps/desktop/docs/portable-projects.md)。

从关联工程的会话输入“检查这个项目为什么测试失败，修好后告诉我改了什么”，点“预览工程开发 → 带入项目工具”。配对当前源码的 Orange-Project 后可选择“仅诊断”或“诊断并隔离复测”。本机规则不会上传文件或自动写入原件。通过测试后，仍需逐文件审阅并批准写入。

关闭窗口时可选择隐藏到菜单栏。完全退出会结束进程内执行。需要在客户端退出后继续个人文本任务，可手动启动[独立个人服务](services/orange-agentd/README.md)。默认不开启委托，不自动安装常驻服务。

## Mac 开发安装包

在 Apple Silicon Mac 上准备已锁定的 Flutter、模型助手和编译依赖。按[引擎检查说明](engines/codex/README.md#开发)指定已授权的 Ubuntu 9B 测试机和 SSH 主连接。缺少参数时检查停止，不自动加载本机模型。使用干净的已提交源码运行 `./dev package macos`。生成的私有开发映像与校验记录在 `.local/releases/`，不提交 Git。权重单独管理。见[安装与回退](apps/desktop/docs/mac-development.md)。

单个 DMG 包含桌面、可选的 Orange-Service 独立后台、Orange-Project、Orange-Tools 和配套的 Orange-Platform 服务端归档。生成前在当前干净提交上先用 `server/scripts/build-embedding-release.py --profile personal --commit <完整提交>` 独立构建并比对六个个人程序，再运行 `server/scripts/package-personal-service.py --native-source <完整提交> --vendor <锁定依赖目录>`。把最后一行 JSON 保存到本机私有回执文件，用 `./dev package macos --bind-platform <回执文件>` 验证并绑定服务端。提交复核后的 Worker 锁和桌面改动，最后运行 `./dev package macos`。请勿上传安装包、个人资料或支付配置。

## 单仓开发

个人版使用根目录的 `Cargo.toml` 和 `Cargo.lock`。15 个 Rust 工程共用一套源码。Web、Admin、企业和团队仍暂停。

| 目录 | 职责 |
|---|---|
| [core](core/) | Agent 与模型 Runtime、领域、协议和平台文件访问 |
| [network](network/) | 网络 SDK、协议、协调器及中继 |
| [services](services/) | 控制面、Worker 与可选个人后台服务 |
| [server](server/) | 配置、对外契约、模型后端、运维和发布脚本 |
| [apps/desktop](apps/desktop/) | Flutter、Rust 桥接与项目工具 |

在根目录执行 `./dev status` 检查提交与版本。服务端使用 Rust 1.97.1，桌面桥接使用 1.98.1。Rust 默认输出到 `server/target`。Flutter SDK 和 Pub 缓存在 `apps/desktop/.local/`。本机模型资料在 `server/.local/model-runtime`。

```sh
cargo build --locked --offline -p orange-worker --bin orange-personal-node
rustup run 1.98.1 cargo build --locked --offline -p orange-desktop-bridge --lib --example orange-project --target-dir apps/desktop/target
python3.12 -IB scripts/check_personal_workspace.py
./dev build ubuntu --stage-only
```

- `./dev build macos` 编译桌面。`./dev run macos` 用当前源码启动。Ubuntu 远程操作需要 `ORANGE_UBUNTU` 或 `--host`，仅导出输入无需连接。
- `python3.12 -IB scripts/export_shared_workspace.py --scope desktop <新目录>` 从提交导出可离线构建的工作区，另有 `node`、`server` 和 `personal`。导出不含模型、凭据和构建缓存，依赖版本和校验值必须来自根锁。
- 改动共享源码后，先提交并审查该版本。再用 `python3.12 -B scripts/pin_shared_sources.py --revision <完整提交号> --write` 更新消费者锁，重新生成桌面桥接清单，并从同一版本准备本机模型助手。不能把旧助手改标为新版本。归集新候选时，项目工具包及其同提交构建记录 `project-<构建号>.json` 需放在 receipts 目录。
- 迁移前单仓提交为 `7a69b619`。回退时在独立目录检出该版本并匹配原模型助手。保留现用数据库，禁止用旧备份覆盖新订单或撤权。已有开发包仍为构建 112。

以下本机维护记录、旧包及验收台账仅适用于保留了历史工作区的开发机。

### 本机工作区维护

目前使用一个 Git 仓库。运行 `python3.12 -B scripts/worktree-inventory.py` 盘点工作树。旧分支保存在本机 `refs/legacy/{desktop,server,web,admin}/` 下，可用 `git for-each-ref refs/legacy` 查询。远程跟踪引用仅保留迁移时的快照。

- `apps/desktop/.local/` 保存 Flutter、Pub 缓存、桌面工具、模型组件和预览。
- `server/.local/` 保存 PostgreSQL、身份、备份、模型与依赖。数据库需使用 `server/scripts/local-postgres.py` 管理。旧库副本仅供恢复，不要并行启动。
- `server/.local/migration-20261222/` 是本机临时迁移目录。归档包含本地数据和私有凭据，保持私有，禁止提交或上传。恢复前按目录内说明验证校验值，在空目录解压。历史工作树的绝对路径需按恢复位置修复。
- `python3.12 -B scripts/workspace-maintenance.py` 预览闲置缓存，显式追加 `--apply` 才清理。归档目录不在自动清理范围内。保留的旧执行记录按当时路径解读。

## 运行服务端

从单仓根目录执行。原机数据库不随迁移复制。以下启动命令仅用于已准备好独立空试点的开发机，禁止对旧试点手动执行迁移。

```sh
cd server

export PATH="$HOME/.cargo/bin:$PATH"
export RUSTUP_TOOLCHAIN=1.97.1

colima start -p orange-agent
python3.12 scripts/development-readiness.py --start --wait-seconds 30

cargo build --locked -p orange-control-plane --bin orange-user-api

ORANGE_ENV=development \
DATABASE_URL="$(cat .local/database-url)" \
./target/debug/orange-user-api --migrate-development

python3.12 scripts/user-dev.py
```

## 运行桌面端

需要同时试用内置 Codex 和独立工程助手时，在依赖已准备、引擎已通过当前适配器检查的 Apple Silicon Mac 上，从仓库根目录执行 `python3.12 -IB scripts/build_personal_trial.py`。它会在一个新的本机构建目录中生成开发应用和独立的 Orange-Project 文件夹，检查签名、桥接和 Codex。模型权重另配。以下是默认 Orange 的开发运行方式。


```sh
cd apps/desktop

export PATH="$PWD/.local/toolchains/flutter-3.47.9/flutter/bin:$PATH"
export PUB_CACHE="$PWD/.local/pub-cache"
export RUSTUP_TOOLCHAIN=1.98.1

cd apps/desktop
flutter run -d macos --no-pub
```
