# Codex 引擎开发预览

仅面向 Apple Silicon Mac 的源码开发环境。默认使用 Orange。Codex 预览使用 Orange 已连接的本机模型，支持独立问答、只读片段检索、单行修复建议和多角色协作。模型能力、上下文与输出上限沿用本机配置。

## 启用

1. 按[引擎构建说明](../../../engines/codex/README.md)准备稳定版 Codex 并通过本机检查。版本以[源码锁](../../../engines/engines.lock)为准。使用 `./dev engine env codex --offline` 导出经过检查的路径和编译时摘要，禁止从 PATH 自动选择 CLI。
2. 在已有桌面开发启动命令中加入 `--dart-define=ORANGE_CODEX_PREVIEW=true`。例如在已配置工具环境的 `apps/desktop/apps/desktop` 下执行 `flutter run -d macos --no-pub --dart-define=ORANGE_CODEX_PREVIEW=true`。
3. 打开临时对话，选择本机，在新对话里开启“Codex 引擎预览”。每次只提交当前问题。引擎不接收对话历史、附件、工作区路径、长期记忆或其他设备的任务。切换设备或关闭会话会重置选择。失败不会自动重发或改用其他引擎。

## 本机 Codex 协作

1. 完成上方工具配置后，在「多 Agent 协作 → 新建协作目标」打开「本机 Codex 协作」，点击「增加独立分支，分五步协作」。临时对话中的开关不影响这个选择。
2. 填好目标、每步指令、可检查的验收要求和预算。第一步规划，第二、三步分别起草，第四步复核，第五步定稿。核对依赖后保存并批准。默认手动逐步执行。每次只启动一个独立的临时上下文。两个起草步骤都可读规划，互相看不到另一份输出。
3. Orange 固定本机模型和引擎能力版本，先预留再调用，成功后按回执更新同一份输出预算。关闭应用后可从[任务进度](personal-agent.md)核对剩余工作。引擎缺失或版本变化时停止，未确认的调用不会自动重放。
4. 编程示例可以让两个起草步骤各返回一行 Dart 函数。在下方两文件修复计划生成候选后，点「与个人协作的两个编程步骤核对」，选择原计划。只有函数内容和顺序均一致时，这个入口才会填入原批次的可编辑草稿。分歧由用户复核并决定修订哪一步。协作角色无权执行命令，复核与定稿意见不能代替真实测试或批准。

协作只使用显式输入的文本及声明的上游结果。项目记忆仍在授权的本机引用入口使用，不会随协作任务持久化。项目工具与协作计划分别记录次数和输出 token，核对草稿不调用模型，也不会将授权从一边复制到另一边。

## 使用项目文件

在「引用项目文件」中预览最多 6 份文本或代码，打开「Codex 只读检索」，输入区分大小写的关键词和问题。核对命中的编号后点击「批准本次检索并提问」。匹配范围是本次显示的预览，可能只包含文件开头。传给本机 Codex 和模型的是整段命中内容。不会把用户目录路径、文件名列表、未命中片段或工作区令牌作为工具参数提供。片段正文中的敏感信息请在批准前自行核对。

在已连接个人项目的 Flutter 局部测试失败后，展开「准备局部补丁」。仅选一个可修改文件，原文与替换内容均留空，点击「预览 Codex 修复范围」。选择预览中能唯一定位的单行 Dart 表达式函数并填写期望行为。批准本次分析后先审阅候选，再点击「填入补丁草稿」。完整文件版本变化会使原建议失效。模型无法给出合格单行时可继续手动编辑。

填入草稿不会启动测试或改写原文件。下一步仍需点击「在隔离副本中验证补丁」，检查差异和测试结果，再逐文件批准。原有项目工具负责重新校验测试、依赖、授权和文件快照。Codex 侧没有项目写入令牌。

## 多文件修复与恢复

在已关联项目的 Flutter 局部测试失败后，展开「准备局部补丁」，勾选 2 至 6 份可编辑的 Dart 依赖文件。保留手动补丁输入框为空。每份文件拆成一步，排除测试、清单、生成代码和未获授权的路径。每步只处理预览中可唯一定位的一个单行表达式函数。

1. 点击「拆分为 … 步或恢复原计划」。逐个展开，核对文件片段，选择原行并填写各步的期望行为。可以根据失败报告填写要求，系统不会自动将测试日志发给模型。
2. 「保存计划，不运行」只保存本机计划。可选择只生成下一步或连续生成剩余步骤。生成期间可以选择本步结束后暂停。每步调用一次独立的本机 Codex MCP 会话，核对同一个模型、文件、测试范围与权限。
3. 模型调用前先把次数写入本机数据库。每个步骤最多 2 次，整个计划共用 2 次额外额度，未开始的步骤保留首次调用。连续模式只对确认为格式无效的候选自动重试一次。结果不明时不会自动重试。再次调用需要单独批准。
4. 所有步骤都有候选后，核对修改并点击「合并为可编辑补丁草稿」。可继续手动调整。点击「在隔离副本中验证补丁」。若复测仍失败，重新打开原计划，选「修订此步」并修改期望行为，仅重新生成该文件。先前手动修改不写回模型候选。通过后仍需在项目工具中逐文件审阅与批准。
5. 中断后重新授权原目录、连接原项目工具、运行同一组失败测试，点击「核对本机多文件修复进度」。复核原任务和工作区后显示上次完成的步骤，不自动启动模型。若工作区、授权版本、项目、测试范围或原始文件内容不同，不能沿用旧候选。重新生成须使用同一模型权重。

