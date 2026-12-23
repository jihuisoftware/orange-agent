# Orange Agent

面向个人的 AI 助手。先让一台 Mac 在断网时完成本地任务，再连接自己的 GPU，最后验证可信算力共享。

**当前 V0.5 开发预览 · 构建 112**　[下一次交付仍为 V0.5](services_plan/execution/V0.5.md)。从会话体验、跨网自用到个人算力共享、全球搜索调度与测试积分结算，按六个内部里程碑推进。上一候选为 V0.4 构建 103。

### 已有安装包（沿用原版本标识）

**V3.0 个人版 RC2 · 构建 101**　[Mac 应用](services_plan/execution/artifacts/v30-session/orange_desktop.app) · [六组件部署包](services_plan/execution/artifacts/v30-session/Orange-Agent-3.0.0-101-personal-rc2-d03c31e3316e4c3e.tar.gz) · [SHA-256](services_plan/execution/artifacts/v30-session/SHA256SUMS) · [安装与回退](services_plan/execution/evidence/v30-session/README.md) · [验证范围](services_plan/execution/evidence/v30-session/REPORT.md)

在“项目与会话”选择已配对的模型，默认只发送本次问题。需要改代码时，把核对过的单行需求留在输入框，在任务进度中选择“核对编程需求”。[项目工具](services_plan/execution/artifacts/v30-session/orange-project-macos-arm64-3d58ee59414591ad.tar.gz)需单独配对。先审阅差异和测试结果，再逐文件批准写入。

[当前进度](services_plan/execution/NEXT.md) · [开发计划与网络架构](services_plan/execution/V0.5.md) · [开发部署](services_plan/execution/UBUNTU-DEV.md)。个人开发环境试用，未公证。授权共享只用测试积分，未开放真实支付。

## 单仓开发

V0.5 个人版使用根目录的 `Cargo.toml` 和 `Cargo.lock`。12 个 Rust 工程共用一套源码。Web、Admin、企业和团队仍暂停。

| 目录 | 职责 |
|---|---|
| [core](core/) | Agent 与模型 Runtime、领域、协议和平台文件访问 |
| [network](network/) | 网络 SDK、协议、协调器及中继 |
| [services](services/) | 控制面和 Worker |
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


```sh
cd apps/desktop

export PATH="$PWD/.local/toolchains/flutter-3.47.9/flutter/bin:$PATH"
export PUB_CACHE="$PWD/.local/pub-cache"
export RUSTUP_TOOLCHAIN=1.98.1

cd apps/desktop
flutter run -d macos --no-pub
```
