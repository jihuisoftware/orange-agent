# 账户写入归属和代际切换

数据库迁移 108 为每个个人或团队账户保存一条写入归属记录。尚未选择多域路由的账户保留 `legacy` 状态与原有单库行为。多域入口只能接纳已经核对地区政策并完成登记的账户。归属地区沿用 `config/service-regions.json` 中的 `us`、`jp`、`cn` 或 `hk`。

## 切换流程

1. 停止该账户的新派单、收费和授权，隔离旧存储写端及其连接。按照恢复手册核对 WAL、原业务键、在途 Job、设备回执、账本、商户记录、撤权和墓碑。将证据保存到数据库以外的受信位置。操作参数中的摘要引用这些证据。
2. 在目标数据库上以单独的操作角色调用 `hold`。它接收账户、预期当前代际及冻结证据的 SHA-256。与已取得写入权的事务发生竞争时，冻结会等待该事务提交或回滚。冻结成功后，后续受保护的账户写入返回 SQLSTATE `OA070`。
3. 核对恢复条件后，为新代际预配独立的 PostgreSQL 登录。调用 `activate` 时提供原冻结摘要、归属地区、数据路由政策版本、新登录名和激活证据的 SHA-256。激活将代际递增一次。相同的完整操作重试返回原代际，不重复登记。过时代际、不同冻结摘要、之前用过的登录、降低政策版本或未经迁移的归属地区变更都会被拒绝。
4. 将受保护的写请求路由到使用新登录的连接池。业务角色需要普通业务表的必要 DML 权限。它不得拥有这些表、触发器或受保护的 schema，也不得拥有修改或截断表、复制、绕过触发器或更改会话身份的特权。操作角色的权限应独立配置。业务数据库登录不接收变更归属的授权。

下列 psql 命令使用由操作者提供的变量。操作角色通过已有受控运维流程获得权限。已签发的证据摘要和变更代际可以在独立审计系统核对。

```sql
SELECT orange_authority.hold(:'owner', :'expected_epoch'::bigint, :'hold_sha256');
SELECT orange_authority.activate(:'owner', :'expected_epoch'::bigint, :'hold_sha256',
    :'home_domain', :'policy_version'::bigint, :'new_login', :'activation_sha256');
SELECT owner_id, state, home_domain, authority_epoch, policy_version, writer_login
FROM orange_authority.bindings WHERE owner_id=:'owner';
```

首次登记以代际 0 为起点。每次激活绑定 PostgreSQL 认证的会话登录名及角色 OID。即使旧连接执行 `SET ROLE`，写入检查仍使用原会话身份。持有过期快照的事务会收到 PostgreSQL 的序列化失败，恢复逻辑须重新检查原业务键及权限。

## 已覆盖的写入和契约

数据库保护钱包、预算根、报价、Job、幂等记录、账本交易、交易所属账户的复式分录，以及测试购买和退款订单。涉及钱包资金桶的分录还会核对该资金桶所属账户。购买方与供应方分属两个写入范围时，单方登录无法把消费或收益写到另一方账上。个人自动化密钥和 Worker 注册授权的签发受同一归属约束。冻结期间仍可记录已有授权的撤销。多个账户涉及同一交易时，事务须满足每个受保护账户的写入检查。

在已登记账户上签发的报价带有不可变的原代际记录。新 Job 须使用当前代际的报价。提交早先代际的未用报价会返回 HTTP 409 和 `QUOTE_AUTHORITY_CHANGED`。客户端应重新报价。写入者不匹配或账户已冻结时，Job API 返回 HTTP 503 和 `OWNER_AUTHORITY_UNAVAILABLE`。客户端可按原业务键查询此前是否已经提交。已创建 Job 的来源可以从 `orange_authority.job_origins` 关联 `orange_authority.transitions` 查询。接管后查询或按原键取得旧 Job 保留其原始归属。

