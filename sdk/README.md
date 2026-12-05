# 个人账户 SDK

服务端仓库维护三个独立开发包。Rust 包名为 `orange-agent-sdk`，TypeScript 包名为 `@orange-agent/sdk`，Python 包名为 `orange-agent-sdk`，导入名为 `orange_agent_sdk`。当前版本为 0.3.0，使用服务端的个人自动化密钥。发行验收在本地生成并安装三个归档。

| 能力 | Rust | TypeScript | Python | 凭据范围 |
|---|---|---|---|---|
| 读取钱包余额 | `wallet().await` | `await wallet()` | `wallet()` | `wallet:read` |
| 读取一页预算 | `budgets(after, limit).await` | `await budgets({after, limit})` | `budgets(after=cursor, limit=50)` | `budgets:read` |
| 读取指定预算的关闭状态 | `budget_closure(root).await` | `await budgetClosure(root)` | `budget_closure(root)` | `budgets:read` |
| 分页读取供给方结算明细 | `earnings(after, limit).await` | `await earnings({after, limit})` | `earnings(after=cursor, limit=50)` | `earnings:read` |

客户端构造参数为 User API 的服务源地址和单一用途的密钥。远端地址使用 HTTPS，本机开发可使用 HTTP 回环 IP 地址。凭据仅发送到配置的源。每项调用处理一次请求，翻页时由调用方传回上一页的 `next_cursor`。末页返回 `null`。预算编号作为单个路径片段传递，`.` 与 `..` 会被拒绝。

余额、额度和金额均以规范十进制字符串返回，微积分上限为 9223372036854775807。TypeScript 可以用 `BigInt` 进行精确运算。使用者可以读取 API 错误的 HTTP 状态、错误码和请求编号。TypeScript 支持传入 `AbortSignal`，Rust 可以取消等待中的 future。Python 提供同步读取和网络超时。

运行 `python3.12 scripts/generate-account-sdk.py --check` 可核对三语言类型与服务端契约。运行 `python3.12 scripts/check-account-sdk.py --npm-cache <已准备的 npm 缓存> --wheelhouse <构建轮包目录>` 可比较两次独立打包的结果，安装每个制品并运行跨语言边界测试。附加 `--environment <本地开发环境目录>` 可验证真实 PostgreSQL、用户 API、个人密钥授权范围和撤销。模型流式调用、写入操作、企业权限和公开包注册仍在后续交付范围内。

三个包共同交付 `orange-sdk-release.v1.json`，其中记录服务端提交、SDK 子树、契约摘要，以及每个包的名称、版本、文件长度和 SHA-256。把该文件与三个制品放在同一目录，使用验证报告独立提供的摘要执行 `python3.12 scripts/sdk_release.py --manifest <发行清单> --sha256 <发行清单摘要>`。验证器从归档内部读取 Rust、npm 和 wheel 的包标识。运行 `python3.12 scripts/check-workspace-architecture.py --section inventory` 可核对四仓库 11 个核心工程和这三个独立 SDK 包的归属。


### 账户响应版本

三个客户端都会发送 `Orange-Account-Version: 1`。服务端对授权成功的读取返回同名响应头。默认兼容模式也能读取旧服务端省略该头的响应，仍逐项验证 v1 载荷。严格模式要求成功响应恰好确认一次 v1。两种模式均拒绝未知或重复的响应版本。客户端继续呈现鉴权及撤权的原始 HTTP 错误。

- Rust 使用 `AccountClient::new(origin, token)?.require_version()`。
- TypeScript 使用 `new AccountClient(origin, token, {requireVersion: true})`。
- Python 使用 `AccountClient(origin, token, require_version=True)`。

旧客户端可以省略请求版本。已验证凭据后，服务端对未知或重复的版本请求返回 HTTP 406 和 `UNSUPPORTED_ACCOUNT_VERSION`。此约定覆盖个人自动化账户的三个只读操作。


供给方使用 `oe1.` 开头的收益凭据创建 AccountClient，调用 earnings 读取本人作业的微积分、最早审核时间和状态。时间为 Unix 秒，金额与时间均以十进制字符串返回。继续查询时原样传回 `next_cursor`；收到 null 即为末页。钱包与预算使用原有的 `oa1.` 凭据。客户端在发出请求前核对凭据类型。服务端迁移 112 及以上包含收益端点。兼容模式仅处理版本标头，旧服务缺少收益端点时读取会失败。[收益密钥登记与撤销](../docs/identity/personal-automation-keys.md)
