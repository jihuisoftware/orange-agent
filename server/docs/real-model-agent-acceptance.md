# 真实本机模型与Agent闭环

2026-11-05。以下为固定小模型的实际CPU集成验证，不代表生产模型上架、完整Agent范围、商业收费或GPU认证。

## 固定制品与官方分发

模型仍是原锁定Qwen2.5-0.5B-Instruct-Q4_K_M：491400032字节，SHA-256为`74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db`。原Hugging Face revision保持`9217f5db79a29953eb74d5343926648285ec7e67`。经过官方发布元数据核验，增加同一制品的ModelScope固定revision `2e50b77b0eee3083842019e257b74854323d880a`，没有更换模型内容。[Qwen官方分发说明](https://qwen.readthedocs.io/en/v2.5/getting_started/quickstart.html)、[Qwen官方ModelScope仓库](https://modelscope.cn/models/Qwen/Qwen2.5-0.5B-Instruct-GGUF)

通过既有Rust缓存下载：显式选择来源、精确HTTPS主机名单、有界重试、大小/GGUF标识/完整SHA校验和原子启用。官方API实际跳转到`cdn-lfs-cn-1.modelscope.cn`，只增加这个精确主机。此前出现重定向拒绝和一次403；使用真实Orange客户端标识后完成下载，但没有足够服务端证据将403断言为某个确定根因。未提交账号、浏览器Cookie或付费模型请求。

```sh
python3 scripts/prepare-local-model.py download --download-source modelscope
python3 scripts/check-local-model.py
python3 scripts/check-real-agent.py
```

原下载来源仍可显式选择huggingface。来源构造测试拒绝其他发布者、不同SHA/大小、浮动revision和未知来源；默认不会自动切换镜像。元数据和选定文件信息记录于工作区执行证据，配置见`config/local-model.lock.json`。

## 实际模型验收

llama.cpp仍使用固定`b74298c109c107494b792c30af4bb8fa0ce1eb2f` CPU-only构建。受监督子进程通过私有Unix socket完成真实推理；输入计量与原生usage一致。观察样例为input39、原生output2、可见文本重分词1，二者不是同一个计费口径。没有据此收费。

上下文超限和预取消拒绝、模型退出及stopped记录均已实际通过。最初验收在推理成功后因测试Sender已没有Receiver而失败，修正为先保存取消值再建立新接收者；保留了原拒绝断言，没有吞掉错误。具体通过证据是MODEL-LOCAL-001日志。

## 实际Agent闭环

`check-real-agent.py`创建自己的临时工作区和随机校验文本，模型只收到文件名与任务，不预先得到文件内容。它启动真实CPU模型，通过开发CLI执行：

1. 模型提出读取工具请求，完整响应与意图先持久化。
2. 未批准的step明确失败；产品CLI没有新增自动批准。
3. 测试驱动仅批准自己目录中的受限读取，真实文件内容成为工具结果。
4. 模型根据工具结果输出校验文本；重开CLI/日志后show和step不新增调用或结果。
5. 关闭自己的监督程序，确认实际模型stopped。

通过样例为`ready → tools_pending → ready → completed`，2次模型调用、1次明确批准、1个已提交工具结果，随机文本匹配，重开不重放。不能把这个单场景解释为通用工具质量评测。

首次真实提议的4个已知参数被原有范围校验拒绝；没有产生读取效果。随后补清模型可见的整文件默认行为、字节/行选择互斥、end_line依赖与已知哈希要求，运行时原拒绝规则保持不变。开发CLI只记录拒绝参数的形状和已知字段名，不打印模型文本、参数值或未知字段名。

后续仍包括完整工具/连接器、云Host、桌面与Web聊天交互、付费计量提交、生产身份、模型质量评测、OS托管模型服务和实际GPU清理。当前CLI场景的身份与批准是明确的本机测试所有者，不是生产SSO认证。

## 核对本地 Run 的恢复点

开发 CLI 的 `checkpoint-save NEW_ID` 为当前 Run 保存首个检查点，后续保存使用 `checkpoint-save NEW_ID EXPECTED_PARENT_ID`。相同编号与原父编号可取回原记录。读取最新记录用 `checkpoint-head`。每条记录包含原 Run、父检查点、持久事件水位、投影和数据库版本、模板摘要、阶段、待批准操作身份与批准记录的摘要。具体消息、文件名、工具结果和密钥保留在原来的数据边界内。

`checkpoint-verify ID` 核对当前所有者、已保存的完整谱系、模板和现有运行状态。`step-from-checkpoint ID` 在此基础上执行原有的一次推进。需要批准、等待用户回答、已撤权或结果未知的操作继续遵循原执行协议。检查点上的批准标志描述当时已记录的事实，执行时还要核对实时授权。旧检查点或旧父编号被拒绝时，可先通过 `status` 核对原 Run。新检查点不会重置预算、计数器或操作编号。

schema 37 首次迁移仅建立检查点表。原有 Run 可显式保存其首个恢复点。宿主在启动恢复前核对头记录、父摘要、绑定的模板和格式。未绑定 Skill 的标准本地 Agent 使用登记的基础模板标识计算摘要；绑定 Skill 的 Run 使用已固定模板正文的摘要。这里的哈希用于完整性核对，发行来源认证另有独立证据。

使用 `checkpoint-get ID` 可重新取得指定记录，包括已有后继的保存回执。`checkpoint-history LIMIT` 按从新到旧返回最多 50 条记录。传入 `--cursor` 后从标准输入读取上一页的 `next_cursor`。同一次翻页保留第一页的上界；期间保存了新检查点时，重新发起无游标查询即可看到它。每次读取都会复查当前所有者和整条谱系，撤销后的游标不能继续读取。查看历史不会恢复权限、回退状态或执行工具；推进运行仍须验证当前头记录。

这两个历史查询命令只读打开已有的 schema 37 日志，并与宿主共用独占锁。宿主正在运行时查询返回占用；旧格式需要先由对应执行宿主迁移。即使日志中仍有已派发但未确认的调用，查询也不启动新宿主世代。待执行宿主重新打开日志时才进行中断恢复。

### 从历史检查点创建独立 Run

本地普通工作区的 `fork` 命令使用新 Run 的私有配置。通过标准输入传递 v1 请求，其中 `parent_run` 指定父 Run，`source` 指定要引用的历史记录，`expected_head` 是用户核对过的最新记录。两处引用均须带检查点编号和记录哈希。父 Run 当前处于 ready 或 completed 时可分叉。子 Run 的上下文包含历史检查点的深度、步数和模型调用数，以及用户为此次分叉提供的新指令。模型收到文件内容和工具结果前仍须获得子 Run 的新批准。

子 Run 的步数与模型调用额度从父 Run 当下剩余额度中一次性划出，嵌套分叉继续从各自额度中划拨。相同编号和相同请求重试会返回已有结果。已分配额度随谱系保留，取消子 Run 也不会增加可分配额度。截止时间和单次输出上限均受父配置约束。此入口支持同一所有者、策略、模型与工作区的普通读取工具 Run。带 Skill、写入或持久记忆授权的父 Run 暂不支持此入口。

`scripts/check-checkpoint-release.py --small-model --fork` 从两次导出的固定源码包构建 CLI 与模型宿主，并用 0.5B 模型验证父子 Run 的独立读取和批准。请求字段见 [ForkOrigin v1](../contracts/json-schema/runtime-fork-origin.v1.json)。

每个根 Run 同时最多占用 4 个子会话名额，累计最多分配 8 个子 Run，深度上限为 2。待核对的已派发调用继续占用名额。父会话撤销时，其所有后代在同一 SQLite 事务中失去执行资格，旁支仍遵循自己的上级授权。子会话已有的结果与分配回执保留，已派发而尚未确认的调用进入 unknown。使用 `fork-family` 可只读查询当前用户的根编号、深度、累计子数、占用数和隔离状态。

schema 39 会为已有 v38 关系补录根与深度。旧树超过上限时保留历史并隔离该树的子调用。原父会话此前已经撤销的情况在迁移事务内补齐撤销。人工核对前不会重新提供这些运行的派发权。

已保存直接取消或祖先撤销回执的 Run 再次收到取消时，宿主返回其当前状态。重复取消保留原事件水位、初始撤销原因和独立旁支仍在使用的读取授权。先前版本已写入的重复审计记录保留供核对。

### 本地定时摘要授权

可信本地宿主可以为已启用且没有工具的 `orange.text-summary` 签发有期限的个人授权。授权绑定已选择的工作区、权限修订、发布模板摘要、模板启用修订、模型标识、日历和输入文本。每个所有者最多有 20 项有效授权。期限默认 30 天，最长 90 天；单次运行时限默认 10 分钟，最长 60 分钟。这个接口只接受本地自供推理并显式声明单次、每日平台金额上限为零。

先用 `workspace-consent REQUEST_KEY` 绑定私有配置里选定的真实目录，再用回执里的工作区编号、版本和环境标识配置后续请求。`schedule-consent` 从标准输入接收 [SummaryConsent](../contracts/json-schema/local-schedule-consent.v1.json)。`schedule-consent-status SCHEDULE GRANT` 读取元数据，`schedule-consent-preview SCHEDULE GRANT LIMIT` 核对当前工作区与模型后列出授权有效期内的时点。`schedule-consent-withdraw SCHEDULE GRANT` 只撤销指定授权；旧编号不会撤销后来的替换授权。

替换、撤销、工作区撤权、模板启用修订变化和已观察到的到期会清除本地授权保存的输入，只保留授权回执。失败的替换在同一个 SQLite 事务中回滚。上述命令用于授权与核对，不会物化 Occurrence、启动模型或调用工具。

### 按真实本机时钟执行摘要

schema 41 将授权和启动分开。升级前已存在的本机授权不会自动启动。配置本地模型宿主的私有 Unix socket 后，用 `schedule-activate SCHEDULE GRANT ACTIVATION` 确认本地进程的模型别名、权重摘要、后端摘要、上下文和新激活编号。激活只从当前时点向后生效。接口当前只支持本机自供 CPU、无工具的官方文本摘要和零平台费用。

`schedule-tick SCHEDULE GRANT ACTIVATION` 按本机实际时钟检查一次，并在该时点到达时执行同一受控 Runtime 的单次摘要。要持续运行，可启动 `python3.12 scripts/watch-local-summary.py --cli <local-agent 可执行文件> --config <私有配置文件> --schedule <编号> --grant <授权编号> --activation <激活编号>`。前台监视器在两次轮询之间释放日志所有权。没有持续运行的宿主时，只读摘要在恢复后最多补最近一小时中的最后一个时点。在已有手动工作或其他自动 Run 占用名额时，重叠触发会留下跳过回执。

一个所有者最多关联一个未结自动 Run，结果未知的调用继续占用名额。Run 和其触发回执在同一 SQLite 事务中创建。已结束的时点不会因再次轮询或进程重开而重复派发。`schedule-latest SCHEDULE ACTIVATION` 只读打开已关闭的日志，可核对最后一条 Run 或跳过回执。工作区、模板、模型身份和有效期在派发前重新检查。撤销授权会停止后续触发并删除授权输入，已有 Run 的历史按原工作区权限读取。

`scripts/check-checkpoint-release.py --small-model --scheduled-summary` 会从固定源码归档构建 CLI 与模型宿主，用真实 0.5B 模型等待 UTC 分钟边界，并核对一次推理、零工具效果、撤销和重启。[激活及触发回执契约](../contracts/json-schema/local-schedule-execution.v1.json)

Use `local-agent CONFIG schedule-list` to recover schedule and activation IDs for the selected local workspace. This read checks its current filesystem identity and durable workspace access. It returns at most twenty current, unexpired schedules with their civil-time rules, expiry and model identifiers. It can run while the private model is offline. It opens a closed journal without claiming a new host epoch.