每个项目保留一份计划。目标和候选表达式会保存在本机个人数据库中，可能含有业务内容。原文件和原行通过摘要绑定，恢复时从授权目录读取。计划不保存会话令牌、编辑权限或写入批准。可显式删除计划。撤销工作区授权或删除关联项目会清除对应记录。

## 当前边界

- Flutter 通过独立的 `codexLocalTurn` 入口提交问题。Rust 宿主核对本机模型、请求票据、取消状态与输出上限。原有 Orange 路径不需要安装 Codex。
- [适配器](../../../core/agent-adapter/src/)在独立临时目录使用 stdio 启动 Codex App Server，要求临时只读线程。子进程使用单独的配置，没有继承用户 API 密钥或日常 Codex 资料。App Server 的线程权限不能代替整个进程的操作系统隔离。
- 每次请求只允许一个临时回环 Responses 地址调用一次原有模型。网关核对问题后只使用 Orange 已准备的模型输入，不将 Codex 的环境上下文、工具定义或开发者指令传给模型。收到完整模型回复后才转换为文本事件。终态必须与线程、轮次及回答一致。临时对话保持单轮，项目检索使用单独的授权入口。
- 项目模式经 `searchStudioReferences` 复核工作区、授权版本及文件摘要。Orange 在临时线程里通过 `mcpServer/tool/call` 先调用一次 `search_selected`，再按命中顺序逐个调用 `read_selected`。每次工具读取都重新检查授权与快照。若未命中就停止，不调用模型。工具顺序由宿主控制，模型不能自行选目录、执行命令或提升权限。取消时中断当前轮次并关闭进程。没有开放项目写入、命令执行、远程算力、付费调用、持久线程或 Codex 线程恢复。任务进度由 Orange 保存。

## 本地验证

在仓库根目录使用锁定的工具链和已有 0.5B CPU 测试模型。先执行 `./dev engine check codex`。下方桌面检查脚本使用已经通过检查的 CLI，不下载权重。切换共享 Runtime 版本后，如已准备的开发模型助手与新锁不匹配，请用原固定后端重新执行 `apps/desktop/scripts/prepare-model-bundle.py`。不要绕过指纹校验。

Apple Silicon 本机已验证 0.180.0 的独立构建、临时项目两进程恢复、运行中取消和隔离复测。当前使用 dev-small，开发程序约 1 GiB。链接器提示异常展开表较大，部分符号未能剥离。发布体积和分发签名仍需另行验证。

```sh
engine_env="$(./dev engine env codex --offline)" && eval "$engine_env"
cargo test --offline --locked -p orange-agent-adapter --lib
python3.12 -IB scripts/check_agent_adapter.py
cargo build --offline --locked -p orange-model-runtime --bin orange-model-host
CARGO_TARGET_DIR="$PWD/apps/desktop/target" rustup run 1.98.1 cargo build --offline --locked -p orange-desktop-bridge
python3.12 -B apps/desktop/scripts/check-chat.py --codex --runtime server/.local/model-runtime --model-host server/target/debug/orange-model-host
```

可选的离线演练只在一次性算术项目内执行，先跑已知失败的测试，再要求本机模型提出更正。脚本只接纳预先限定的加法表达式。错误审批和重复审批均须失败，回滚后原目录逐字节一致。该演练不等于自动批准真实项目修改。

```sh
CARGO_TARGET_DIR="$PWD/apps/desktop/target" rustup run 1.98.1 cargo build --offline --locked -p orange-desktop-bridge --example orange-project
python3.12 -B apps/desktop/scripts/check-chat.py --codex \
  --runtime server/.local/model-runtime --model-host server/target/debug/orange-model-host \
  --codex-recheck apps/desktop/target/debug/examples/orange-project
```

多文件演练沿用上方构建步骤，使用相同的本地模型和项目工具。

```sh
python3.12 -B apps/desktop/scripts/check-chat.py --codex \
  --runtime server/.local/model-runtime --model-host server/target/debug/orange-model-host \
  --codex-batch apps/desktop/target/debug/examples/orange-project
```

在临时目录中用两个独立进程演练。先绑定个人目标记忆，完成规划、第一份起草和首份文件建议后退出。第二次重新授权，复用前两步，完成另一份起草。故意先为第二步指定与测试不符的目标以触发复测失败，再改正目标，保留第一份结果。核对两个分支与修订后的补丁相符，再复测、复核和汇总。测试只允许两个固定算术表达式进入最终复测和测试写入。另测活动调用取消。最终检查回滚字节与撤权清理。只验证这个受限流程，不代表模型可独立调试任意项目。

## 发行前

代码仓库不附带现有编辑器或其扩展中的二进制文件。已提供独立构建和暂存入口。正式内置前须复核可分发内容，逐平台实测与签名。按实际分发内容附上 Apache 2.0、原始 NOTICE、修改说明及第三方许可，单独审核模型及服务条款。开发机 CLI 的通过记录不代表发行资格。

尚未验证复杂工程中的自主拆分与跨文件重构。
