# 常用外部模型

## 配置、保存与发送

在「项目与会话」选择常用外部模型，输入问题并点击发送即可。服务商会收到本轮文字和已选历史，可能计费。点输入框下方的调节图标可关闭连续对话。停止等待不保证服务商停止处理或计费，未知结果不会自动重试。已保存文本目标的步骤和一次性临时接口仍使用独立确认。

Mac 将提供商地址、协议、模型、默认选择和 API Key 加密存入应用支持目录的 `OrangeAgent/external-models.sqlite`。钥匙串仅保留本机加密用的随机密钥。首次读取时自动迁移旧配置，事务提交并验证能够解密后清理旧项。旧模型缺少目录信息时，首次使用会补齐一次。数据库文件不能单独移到另一台设备使用。

应用按个人资料在内存中复用配置。常用模型的普通聊天不逐次读配置数据库或拉取目录。修改和删除先写数据库，写入成功后立即替换内存中的配置。删除提供商不会清空历史回答，也不会撤回已发出的请求。

## 输出额度

在「项目与会话 → 模型 → 管理常用外部模型」添加或编辑提供商，选择「使用各模型上限（默认）」。重新读取目录并保存后，同一提供商下不同模型可有各自的上限。切换凭据或地址仍会解除旧绑定。

- 已保存的旧版 512 顶格配置自动采用模型预设。更低的旧配置和新版明确设置的限额继续生效。旧会话保留原轮次设置，点输入框下方的调节图标可切换为「使用模型上限」或指定数值。
- 目录中有 `max_output_tokens` 或 `max_completion_tokens` 时，客户端采用有效声明中的较小值。另有 `context_length` 时输出必须小于上下文。实际可用量还受输入、思考、服务商策略及费用限制。日常聊天使用已保存的模型信息。服务商更改了模型或额度时，点铅笔重新读取并保存。
- 以下是没有输出声明时的客户端参考值，1K 按 1024 计算。借用同一模型名的其他服务未必兑现这些数值。表中部分行是保守配置，覆盖范围见 [Rust 预设](../crates/desktop-bridge/src/host/gateway/limits.rs)。客户端只按已知名称匹配，不把未知后缀视为同一版本。
- 如需限制费用，请另在服务商处配置金额预算。此处只限制单次输出。重复发送可能产生新费用。

| 模型示例 | 聊天默认上限（参考） | 参考依据 |
|---|---:|---|
| DeepSeek V4.1 Flash、V4 Pro | 384K | [DeepSeek 模型规格](https://api-docs.deepseek.com/quick_start/pricing/)，第三方别名沿用同系列参考值 |
| GLM-5、GLM-4.7、gpt-oss 20B / 120B | 128K | [GLM-5](https://docs.z.ai/guides/llm/glm-5)、[GLM-4.7](https://docs.z.ai/guides/llm/glm-4.7)、[gpt-oss](https://platform.openai.com/docs/models/gpt-oss-120b) |
| GLM-4.5 | 96K | [GLM-4.5](https://docs.z.ai/guides/llm/glm-4.5) |
| Qwen3.5 / 3.6 35B-A3B | 64K | [百炼 3.5](https://help.aliyun.com/zh/model-studio/qwen3-5-35b-a3b)、[百炼 3.6](https://help.aliyun.com/zh/model-studio/qwen3-6-35b-a3b) |
| MiniMax M2.5、DeepSeek R1、Qwen3 32B | 32K | [百炼 M2.5](https://help.aliyun.com/zh/model-studio/minimax-m2-5)、[R1 评测长度](https://huggingface.co/deepseek-ai/DeepSeek-R1)、[Qwen 推荐输出](https://huggingface.co/Qwen/Qwen3-32B) |
| Kimi K2.5、Qwen3 8B / 14B | 16K | [百炼 Kimi K2.5](https://help.aliyun.com/zh/model-studio/kimi-k2-5)，Qwen 小模型使用应用预设 |
| Llama 3.1 / 3.3 Instruct、Qwen2.5 Instruct、DeepSeek V3 | 8K | 应用预设 |
| 其他未识别模型 | 4K | 无声明时保守处理 |

新会话和临时 HTTPS 问答默认使用所选模型的有效输出上限。若提供商配置了更低的手动上限，取两者中的较小值。可在输入框下方调低本轮额度。上限决定最多能生成多少，不要求模型生成到该长度。只对外部 HTTPS 文本问答和已保存的文本目标生效。文本目标单步最多 8192 tokens，最长 32768 字节。会话问题与所选历史合计仍限 3000 UTF-8 字节，单条外部回答最多 2 MiB，响应体最多 8 MiB，单份会话备份仍限 2 MiB。后台、工具和自有设备保留各自的授权与限制。

Moyu 兼容处理只匹配 `https://www.moyu.cn` 的 Chat Completions、目录中的两个 Flash 名称及已核实的返回标识 `deepseek-v4-1-flash-261017`。其他来源、其他模型或版本仍需明确核对。
