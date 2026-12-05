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