这些检查作用于一条 PostgreSQL 历史上的账户写入。隔离旧物理主库与证明新存储是唯一写端仍由基础设施完成。数据跨区传输、工作区与日志驻留、供应商核对以及物理 GPU 回收各自需要独立验收。


## 查询归属

用户会话通过 `GET /api/v1/owners/{owner}/write-authority` 查询个人账户或当前所属组织的逻辑归属。所有有效团队成员均可读取路由元数据，包括只读成员。该接口不返回数据库登录名、地址、凭证或运维证据摘要。会话撤销返回 401，退出组织后再次查询返回 404。客户端按十进制字符串保存代际和政策版本。

`legacy` 表示该账户沿用单域部署。`fenced` 时应停止新写入，首次登记前的冻结记录暂时没有归属地区。已登记账户在冻结时仍保留上一次地区和政策版本。`active` 返回当前归属和代际。读到结果后写端仍可能切换，提交时仍须提供当前代际签发的有效报价。[查询契约](../../contracts/openapi/owner-authority.v1.json)

## 公共推理的处理地区

迁移 110 对已登记账户分别核对**用户同意的处理地区**和**可核验的实际接收方**。在账户冻结时写入下一版 `orange_authority.inference_policies`，记录归属地区、政策版本、部署环境、允许处理的地区集合以及用户同意见证的 SHA-256。每个版本只能写入一次。可用空集合明确关闭公共推理。没有对应政策的已登记账户也无法取得公共推理报价。原单域账户沿用已有报价和授权规则。升级时，之前已登记账户的旧尝试没有接收方证据绑定。迁移会将其 offered 或 started 状态转为 unknown 并追加审计事件，保留原余额、冻结、Job 和启动回执。操作方应按旧操作编号核对，完成清理后再分配资源。

可信操作方完成场地、经营主体及设备核验后，在 `orange_authority.processing_sites` 登记证据 UUID、节点、供应方账户、设备证书指纹、部署环境、处理地区、见证摘要和起止时间。公共 Worker 无权登记场地。网关通过 mTLS 领取控制会话后记录已检查地区路由的会话编号。旧网关会话需要重新连接支持该检查的网关。证据期限须同时覆盖计划截止时间和对应的设备证书有效期。

服务端筛选文本容量、签发执行计划和接受新 Job 时检查当前政策。明确同意境外处理的账户可以选择获准地区的合格设备。签发后的报价固定原审核证据。在设备更换所有者、证书、地区或环境，或原证据失效后，原报价无法通过另一个审核记录恢复。用户 API 返回 HTTP 409 和 `INFERENCE_ROUTE_UNAVAILABLE`，客户端须重新选择获准接收方并报价。查询已经提交的 Job 可沿用原业务键。

撤销设备审核时将原证据的 `revoked_at` 设为当前数据库时间。同一事务会将原接收方尚在 offered 或 started 的尝试记为 unknown，并为每个尝试追加一次撤销事件。即使网关此刻退出，原占用记录仍然可供核对。节点转移到其他经营主体或地区后再改回，也必须重新核验。派单、启动授权、续租和新的输入读取都会重新检查。已登记账户的公共推理输入只通过设备 mTLS 会话分段读取。网关会明确要求直接下载模式的 Worker 切换到已授权会话，每段仍需校验输入版本和摘要。普通拒绝、网络失败或协议错误会终止读取。旧 Worker 若不能识别此传输要求，会拒绝本次操作。激活操作会检查该账户此前已签发的 Worker 对象 URL。仍有未到期记录时，SQLSTATE `OA076` 保持账户冻结。到期后可用原操作参数重试。未经确认的执行保留占用，设备回收仍需受信清理回执。对象存储、平台工作区、日志和模型分发的驻留分别核验。

