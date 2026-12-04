# 本机 Agent Host 协议 v1

E02 提供五种互不通用的 Rust 身份类型 `ThreadId`、`RunId`、`StepId`、`InvocationId` 和 `OperationId`。E03 的受信 Host 验证所属用户与当前授权。CLI 使用 `local-agent CONFIG host-request`，从标准输入读取单个 JSON 对象，成功和业务拒绝都在标准输出返回机器可读结果。拒绝同时返回非零退出码。模型工具目录不暴露这些命令。

## 身份与旧资料

用户显式创建的线程使用 `thread:<id>`，可以包含多个独立 Run。升级 v41 日志时，每个原 Run 保留原身份，获得 `legacy:<run_id>` 的单 Run 线程。迁移不会推测原有会话属于同一线程。已有入口继续创建独立 Run。显式线程与 Run 的绑定在第一次启动事务中完成；相同启动输入可重试，既有 Run 不能改绑到其他线程。

模型步骤使用已记录的 invocation，工具步骤同时绑定原 invocation 和 operation。两个步骤域各自计算稳定摘要。旧事件缺乏可证明的调用关联时，相关字段返回 `null`。新记录的模型派发与提交事件包含实际调用和模型步骤。工具意图、成功及失败事件保留各自的原工具步骤。事件和游标序号均以十进制字符串传输。

## 请求与回执

每份请求包含 `schema_version: 1` 和带 `type` 的 `command`，回执包含 `schema_version` 和带 `type` 的 `result`。超过 64 KiB、未知命令、未知属性或版本不符均在执行前拒绝。调用者身份来自 Host 或私有配置，不能在载荷中另选用户。

| 命令 | 行为 |
|---|---|
| `create_thread` | 显式创建所属用户的线程。重放同一线程标识不会增加第二条记录。 |
| `start_run` | 在选定线程及工作区内创建普通读取会话，返回原 Run 及实际阶段。启动时不会自动调用模型。 |
| `status` | 只读返回指定 Run 的实际阶段，不读取历史结果正文，也不取得执行权。 |
| `reconnect` | 返回指定线程与 Run 的结构化事件。分页上界固定，`next_page` 延续原页，`resume` 从已交付位置读取以后追加的事件。未知事件分类为 `unrecognized`，不会解释成成功、审批或执行。 |
| `review_tool` | 投影实际待处理的读文件、列目录或检索请求，返回原始参数以及完整授权绑定。 |
| `approve_tool` | 逐项核对线程、Run、步骤、调用、操作、参数摘要、工具版本、工具执行契约摘要、环境和策略，提交有期限的授权。工具仍须在独立派发时再次校验权限。 |
| `cancel_run` | 按所属用户和准确的线程／Run 记录取消，并返回实际阶段。重复取消保留原回执。活动宿主负责先通知正在执行的调用，闭库 CLI 遇到被占用的日志会返回 `busy`。 |

独立 CLI 的重连与审阅使用闭库只读接口，授权检查失败不增加权限。读取 v41 日志上的历史事件无需迁移。无目录访问权限时可对所属 Run 记录取消。写文件、补丁和记忆的授权仍通过各自的专用边界处理。请求及响应的完整结构见 `contracts/json-schema/agent-host.v1.json`，跨语言固定样例见 `contracts/fixtures/agent-host.v1.json`。

### Transport contract

Both live writers and closed SQLite readers implement the Rust `AgentKernel` interface. The host supplies the owner, an existing workspace grant and, for a new Run, its own bounded configuration. These fields are outside the JSON envelope. The CLI decodes the envelope before opening a journal. Read commands use the closed reader and preserve the host epoch. A closed reader refuses every mutating command.

A host restoring an existing Run can submit `{"schema_version":1,"command":{"type":"locate_run","run_id":"run-1"}}`. The reply uses the same authorized Run receipt as a status read. The lookup requires the current workspace grant, even when the caller knows the Run ID. For journals at versions 37 through 41 the result uses the original legacy thread. Unknown IDs and unauthorized lookups return the same refusal. Older readers reject the additive command. The deterministic kernel used in transport tests is compiled only in the test target.

### 在运行中追加输入

schema 43 支持向显式创建的本地线程追加用户指令。`queue_input` 接收原线程与 Run、客户端生成并持久保存的 `input_id`，以及 1 至 8192 个 UTF-8 字节的文本。每个 Run 最多有八条待处理输入和 256 个输入编号。相同编号与内容重试返回原回执，改变内容会返回冲突。凭据和工具授权继续来自宿主。

