# 个人自动化密钥

个人账户页可以签发一种用途的只读密钥。钱包读者可获取个人余额，预算读者可逐页查询个人预算。用户 Web、Admin、Worker 和托管运行的现有会话各自使用原凭据。

客户端用安全随机数生成 UUIDv4 与 32 字节秘密值，组成 `oa1.<小写 UUIDv4>.<64 位小写十六进制秘密值>`。注册请求上传完整令牌 UTF-8 字节的 SHA-256 小写十六进制摘要。服务端保存摘要、权限、有效期及所属身份。开发自动化可通过下列接口核对结果。[OpenAPI 契约](../../contracts/openapi/account.v1.json)

| 请求 | 凭据和行为 |
|---|---|
| `PUT /api/v1/account/api-keys/{key}` | 有效用户会话、匹配的 Origin 与 CSRF，以及等于 key 的 Idempotency-Key。原键同参重试返回原登记的现有状态；首次提交时起算有效期。 |
| `GET /api/v1/account/api-keys?limit=25&after=…` | 用户会话，按 UUID 对本人密钥元数据分页。 |
| `DELETE /api/v1/account/api-keys/{key}` | 与登记相同的写权限。服务端持久保存撤销决定；撤销先到时也能阻止迟到的同身份登记。 |
| `GET /api/v1/automation/account/wallet` | Bearer 密钥，要求 wallet:read。 |
| `GET /api/v1/automation/account/budgets?limit=50&after=…` | Bearer 密钥，要求 budgets:read。 |

注册受众为 orange-personal-automation-v1，有效期范围为 60 秒至 30 天。读取使用数据库时钟，同时锁定相应密钥、用户及个人账户；返回前复查截止时间。用户停用、个人账户归属变更或账户受限会撤销已有密钥，账户恢复后须重新登记。浏览器登出只结束对应会话，自动化密钥按撤销或到期结束。密钥列表和登记回执只返回元数据。

发行流程中的原始令牌仅在发起客户端可见。响应丢失时可从同一页面重试原登记；已离开页面且未保存密钥时，在账户页按名称与标识撤销后重新创建。服务端保留签发和用户撤销的持久事件，事件载荷仅含用途或撤销原因。

### 原子换发

`PUT /api/v1/account/api-keys/{previous}/replacements/{key}` 使用用户会话，并以新的 key 作为 Idempotency-Key。提交成功时，新密钥生效与旧密钥撤销在同一数据库事务中完成。原密钥必须属于当前个人账户、仍然有效，且其读取权限与新密钥相同。一个原编号只能产生一个后继。回执丢失后重试相同的两个编号及登记摘要即可核对原结果。

提前撤回新编号会阻止迟到的换发，此时原密钥维持原状态。临时数据库故障同样会回滚整组写入。成功换发后，后继密钥可通过自己的编号独立撤销。

持有 `budgets:read` 的个人密钥可读取 `GET /api/v1/automation/account/budgets/{root}/closure`。服务从密钥确定个人所有者，按预算编号查询当前状态、在途作业数、已消费和冻结微积分，并在返回前复查有效期和撤销状态。团队预算和其他人的预算不可通过这条路由读取。变更预算仍需要用户会话和 CSRF。

### 个人供给收益明细

用个人会话在 `/api/v1/account/earnings-keys` 查看供给收益密钥。登记使用 `PUT /api/v1/account/earnings-keys/{key}`，替换和撤销沿用同一资源的 `/{previous}/replacements/{key}` 与 `DELETE /{key}`。写请求携带原用户会话、Origin、CSRF 与标识一致的 Idempotency-Key。客户端生成 `oe1.<UUIDv4>.<64位小写十六进制随机数>`，只向登记端点提交完整凭据的 SHA-256、标签、有效期、`scope=earnings:read` 和 `audience=orange-provider-income-v1`。钱包、预算和收益凭据各自独立。旧服务和旧客户端继续查询原密钥清单。

持有收益密钥的客户端可分页读取 `GET /api/v1/automation/account/earnings?limit=25`，使用回复的 `next_cursor` 作为下一页的 `after`。返回每笔结算的 Job 标识、微积分、可审核时间和状态。撤销、过期、停用或个人账户变更后读请求失效。迁移 112 的运行角色需要 `public.provider_income_keys` 上的 SELECT、INSERT 和 UPDATE 权限。历史收益、支付、提现和团队账户的写入使用各自原有权限。[接口契约](../../contracts/openapi/account.v1.json)
