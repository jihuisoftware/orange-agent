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