`input_status` 返回该编号的排队、已应用或已丢弃状态。已应用回执记录消费它的 InvocationId。取消、达到限额、失去工作区或进入未确定恢复状态会清空待用文本。队列回执不包含原文。`run_control` 回报持久化阶段、有效预算、截止时间、已提交响应数、待处理数和停止原因，供宿主区分一次响应完成与整次运行结束。

每次模型派发只消费当前选定的一批输入，按入队顺序追加为用户消息。调用意图、实际模型请求和输入回执在一个 SQLite 事务中提交。派发后的新输入等待下一次派发。已承诺的文件操作仍需按原参数获批。在模型生成期间入队时，当前模型的无工具响应可以正常提交，Run 保持就绪以便处理后续指令。既有时间和调用限额继续生效。

同进程宿主可从活动 Journal 取得只绑定一个用户、线程、Run 和工作区的 `InputSender`。它能够在另一个线程上等待短事务，不取得新的宿主代次。关闭原宿主、撤回工作区或切换写入代次后，旧发送者会拒绝请求。独立 CLI 对正在由其他进程拥有的日志沿用原有忙碌回执。

应用重开后，`input_history` 可以找回此前的输入编号和实际处理状态。宿主须重新呈交同一工作区的当前授权。每页最多 32 条，由新到旧排列。将返回的 `next` 原样用于下一页，期间新入队的指令不会挤入旧页。历史页显示查询时的状态，原文和摘要均不在历史回执内。

### 下一步的工具视图

`read_tool_view` 返回具名读取会话当前向下一次模型调用提供的工具集合和修订号。初始修订 0 包含文件读取、目录列举、文件名搜索和文本搜索。`select_tool_view` 要求当前工作区授权、变更编号、预期修订号和工具集合。可选为空集。每个 Run 最多保存 256 个修订，旧修订上的新请求返回冲突。同一编号与相同请求内容可以找回原修订。

该设置只决定后续模型调用能看见哪些工具。原运行中的模型请求与其工具审批仍绑定原调用的版本、参数和执行摘要。撤回工作区权限会立即阻止后续读取，包括此前已经提出的操作。新增工具选择只在底层已授权工具中取交集。

`invocation_tool_view` 按原线程、Run、Invocation 和当前工作区授权查询实际工具快照，返回工具版本、执行摘要和目录文档摘要。v44 以前已保存的调用可以读取原目录，未保存的选择修订显示为空。只读查询保持原宿主代次。

### 暂停、继续与停止确认

`pause_run` 绑定当前工作区、具名 Run 和 `pause_id`。没有在途调用或效果时直接确认暂停。模型或工具已经派发时先返回 `requested`，直至持久化边界证明它们已经返回。模型返回工具意图时可以确认暂停，此时原操作仍须单独批准。即使已经批准，暂停期间也不能开始新的工具效果。运行本身先结束时，暂停回执记录结束原因。丢失执行端回执会保留未确定状态，随后进入恢复流程。

`active_pause` 在重新授权后可找回当前暂停编号，`pause_status` 按编号读取原决定。`resume_run` 只解除已经确认的同一个暂停。旧的继续请求重放只返回旧回执，后续暂停仍有效。暂停期间允许追加用户指令，原有时间、步数和模型调用预算继续生效。该协议适用于本机具名 Run，GPU 回收与云端 Worker 租约继续按各自的执行端证据确认。

### 按指定顺序逐字引用

具名线程可以通过 `start_quoted_run` 提交 `target`、`instruction` 和有序的 `paths`。路径必须是工作区中的 1 至 4 个互异相对路径。运行绑定路径顺序，复用同一 Run ID 提交不同顺序会产生冲突。模型只能提出这些文件的读取，每个文件需由所有者独立批准。运行的工具选择、暂停、取消和预算仍然有效。

运行按提交顺序核对完整 UTF-8 文件，各移除至多一个结尾换行符，再以一个换行符连接。每段须包含内容，合计最多 8192 字节。只有模型回复完整匹配才能结束。第一次偏差可以在原调用预算内重试一次；第二次偏差进入失败。本地 llama.cpp 在 Chat Completions 和 Responses 的重试中都支持字面量采样约束。Responses 通过固定后端的 `extra_params.grammar` 扩展在原接口上运行，继续使用原生输入、流事件与计量。源文件变更后重新读取答案会失败。

