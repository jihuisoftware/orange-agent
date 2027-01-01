# 🍊 Orange Agent

在 Mac 上用一句话交办任务。把销售表变成带图表的 Word 报告，对照两份资料找出分歧，或把会议记录整理成待办清单。下次打开原会话，还能接着做。

**[试用下载](#试用下载)**　·　[安装与首次使用](#安装与首次使用)　·　[下载示例报告](https://github.com/jihuisoftware/orange-agent/raw/refs/heads/main/docs/examples/sales-report.docx)　·　[常见问题](#常见问题)

![在 Orange Agent 会话中输入报表需求，右下角出现「分析销售」按钮](docs/images/sales-chat.png)

## 试用下载

**Orange Agent 0.7.1**（构建 135） · Apple 芯片 Mac（M 系列） · DMG 约 479 MB

**[查看 GitHub 试用版发布页](https://github.com/jihuisoftware/orange-agent/releases)**。如果页面还没有列出 `.dmg` 文件，说明安装包尚未开放下载。想先看看效果，可以打开[示例销售表](docs/examples/orders.csv)和[生成的 Word 报告](docs/examples/sales-report.docx)。

点击苹果菜单  →「关于本机」查看芯片和系统版本。本机模型需要 **macOS 27.2 或更高版本**，模型文件需单独下载或导入。

> 试用包使用本地开发签名，尚未经过 Apple 公证。如果 macOS 拒绝打开，请停止安装，不要关闭系统安全保护。

<details>
<summary>如何确认下载的文件完整？</summary>

在「终端」输入 `shasum -a 256`，加一个空格，把下载的 DMG 拖进终端，然后按回车。结果应与下方一致。若不一致，请不要打开文件。

```text
23ec96dd92504dc36a96b432e2d51bfd0d74ade9c1b4f4fe32e805ae5d83e10e
```

</details>

## 安装与首次使用

1. 如果已经安装旧版，先保存工作、备份资料并完全退出应用。
2. 双击下载的 `.dmg`，把 **Orange Agent** 拖到「应用程序」。第一次使用只需复制这个应用，其他工具可以先留在安装包里。
3. 从「应用程序」打开 **Orange Agent**，点击「打开会话」。

### 先做一份报告，无需配置模型

1. 下载[示例销售表（CSV）](https://github.com/jihuisoftware/orange-agent/raw/refs/heads/main/docs/examples/orders.csv)。如果浏览器直接显示表格，保存为 `orders.csv` 即可。
2. 在「项目与会话」中输入下面这句话，点「分析销售」或按 **⌘ Enter**。

   > 按产品汇总销售数据，生成一份带月度趋势图的 Word 报告。

3. 在「销售分析」里确认按产品分组、需要月度趋势。点右下角的「选择文件」，选中 `orders.csv`。

   <img src="docs/images/sales-select.png" width="620" alt="销售分析窗口显示仅本机处理、分析需求和选择文件按钮">

4. 核对销售净额。11 月是 **200 美元**，12 月扣除一笔 20 美元的退款后是 **240 美元**。两个月合计 **440 美元**。

   <img src="docs/images/sales-summary.png" width="620" alt="5 条销售记录的净额为 440 美元，月度趋势显示 12 月环比增长 20%，底部可保存 Word 报告">

5. 点「保存 Word 报告」，选择保存位置。打开以 `Orange-Sales-` 开头的新文件夹，即可看到报告。图表数据已嵌入 Word 文档。

[打开这份示例生成的 Word 报告](docs/examples/sales-report.docx)　·　[了解如何补充退货表并保留原版](apps/desktop/docs/personal-agent.md#切回任务与修订月报)

### 想直接聊天？选一种模型就行

| 你想怎么用 | 从哪里开始 |
| --- | --- |
| **在这台 Mac 上离线使用** | 打开「本机模型设置」，点「下载审核模型」或「导入模型文件」。准备好后点「启动本地模型」。模型就绪后，日常对话无需登录或绑卡。 |
| **使用自己的另一台电脑** | 在另一台电脑打开配对，在 Mac 的「我的设备」确认。回到会话，点击输入框下方的模型按钮，从「查看我的其他设备」选择模型。 |
| **已有外部模型账号** | 在模型菜单打开「管理常用外部模型」，添加服务地址和 API 密钥，选定模型。[查看外部模型设置](apps/desktop/docs/external-models.md) |

选好模型后，可以用这段会议记录试试。

> 把下面的会议记录整理成待办清单，列出负责人和截止日期。小林周三前确认报价，小陈周五寄出样品。

## 试试这些任务

| 想做什么 | 在会话里输入 |
| --- | --- |
| [比较两份文档](apps/desktop/docs/research.md) | 比较两个 PDF 的差异，列出价格变化和原文出处。 |
| [核对报告](apps/desktop/docs/personal-agent.md) | 核对上次月报差额。 |
| [整理工作](apps/desktop/docs/personal-agent.md) | 规划并执行以下任务，统计本项目的会话数，再分析销售明细。 |
| [检查代码](apps/desktop/docs/portable-projects.md) | 检查这个项目为什么测试失败。先配对安装包内同版的 Orange-Project，写入前可查看修改内容。 |

## 常见问题

**我只想提问，怎样避免启动任务？**

选择「仅聊天」。如果需要手动指定任务类型，点「＋ → 创建任务」。

**资料会发到哪里？**

上面的销售表示例在本机计算。处理敏感内容时，选本机模型，点「＋ → 添加『仅本机』标记」。选用自有设备或外部模型时，接收方会收到本轮发送的内容和选中的历史。API 密钥只填在设置里，别粘贴到对话中。

**哪些功能会收费？**

本机和自有设备不收平台费，外部模型由服务商计费。设备离线时不会自动切到付费模型。共享算力只用[美元测试额度](server/docs/personal-checkout.md)，没有真实收付款或提现。官方市场的好友和公共付费测试订单按实扣金额计入 5% 平台费，独立自建市场和免费共享免收。

**任务没做完，或者保存后没看到结果，怎么办？**

回到原会话，点「继续任务」。看到「核对原文件」时，选上次保存的报告文件夹。核对只读取已有文件，不会重复写入。

**关闭窗口后，任务会继续吗？**

选择「隐藏到菜单栏」可以让应用继续运行。完全退出会中断应用内任务。需要退出后继续时，先启动安装包内的 Orange-Service，再把支持的任务交给[独立后台](services/orange-agentd/README.md)。

## 更多指南

[项目记忆与多步任务](apps/desktop/docs/personal-agent.md) · [插件工作流](apps/desktop/docs/local-extensions.md) · [设备配对与撤权](network/network-coordinator/README.md) · [Codex 编程助手](apps/desktop/docs/codex-adapter.md) · [安装与回退](apps/desktop/docs/mac-development.md)

<details>
<summary><strong>开发者指南</strong> · 源码构建、服务端运行与工作区维护</summary>

[桌面源码版本](apps/desktop/apps/desktop/pubspec.yaml) · [独立构建 Codex](engines/codex/README.md) · [项目工具与授权](apps/desktop/docs/project-agent.md)

默认使用 Orange。需要 Codex 时，可在「＋ → 后台执行这一轮」单独选用。Orange-Project 使用协议 7，请使用与桌面同版的工具。多 Agent 混合分工在前台逐步批准。后台任务只使用单独授权的内容，项目记忆保留在桌面。

### 构建 Mac 安装包

在 Apple Silicon Mac 上准备已锁定的 Flutter、模型助手和编译依赖。按[引擎检查说明](engines/codex/README.md#开发)指定已授权的 Ubuntu 9B 测试机和 SSH 主连接。缺少参数时检查停止，不自动加载本机模型。使用干净的已提交源码运行 `./dev package macos`。生成的私有开发映像与校验记录在 `.local/releases/`，不提交 Git。权重单独管理。见[安装与回退](apps/desktop/docs/mac-development.md)。

单个 DMG 包含桌面、可选的 Orange-Service 独立后台、Orange-Project、Orange-Tools 和配套的 Orange-Platform 服务端归档。生成前在当前干净提交上先用 `server/scripts/build-embedding-release.py --profile personal --commit <完整提交>` 独立构建并比对六个个人程序，再运行 `server/scripts/package-personal-service.py --native-source <完整提交> --vendor <锁定依赖目录>`。把最后一行 JSON 保存到本机私有回执文件，用 `./dev package macos --bind-platform <回执文件>` 验证并绑定服务端。提交复核后的 Worker 锁和桌面改动，最后运行 `./dev package macos`。请勿上传安装包、个人资料或支付配置。

### 单仓开发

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
- 迁移前单仓提交为 `7a69b619`。回退时在独立目录检出该版本并匹配原模型助手。保留现用数据库，禁止用旧备份覆盖新订单或撤权。构建 112 仅用于历史回退。

以下本机维护记录、旧包及验收台账仅适用于保留了历史工作区的开发机。

#### 本机工作区维护

目前使用一个 Git 仓库。运行 `python3.12 -B scripts/worktree-inventory.py` 盘点工作树。旧分支保存在本机 `refs/legacy/{desktop,server,web,admin}/` 下，可用 `git for-each-ref refs/legacy` 查询。远程跟踪引用仅保留迁移时的快照。

- `apps/desktop/.local/` 保存 Flutter、Pub 缓存、桌面工具、模型组件和预览。
- `server/.local/` 保存 PostgreSQL、身份、备份、模型与依赖。数据库需使用 `server/scripts/local-postgres.py` 管理。旧库副本仅供恢复，不要并行启动。
- `server/.local/migration-20261222/` 是本机临时迁移目录。归档包含本地数据和私有凭据，保持私有，禁止提交或上传。恢复前按目录内说明验证校验值，在空目录解压。历史工作树的绝对路径需按恢复位置修复。
- `python3.12 -B scripts/workspace-maintenance.py` 预览闲置缓存，显式追加 `--apply` 才清理。归档目录不在自动清理范围内。保留的旧执行记录按当时路径解读。

### 运行服务端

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

### 运行桌面端

需要同时试用内置 Codex 和独立工程助手时，在依赖已准备、引擎已通过当前适配器检查的 Apple Silicon Mac 上，从仓库根目录执行 `python3.12 -IB scripts/build_personal_trial.py`。它会在一个新的本机构建目录中生成开发应用和独立的 Orange-Project 文件夹，检查签名、桥接和 Codex。模型权重另配。以下是默认 Orange 的开发运行方式。

```sh
cd apps/desktop

export PATH="$PWD/.local/toolchains/flutter-3.47.9/flutter/bin:$PATH"
export PUB_CACHE="$PWD/.local/pub-cache"
export RUSTUP_TOOLCHAIN=1.98.1

cd apps/desktop
flutter run -d macos --no-pub
```

</details>
