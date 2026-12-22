# 模型能力与模板版本

已认证的用户可通过 `GET /api/v1/model-manifests/{version}/capabilities` 读取随服务发行的模型能力。离线命令 `orange-model-manifest capabilities VERSION` 输出同一回执。`verify-capabilities VERSION` 接收标准输入，并按本机固定发布内容核对来源和字段。读取该接口不会新增执行配置、报价或作业。

回执的 `manifest_sha256` 绑定原始模型、源修订、制品、运行时和计价属性。`capability_sha256` 绑定能力描述的版本化规范输出。模型名相同的另一份清单或自报摘要不能继承原能力。MP-04 表示租约作业的接口形态，每次提交仍需有效报价和可用的审核执行配置。

| 参考接口 | 提供给调用方的信息 |
|---|---|
| MP-01 Responses 与 MP-02 Chat Completions | SSE 参数分片的关联方式、工具 JSON Schema、消息数和输出上限、可选的最终原生 usage、丢弃未提交输出的取消语义 |
| MP-03 Embeddings | 有序整批返回，输入批量、每段 token 上限和向量维数来自固定模型接口，整批令牌统计随结果核对 |
| MP-04 Orange Inference | 各模态的不可变作业交付、版本化计量回执、执行端确认取消和对已审核执行配置的要求 |

Qwen 本地 0.5B 模型使用 GGUF 内置 Jinja 模板。能力回执同时记录权重摘要、实际元数据键、UTF-8 字节数和模板 SHA-256。工具 `scripts/check-model-template-pin.py --model PATH` 对同一已打开文件先核对锁定权重，再有界读取元数据。其他三份参考模型使用各自固定的输入接口和运行时，`chat_template` 为空。当前主机的真实推理认证、外部 Worker 可用性和硬件容量继续由各自的实测记录说明。