```sql
INSERT INTO orange_authority.inference_policies
    (owner_id,home_domain,policy_version,environment,allowed_domains,consent_sha256)
    VALUES (:'owner',:'home_domain',:'policy_version'::bigint,:'environment',
            :'allowed_domains'::text[],:'consent_sha256');

INSERT INTO orange_authority.processing_sites
    (evidence_id,node_id,provider_owner_id,certificate_sha256,environment,processing_domain,
     evidence_sha256,valid_from,valid_until)
    VALUES (:'evidence_id'::uuid,:'node',:'supplier',:'certificate_sha256',:'environment',
            :'processing_domain',:'site_sha256',:'valid_from'::timestamptz,:'valid_until'::timestamptz);

UPDATE orange_authority.processing_sites SET revoked_at=clock_timestamp()
 WHERE evidence_id=:'evidence_id'::uuid AND revoked_at IS NULL;
```


## 按个人或团队查询可用算力

使用 `GET /api/v1/owners/{owner}/text-prices` 查询当前账户允许的价格，使用 `GET /api/v1/owners/{owner}/text-capacity` 按地区、模型、预计输入量、输出上限和预算上限筛选候选节点。返回值中的 `authority` 与候选项取自同一 PostgreSQL 快照。代际和政策版本是十进制字符串。个人与团队采用各自政策。旧的 `/api/v1/text-prices` 和 `/api/v1/text-capacity` 继续提供个人账户视图。

并发查询以单次数据库快照为准。若读取已经开始，期间发生政策切换，该次结果的代际和候选仍属于同一版本。切换提交后开始的新查询使用新版本。若读取在等待成员资格时遇到并发撤权，服务端会在数据库确认事务已中止后有界重查，最终回复按重查时的会话和成员资格决定。

有效团队成员均可查看团队的采购元数据，包括财务与只读成员。查询不会生成报价、Job、资金冻结或内容访问权限。退出组织后，同一会话再次查询会被拒绝。提交时服务端仍会核对实际执行计划、接收方审核和当前预算授权。[团队市场查询契约](../../contracts/openapi/owner-market.v1.json)


需要按刚才查看的政策报价时，使用 `POST /api/v1/owners/{owner}/market-text-quotes`。将查询回复里的完整 `authority` 放入 `observed_authority`，同时传入原文本报价请求和地区、模型与价格上限。浏览资格、财务权限和写入授权分别校验。计量期间没有持有数据库事务。保存报价前服务端会在当前事务重新核对归属、代际和政策版本，并将其锁定到提交。若已切换则返回 HTTP 412 和 `OWNER_MARKET_AUTHORITY_CHANGED`，需重新查询后报价。

同一键与完全相同的已提交请求可取回原回执，即使该账户后来已经切换政策。改变观察值会改变请求摘要。首次请求已被拒绝且没有提交时，重新查询后可使用该键；已提交的键不能用于改变了条件的请求。旧报价继续受 Job 提交时的代际、接收方和冻结检查约束。此接口只提交报价。

## 分离迁移账户和服务账户

本地开发部署可先由迁移账户运行 `orange-user-api --migrate-development`。在 User API、开发 API、Worker 网关和云 Host 网关的监听进程环境中设置 `ORANGE_SERVICE_SCHEMA_MODE=verify`。进程启动时以一次只读查询核对全部已提交迁移的版本、成功标志和 SHA-384。缺项、多项、校验和变化或失败记录都会阻止监听。服务账户需要读取 `public._sqlx_migrations` 及各自业务权限。迁移历史的写入权限和业务 schema 的 CREATE 权限可以只交给迁移账户。未设置此变量的本地开发进程沿用自动迁移。

110 版服务先按该版本原有方式启动，再执行 111 迁移。已启动的旧实例继续使用既有账户端点。新报价路径须发送至 111 实例。新实例若连接了过期写入端，会返回 HTTP 503、`OWNER_AUTHORITY_UNAVAILABLE` 和 `query_original`。计量后政策切换则返回 412，客户端应重新读取账户归属。
