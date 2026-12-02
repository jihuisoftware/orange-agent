# 开发控制面告警值班手册

将 Admin 私有指标绑定到 `127.0.0.1:9411`，在同一主机运行 Prometheus。每个数据库选择一个采集目标。随包的 `monitoring/prometheus.local.yml` 每 15 秒采集一次并计算告警。当前阈值用于开发演练。值班角色由环境负责人指派，外部通知通道需要在目标部署单独配置。此配置可以从本地 Prometheus 的 `/alerts` 查看告警。

<a id="worker-lease"></a>
## 到期租约与未知执行

**负责角色为 Worker 运维。** `OrangeWorkerLeaseUncertain` 表示到期或结果未知的尝试持续存在至少两分钟。先在私有仪表盘核对两项计数，用 Worker 网关的脱敏 attempt 摘要定位最近的分配和回收状态。如同一节点持续失联，具有权限的值班员可通过 Admin 的 `node.quarantine` 隔离该节点，保留在途冻结。检查节点重新连接、旧租约被拒及回收回执后，再按平台流程恢复分配。非幂等的未知操作需要裁决。

<a id="reconciliation"></a>
## 未解决对账差异

**负责角色为账本运维。** `OrangeReconciliationOpen` 表示开发环境存在未解决 case 至少五分钟。使用具有 `cases.read` 的独立 Admin 会话读取 case 和活动历史，核对业务引用、账本凭据及该差异的来源。暂停受影响批次的人工支付或调账操作，保留原始分录。需补偿时走既有审批流程，获得终态凭据后复核余额及未解决 case 数量。

<a id="checkout"></a>
## 到期结账通知积压

**负责角色为支付运维。** `OrangeCheckoutBacklog` 在到期且尚无终态的开发结账事件持续五分钟时触发。核对处理器的运行状态、重试时间、入站通知去重键和账本分录。暂停人工重投，待确认幂等回执与依赖服务恢复后，由受管处理器按原事件继续。核对积压下降及同一结账只入账一次。

<a id="observer"></a>
## 控制面观测不可用

**负责角色为平台运维。** `OrangeControlObserverDown` 表示配置的采集目标持续一分钟抓取失败。核对本机 Admin 进程、独立监听端口、`/metrics/operations` 及业务端口的 `/livez`、`/readyz`。区分数据库不可达、查询超时、并发采集和服务退出。暂停依赖完整数据的发布或切换，恢复连接后复查就绪状态、采集时间及连续成功样本。未配置采集目标时此规则没有输入，验收环境应核对 Targets 页面中实际注册的目标数。

## 在开发环境复现

使用本平台的 `config/operations-prometheus.lock.json` 选取匹配操作系统与架构的发行文件。将原始压缩包保存到 `.local/operations-prometheus/upstream.tar.gz`，也可通过 `--tool-archive` 指定位置。检查程序先核对文件长度和完整 SHA-256，再在私有临时目录运行所需工具。

- `python3.12 scripts/check-operations-alerts.py` 运行 4 条规则的阈值、恢复和采集目标隔离用例。
- `python3.12 scripts/check-operations-alerts.py --live` 使用真实 Admin、PostgreSQL 与 Prometheus。它在专属临时库设置已知状态，等待告警触发，并验证消除积压之后告警清除。
- `python3.12 scripts/check-operations-alerts.py --incident-sources` 通过开发商户的账单扫描产生差异，向测试端点重复投递同一份签名通知，并在 mTLS 通道上丢弃尚未读取的启动回执。演练验证生产代码写入的差异 case、单一待处理通知、未知尝试和原冻结，再断开专属临时库。恢复后验证采集器重新可用，账本、工作队列和未解决事件保留原状。

后两个命令需要可用的本地开发数据库、已启动的开发身份环境、固定源码对应的本地平台归档或显式的 `--bin-directory`。每个命令只对自己创建的临时库实施断连。告警等待时间按交付规则实际经过，整轮通常需要数分钟。
