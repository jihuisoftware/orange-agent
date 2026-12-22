# Orange Agent

面向个人的 AI 助手。先让一台 Mac 在断网时完成本地任务，再连接自己的 GPU，最后验证可信算力共享。

**当前 V0.5 开发预览 · 构建 112**　[下一次交付仍为 V0.5](services_plan/execution/V0.5.md)。从会话体验、跨网自用到个人算力共享、全球搜索调度与测试积分结算，按六个内部里程碑推进。上一候选为 V0.4 构建 103。

### 已有安装包（沿用原版本标识）

**V3.0 个人版 RC2 · 构建 101**　[Mac 应用](services_plan/execution/artifacts/v30-session/orange_desktop.app) · [六组件部署包](services_plan/execution/artifacts/v30-session/Orange-Agent-3.0.0-101-personal-rc2-d03c31e3316e4c3e.tar.gz) · [SHA-256](services_plan/execution/artifacts/v30-session/SHA256SUMS) · [安装与回退](services_plan/execution/evidence/v30-session/README.md) · [验证范围](services_plan/execution/evidence/v30-session/REPORT.md)

在“项目与会话”选择已配对的模型，默认只发送本次问题。需要改代码时，把核对过的单行需求留在输入框，在任务进度中选择“核对编程需求”。[项目工具](services_plan/execution/artifacts/v30-session/orange-project-macos-arm64-3d58ee59414591ad.tar.gz)需单独配对。先审阅差异和测试结果，再逐文件批准写入。

[当前进度](services_plan/execution/NEXT.md) · [开发计划与网络架构](services_plan/execution/V0.5.md) · [开发部署](services_plan/execution/UBUNTU-DEV.md)。个人开发环境试用，未公证。授权共享只用测试积分，未开放真实支付。

当前个人版在 [桌面](apps/desktop/) 与 [服务端](server/) 开发。Web、Admin 仅迁入源码与历史，和企业、团队功能一同暂停。G1–G5 统一交付 V0.5。

## 单仓开发

G3 迁移验证使用 `python3.12 -IB scripts/export_shared_workspace.py <新目录>`。它从当前提交仅导出 Rust 构建所需的源码和契约，使用本机缓存离线解析统一锁，并核对两套工具链。可在导出目录分别运行 `rustup run 1.97.1 cargo build --locked --offline -p orange-worker --bin orange-personal-node` 与 `rustup run 1.98.1 cargo build --locked --offline -p orange-desktop-bridge --lib`。该目录仅用于迁移验证。交付仍使用下列已核对的独立构建入口。

- 在根目录执行 `./dev status` 核对两端提交和构建号。运行 `python3.12 -B scripts/check_personal_workspace.py` 核对导入历史、源码归档与共享契约。加 `--originals` 可在迁移机器核对两份保留的个人工作树。全量源码核对需要完整 Git 历史。
- 当前两个 Cargo 工作区分别沿用 Rust 1.97.1、1.98.1。桌面依赖放在 `apps/desktop/.local/` 下的 `toolchains/flutter-3.47.9/flutter` 与 `pub-cache`，可复用现有工具缓存。使用 `ORANGE_MODEL_RUNTIME` 指定已有 0.5B 运行包。模型、密钥和数据库留在仓库外。
- `./dev build macos` 本机编译桌面。`./dev build ubuntu --stage-only` 只准备和校验 Ubuntu 输入，不连接远端。实际远程操作需显式设置 `ORANGE_UBUNTU` 或传入 `--host`。
- 迁移前源码回退点为桌面 `0320cf1` 与服务端 `6ec2500`。需要回退时使用保留的两份个人工作树，先核对本地更改和任务状态。不要覆盖已变更的工作树或以旧备份覆盖当前账本。原开发包仍是构建 112，未含新的直连开关。

以下本机维护记录、旧包及验收台账仅适用于保留了历史工作区的开发机。

### 本机工作区维护


四个产品仓库合计建议保持 **6–10 个工作树**，包含主目录。使用 `python3.12 -B scripts/worktree-inventory.py` 盘点。当前 Web 和 Admin 各保留主目录，桌面和服务端共享其余名额。优先复用当前个人版候选，确需同时检出多个版本时再新建。完成验收后核对分支、提交、未提交改动、忽略文件及其他目录的引用。超出建议数量时先复查，禁止为了满足数量强行删除有改动的目录。

本轮[回收索引](services_plan/execution/maintenance/worktree-retirement-20261214.json)记录原路径、提交、分支和保留的本地文件。源码通过 Git 恢复。旧工作树的本地数据保存在各仓库的 `.local/worktree-data/` 或 `services_plan/execution/.local/worktree-data/` 下，可能包含本机配置和凭据，不要提交或发布。旧脚本若依赖原路径，先查索引。以下命令只预览恢复条件。

```sh
python3.12 -B scripts/worktree-inventory.py --lookup orange-agent-server/.local/worktrees/local-embeddings
```

确需恢复且符合[开发范围](services_plan/execution/user-surface-hold.json)时，给上述命令追加 `--restore`。它只重建指定检出并移回对应的本地文件。原分支变更或路径冲突时会停止。历史脚本可能依赖多个检出，恢复单个工作树不会自动恢复其他目录。

运行 `python3 -B scripts/workspace-maintenance.py` 预览缓存清理和归档，加 `--apply` 执行。Cargo 和 Flutter 中间文件的闲置期随可用空间调整。通常为 7 天，低于 40 GiB 时为 3 天，低于 12 GiB 时为 1 天。工具会检查活动进程、打开文件和 Cargo 构建锁。服务端根目录下的旧测试输出 `web-compute-*` 与 `market-metrics-*` 闲置满 7 天后移入对应的验收目录。重名、仍在使用或包含软链接的目录会跳过。

macOS 上运行 `python3 -B scripts/install-workspace-maintenance.py` 注册当前用户每天 03:30 的缓存清理。每次实际清理的明细位于 `services_plan/execution/maintenance/`。需要回收历史检出时单独添加 `--retire-worktrees`；记录包含仓库、原路径、分支与提交，可在对应仓库用 `git worktree add <原路径> <分支>` 恢复。

### 服务端本地目录

`orange-agent-server/.local/` 仅用于本机，包含私有配置。查找旧路径时先看[迁移索引](services_plan/execution/maintenance/server-local-layout-20261214.json)。标记为 `compat` 的旧入口是相对软链接，不要沿链接递归清理。

| 路径 | 用途 |
| --- | --- |
| `worktrees/`、`worktree-data/` | 当前检出与旧检出的本地文件，恢复时使用上方工作树索引 |
| `postgres/`、`identity/`、`backups/`、`database-url` | 数据、身份、备份与连接配置，保持原路径和访问权限 |
| `evidence/` | 测试结果和历史日志，按 `web-compute/`、`market-metrics/`、`logs/`、`agent/`、`media/`、`checks/` 分类 |
| `builds/`、`releases/` | 构建输出、发布包及其校验信息 |
| `tools/`、`linux/`、`uv-cache/`、`model-runtime/` | 工具、模型资料、离线依赖、共享缓存和个人推理环境 |
| `acceptance-targets/`、`schema47-producer/`、`historical-worker-gateways/` | 当前验收与历史兼容工具，保留需要真实目录的入口 |

旧 SDXL 的专用 Python 环境与离线依赖包已清理。旧工作树恢复后，已清理的编译缓存需按需重建。回收记录不会自动下载大模型或安装依赖。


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
