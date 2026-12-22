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

- 在根目录执行 `./dev status` 核对两端提交和构建号。运行 `python3.12 -B scripts/check_personal_workspace.py` 核对导入历史、源码归档与共享契约。加 `--originals` 可在迁移机器核对四个旧仓库的本地主线引用和导入基线。全量源码核对需要完整 Git 历史。
- 当前两个 Cargo 工作区分别沿用 Rust 1.97.1、1.98.1。桌面依赖放在 `apps/desktop/.local/` 下的 `toolchains/flutter-3.47.9/flutter` 与 `pub-cache`，可复用现有工具缓存。使用 `ORANGE_MODEL_RUNTIME` 指定已有 0.5B 运行包。模型、密钥和数据库留在仓库外。
- `./dev build macos` 本机编译桌面。`./dev build ubuntu --stage-only` 只准备和校验 Ubuntu 输入，不连接远端。实际远程操作需显式设置 `ORANGE_UBUNTU` 或传入 `--host`。
- 迁移前源码回退点为桌面 `0320cf1` 与服务端 `6ec2500`。可从总仓库的 Git 历史在独立目录检出回退提交，先核对本地更改和任务状态。不要覆盖已变更的工作树或以旧备份覆盖当前账本。原开发包仍是构建 112，未含新的直连开关。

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
