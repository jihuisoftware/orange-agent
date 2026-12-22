# 个人交付复核

仅适用于本机开发试点的赠送测试积分。需个人用户 API 迁移 140 和匹配的桌面客户端。首次部署使用独立空库。迁移已有试点前先备份，暂停入口和派单，核对原版本和迁移摘要。已实测从个人服务提交 6ab6945 的空试点数据库和独立旧授权升级，未覆盖生产存量数据。

## 操作

1. 申请人在个人远程文本订单交付后打开费用与交付凭证，用原下单授权发起费用、交付或质量复核。每笔订单只有一个复核编号。费用核算无误时仍可直接在原订单接受结果。旧客户端不能完整识别双边结案状态。
2. 双方分别在自己的“个人账户 → 个人供给设备 → 交付复核”打开系统浏览器，核对用途和配对编号，完成一次性授权。仅支持开发环境。下单授权、账单只读授权和设备管理授权都不能代替此步骤。
3. 核对编号、计量、冻结上限、原结算和价格版本。供给方可选择维持交付说明或确认存在问题。提交前需要确认。申请人查看答复后，可以同意结案或保留异议。双方的决定各写入一次，不能修改。意见不一致时保留记录，申请人仍可在原订单撤回。未答复、争议未决时不会自动结案。服务中断后先刷新，不能根据超时推断失败。
4. 计量不匹配时禁止同意结案。试点运行报告中的 unmatched_receipts 是已交付凭证不一致或未交付存在异常收费的次数。resolved_reviews 仅统计已达成一致的双边复核。contested_reviews 统计保留异议且未撤回的复核。核对未通过时保留原数据并暂停试点。未实现独立仲裁、自动退款或资金调整。结案与收益释放分开，既有审批规则不变。
5. 使用后断开授权。不会传输原始问题、模型回复或对方账户标识。设备下架不会抹去已经发生的交付或其复核依据。

## 契约及一致性

见 [OpenAPI](../contracts/openapi/personal-delivery-reviews.v1.json)。独立配对使用 delivery:review，密钥前缀 od1.。GET 每页最多 12 条，游标为末条复核编号。页面的 user_id 和 owner_id 仅属于当前登录者。按票据、角色和当前状态核对摘要。摘要为 SHA-256，对输入先写入 UTF-8 字符串 personal.delivery-review.v1 以及一个零字节，再写入移除 basis 后按键排序、无多余空白的 JSON 字节。摘要用于核对读写版本，不能代替用户授权。

提交必须显式 confirmed=true，Idempotency-Key 与 ticket 一致。服务端先检查个人授权，再锁定原订单，重读状态和摘要。相同决定与原摘要重试返回最新状态，变更决定或使用过期摘要返回冲突。一次提交只变更复核记录。历史结算核对包括两项独立向上取整的费用、平台费、供给方待确认收益、用量与结果提交摘要、八条赠送积分结算分录及总和。待确认收益反映原始入账，不代表当前可用余额。

## 本机复测

在服务端工作树中使用锁定 Rust、Python 3.12、独立本地 PostgreSQL 开发环境和已缓存的 0.5B 模型。ENV_DIR 包含私有 database-url、identity/user-config.json 和 model-runtime。DESKTOP 是显式指定的桌面源码目录，BRIDGE 是与它配套的实际桥接库。不得指向生产环境或其他人使用的数据库。

```sh
python3.12 -B scripts/check-personal-order.py --environment "$ENV_DIR" --trial
python3.12 -B scripts/check-personal-order.py --environment "$ENV_DIR" --trial --dialogue quality
python3.12 -B scripts/check-personal-order.py --environment "$ENV_DIR" --trial --dialogue delivery
python3.12 -B scripts/check-personal-order.py --environment "$ENV_DIR" --trial --dialogue quality --review-desktop "$DESKTOP" --review-bridge "$BRIDGE"
python3.12 -B scripts/check-review-upgrade.py --previous "$USER_API_139" --candidate "$USER_API_140" --database-url-file "$ENV_DIR/database-url"
```

桌面测试在 macOS 本机 43122 临时提供 HTTPS，仅在专用数据库生成用户会话和待确认配对。系统浏览器交接由测试通道代替。确认配对、桌面操作、读取与撤销使用真实接口。实际 OIDC 操作、独立用户试点、独立设备和打包后验收仍需另测。
