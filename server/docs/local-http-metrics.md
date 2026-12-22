# 本机 HTTP 指标

orange-user-api、orange-admin-api 和开发用 orange-api 可在独立回环端口提供 Prometheus 拉取端点。启动对应进程前设置 `ORANGE_METRICS_BIND=127.0.0.1:9411`，随后访问该端口的 `/metrics`。同机多个 API 分别配置端口。省略变量时，API 保持原有启动路径。非法值、通配地址或已被占用的端口会导致启动失败。指标端口只提供本地进程级统计，具备主机访问权限的其他进程也可读取。

| 指标 | 定义 |
|---|---|
| orange_http_responses_total | 响应头已生成的请求数，按 API 角色、有限的 HTTP 方法集和状态码类别累计。 |
| orange_http_response_duration_seconds | 请求进入路由至响应头生成的时间，以秒计。长流后续传输时间另计。 |
| orange_http_active | 正等待响应头的请求数，按 API 角色统计。客户端取消时释放计数。 |

所有 API 实例独立持有注册表和 SDK provider。指标采集不会读取请求体、文件名、路径参数、查询参数、凭据或外部传入的标签。静态标签限制了时间序列的数量。重启会重置进程指标。扣款和管理员决策仍由账本及审计记录证明。

OpenTelemetry API、SDK 和 Prometheus 导出器固定为 0.33.1，Prometheus Rust 客户端固定为 0.14.0。四项均使用 Apache-2.0 许可证，注册表源码和校验值以 Cargo.lock 为准。[上游导出器发行记录](https://github.com/open-telemetry/opentelemetry-rust/blob/main/opentelemetry-prometheus/CHANGELOG.md)

在服务端执行 `python3.12 scripts/check-http-observability.py` 可构建并启动三个真实 API，分别核验公开路由、指标端口和脱敏。开发身份配置与测试库可通过 `--private-dir` 指定。分布式追踪、外部采集器、告警响应和生产容量另有验收。

### 控制面运行状态

为 Admin 配置独立的回环指标监听器后，采集器可访问该监听器的 `/metrics/operations`。使用部署角色清单时，将 `metrics_bind` 填在 `admin-api` 角色下。业务 API 端口和用户 API 的指标端口均不提供这一汇总。

每次采集使用一个只读事务的一致语句快照，最多占用一个数据库连接。数据库查询时限 1.5 秒，包含连接池等待的总时限为 2 秒。并发超额、数据库不可用或查询失败返回 503 和 `Retry-After: 1`。没有相应记录时，数量为零，最老冻结与最老待发事件的年龄省略。多台 Admin 读取同一个数据库时按数据库维度选择一个采集目标，避免重复加总。

指标只导出固定名称和数值。未知尝试单独计数，到期租约使用尝试记录中的最新续期截止时间。冻结年龄来自原始预留流水；支付积压只统计已到处理时间、尚无终态的开发结账通知。作业号、节点号、用户、请求路径、输入文本、业务引用和币种均不会成为标签。[计量字典](../contracts/registry/platform-operations-metrics.v1.json)

Worker 可在自己的私有配置中设置 `report_text_latency: true`。通过验证并确认回收的本机文本生成在 `execution_stopped.stream_timing` 里提供 `first_visible_text_us` 与 `complete_us`。两者都从已完成输入预检后的流式请求发出时起，用单调时钟测量。首项取第一个含有效非空助手文本的传输块到达时间；只有工具调用时省略。模型加载、输入预检、设备内部首 token 计算耗时、账本计量和最终用户网络时延各有独立口径。默认关闭时原生命周期记录的字段不变。成本覆盖与供应商价格仍以独立的成本凭据报告为准。[成本数据来源](market-metrics/events.md)

### 查看当前积压

在 Admin 的指标监听地址打开 `/operations`。例如本机配置了 `127.0.0.1:9411` 时，可打开 `http://127.0.0.1:9411/operations`。页面从同一只读快照展示九项指标。点击「Refresh snapshot」可重新读取。年龄以秒表示，队列为空时显示「No pending items」。数据库不可用时请求返回 503，此时无法判断队列长度。

页面与采集器共享同一并发上限。它仅需本机样式表，浏览器无需脚本、外部字体或账户凭证。同机其他进程可以读取这些汇总值。开发运维人员可另行使用脱敏日志中的 job、attempt 与 reservation 摘要核对单次分配。[请求关联说明](engineering/api-configuration-diagnostics.md)
