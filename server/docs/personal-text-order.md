# 个人远程文本任务的报价与确认

个人试点的模型列表仅提供模型信息。调用 `POST /network/v1/offers/match` 一次传入首选地区、最多三个额外允许地区、模型摘要、来源、输入单位估计、输出和费用上限。查询中禁止放入提示词。若任一区正在切换或不可用，整体拒绝，用户须重新选择范围。按[个人目录契约](../contracts/openapi/personal-directory.v1.json)核对地区、候选别名、短期费率摘要和每条候选的有效期。上传仅针对原选定地区和来源。报价返回后重新计算费率摘要并逐项核对，不能用新报价替换过期候选。

此接口使用开发微积分。桌面只发送用户单独选择的文本。登录、上传询价和冻结额度是三次不同的决定。认证凭证能授予桌面程序下单能力，服务端仍须核对每笔确认。凭证本身不能证明用户看过某个界面。

[OpenAPI 3.1](../contracts/openapi/personal-text-order.v1.json) 与 [Rust 协议](../../core/protocol/src/personal_order.rs) 定义请求和响应。个人客户端需固定协议版本。服务端需运行启用对象存储的 User API，报价还需要受信任的计量进程、已审核的价格和在线推理设备。没有可用报价时不得切换到其他地区、模型或更高的费用上限。

## 调用顺序

1. 在本机生成 UUID v4 和 32 字节随机数。临时令牌采用 `ot1.<uuid>.<小写十六进制随机数>`。仅将令牌的 SHA-256 小写十六进制摘要和 UUID 作为 verifier、grant 交给系统浏览器，打开 `/api/v1/auth/desktop-text-order`。浏览器登录后，核对配对编号并在原设备上输入一次性证明。桌面以 Bearer 和 `text:order` 调用 `POST /api/v1/automation/text-order-pairing`。专用会话最长十分钟，断开时用相同凭证 DELETE 该路径。禁止把原始令牌、证明或输入写入日志。
2. 下表路径均相对于 `/api/v1/automation/text-order/`。先读取个人身份和预算，再选择模型与地区。更换账户或服务地址后清空页面及未确认请求。预算不足时不能自动增加额度。
3. 显示即将上传的单条文本和目标平台，告知用户询价会保存输入对象，取消询价不会自动删除已上传的对象。确认上传后才能构造 Prepare。确认下单后，指定地区的第三方设备会收到该文本。禁止默认附加历史对话、文件、系统消息、工具或秘密。
4. 用 `Prepare::matches` 比较原始输入摘要、模型版本、地区、预算、请求编号、价格版本及输出限制。用 `Review::preview` 计算冻结明细。展示用户、个人账户、预算剩余、模型、设备、输入计量、输出上限、两项单价、最高费用、余额来源及风险。金额保持十进制字符串，计价按每千 token 分项向上取整。可用余额依次使用赠送、已入账收益、购买。预留和待审核金额不参与分配。
5. 从发起询价前的单调时间开始计算经过时间。服务端返回的两个秒级时间戳都向下取整，客户端扣除一个不确定秒。使用 `Review::remaining` 限制确认，切换会话或系统恢复后重新检查。服务端另外使用数据库时间判断有效期。
6. 只有用户确认本次费用和远程处理后才提交 Approval。询价和提交都用原始 invocation_id 作为唯一 Idempotency-Key。新冻结要求当前授权内曾展示过此报价的同一资金分配，且加锁后的实际分配完全相同。资金来源变化后重新读取报价并重新确认。报价过期后不得静默发起另一笔订单。
7. 响应丢失时优先按原调用编号只读查询。404 只表示当前尚未找到可见回执，保留待确认状态。禁止生成另一个调用编号重发。若此前提交已成功，即使报价已过期也能通过原确认内容匹配同一任务。新的授权仍需绑定同一用户和个人账户。

| 方法 | 子路径 | 用途 |
|---|---|---|
| GET | budgets | 返回个人身份与预算，最多 32 条，使用 after 翻页 |
| POST | first-budget | 仅限开放测试充值的试点。本人确认后设置首个预算，不能新增第二个预算或重开已关闭的预算 |
| GET | models | 查询已审核模型版本与价格 |
| GET | capacity | 根据地区和预估用量查找可用设备，结果仅供选择 |
| POST | review | 明确同意上传单条文本，创建或读取同一报价，返回预算与可用余额快照 |
| POST | submit | 同一事务内校验确认、冻结、记账、绑定输入、保存回执并发布事件 |
| GET | orders/{invocation} | 仅恢复本人通过此渠道提交的任务元数据，不读取输入或输出 |

## 本机验证

需使用本地私有开发数据库、开发身份服务和已锁定的 Qwen2.5 0.5B。下列目录参数分别指向开发环境、旧版 130 的 User API 可执行文件和桌面源码。脚本只销毁自身创建的临时数据库。内存不足时模型检查返回 77。

```sh
cargo test --locked --offline -p orange-protocol --lib personal_order
cargo build --locked --offline -p orange-control-plane --bin orange-user-api
python3.12 -B scripts/check-personal-order-login.py --environment "$LOCAL" --server-binary "${CARGO_TARGET_DIR:-target}/debug/orange-user-api" --prior "$PRIOR" --desktop "$DESKTOP"
python3.12 -B scripts/check-personal-order.py --environment "$LOCAL"
```

授权测试走本地 HTTPS 和实际 OIDC，自动化程序传递配对证明。订单测试通过 Axum 路由、PostgreSQL、OpenDAL、真实模型计量与 mTLS 连接执行，配对、价格和设备登记使用测试数据。此项只验证任务准入和恢复。桌面页面、实际推理交付、结算与生产部署分别验收。

## 首次购买公共算力

1. 无需绑定 GPU。先在个人测试充值中选择套餐，待服务端核实入账后点“选择公共算力并询价”。已有草稿或待核对订单时先处理原任务。
2. 用同一账户授权文本下单。无预算时点“设置首个个人预算”，输入不超过已入账购买余额与可用收益之和的正整数微积分。创建预算不会提交任务。客户端带回本人身份、上限和明确确认，固定使用 `Idempotency-Key: first-personal-budget`。响应不明时先刷新预算，重复相同请求只读取原预算。
3. 选择允许的设备地区、模型与费用上限。先匹配，再分别同意上传和冻结。最终按已交付结果计费，多余冻结释放。供应商在供给账单核对待确认收益，满 24 小时后仍须独立复核。只有已入账收益可用于消费，不可提现。

在已准备本机开发环境并构建配套桌面桥接后，从仓库根目录运行单笔隔离验证。

```sh
python3.12 server/scripts/check-personal-order.py --first-order --settle-purchase \
  --order-desktop apps/desktop --order-bridge apps/desktop/target/debug/liborange_desktop_bridge.dylib
```

验证 Ubuntu 时将 `--first-order` 换成 `--gpu`，另外指定 `--gpu-host`、`--gpu-socket`、`--gpu-binary` 和已核验的 `--gpu-sha256`。两种模式均使用一次性数据库、测试登录与回环商户，仅在该库内推进收益时钟，保留两个不同审批身份。供给收益入账后，买家会重新授权，申请[退回全部可退余额](personal-checkout.md#已消费订单的剩余额度)，再验证退款与对账。命令不会给日常账户充值。