`quote_proof` 返回当前工作区和线程下的历史生成凭证。尚未完成的逐字引用返回空凭证。凭证记录实际模型调用 ID、答案与来源凭证的 SHA-256、文件数。文件正文需要通过当前授权的 Run 读取。SQLite v46 为已有 Run 保留原有行为，运行创建时才能绑定这项输出要求。

### 绑定推理路由

`local-agent PRIVATE_CONFIG local-route` 从本机受管 CPU 模型的实际进程、权重和私有套接字读取连接信息，生成 `local_only` 路由。能力清单必须对应已加载的模型，凭证作用域与当前用户和受管实例绑定。回执只包含连接标识和摘要。把路由连同指令、具名线程和 Run ID 交给 `start_routed_run` 后，SQLite v47 会持久化这些约束。每次模型派发前，执行端须重新证明协议、端点、凭证作用域和能力版本均与创建时一致。实例重新签发凭证或更换协议时，需要重新选择连接并创建新的 Run。旧 Run 保留创建时的契约。

托管模型选择可以附带 `provider_route`。用户 API 会在创建工作区前检查 `cloud_allowed`、MP-04、能力摘要和当前用户、所有者、预算三者。托管 Host 获取输入、报价和后续提交时会再次核对已保存的绑定。模型清单与计算价格绑定的实际权重也须一致。请求推理仍需原有报价、预算和提交授权。

`model_route` 使用原工作区凭证、所有者和线程读取已保存的本地路由。v47 之前的日志会返回版本不支持，升级后既有 Run 的路由为空。CLI 创建新的绑定 Run 时会先核对活跃模型服务的身份；伪造能力摘要或凭证作用域的请求在取得写入权之前被拒绝。

### 调用归属和本地辅助任务

SQLite v48 的 `invocation_attribution` 按当前工作区、线程和 invocation ID 返回根 Run、所有者、用途、尝试和段号。单次流完整提交后才会有最终累计 token 计数。网关缺少原生 usage 时，回执中的 usage 为空。事实 ID 对同一次调用稳定，重复读取不增加用量。历史日志缺少这项记录时返回版本不支持。

本机 CLI 的 `derive` 从标准输入读取 `origin` 和 `purpose`。父 Run 必须使用已验证的 LocalOnly 路由并已有完成状态的检查点。子 Run 配置使用新的 ID，保留所有者、模型、策略和工作区，步骤和调用上限都设为 1。用途可以是 `summary`、`memory` 或 `title`。每次派生从原预算预留一次调用和一步。模型只能看到已获授权的父答案。记忆用途生成供人审阅的建议，持久记忆写入仍需独立批准。恢复派生结果时会重新核对父来源。

托管用户可通过 `GET /api/v1/agent/runs/{run}/model/usage` 查询每个回合的实际尝试、已审核价格、独立计量事实和结算交易。计量单位按该价格绑定的文本计量协议计算。计量和结算可能在不同时间完成，接口分别返回。删除原输入后停止提供该 Run 的用量视图。

派生请求会先用只读日志核对协议版本、父检查点、当前模型实例、预算和操作幂等键。相同子 Run ID 携带不同用途会产生冲突。CLI 在这些检查通过后才取得写入权。真正预留预算时会在同一数据库事务中再次核对父运行和剩余额度。

### 文本协议的拒绝与恢复

HTTP 429 在本地模型的计数或生成接口上都会留下 `rate_limited` 观察记录。上下文超限仍记为 `limit`。Run 保留未确认的派发状态，再次打开或读取观察记录不会重发请求。SQLite v49 保留旧适配器实际写下的错误分类。

| 受测输入 | MP-01 Responses | MP-02 Chat Completions |
|---|---|---|
| 单个结构化调用按多个参数片段返回 | 完整终态后形成待批准操作 | 完整终态与结束标志后形成待批准操作 |
| 重复调用 ID、非法 UTF-8、流提前断开 | 拒绝提交 | 拒绝提交 |
| 缺少原生 usage | 拒绝无法检查输出截断的终态 | 允许正常结束的文本，计数为空 |
| 检查上下文失败或返回 429 | 保留原始派发，拒绝工具效果 | 保留原始派发，拒绝工具效果 |

`scripts/check-model-dispatch-observations.py --protocol-matrix` 通过受控 Unix 套接字产生可重复的协议输入，并在真实 CLI 和 SQLite 中观察效果。实际权重、分词器和模板另由 `scripts/check-local-model.py --both-protocols` 针对同一固定 0.5B 模型验证。上述范围限于本地 llama.cpp 的两个文本接口。
