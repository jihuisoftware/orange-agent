# Codex 引擎开发预览

仅面向 Apple Silicon Mac 的源码开发环境。默认使用 Orange。Codex 预览支持独立的单轮文本回答，使用 Orange 已连接的本机模型。模型能力、上下文与输出上限沿用本机配置。

## 启用

1. 准备已核验的本机模型和配套 Flutter / Rust 工具链。当前验证版本为 `codex-cli 0.178.0-alpha.5`。在启动 Flutter 的终端设置 `ORANGE_CODEX_BIN` 为独立 CLI 的绝对路径，程序会核对 [SHA-256](../../../core/agent-adapter/src/codex.rs)。版本字符串相同但内容不同也会拒绝运行。
2. 在已有桌面开发启动命令中加入 `--dart-define=ORANGE_CODEX_PREVIEW=true`。例如在已配置工具环境的 `apps/desktop/apps/desktop` 下执行 `flutter run -d macos --no-pub --dart-define=ORANGE_CODEX_PREVIEW=true`。
3. 打开临时对话，选择本机，在新对话里开启“Codex 引擎预览”。每次只提交当前问题。引擎不接收对话历史、附件、工作区路径、长期记忆或其他设备的任务。切换设备或关闭会话会重置选择。失败不会自动重发或改用其他引擎。

## 当前边界

- Flutter 通过独立的 `codexLocalTurn` 入口提交问题。Rust 宿主核对本机模型、请求票据、取消状态与输出上限。原有 Orange 路径不需要安装 Codex。
- [适配器](../../../core/agent-adapter/src/)在独立临时目录使用 stdio 启动 Codex App Server，要求临时只读线程。子进程使用单独的配置，没有继承用户 API 密钥或日常 Codex 资料。App Server 的线程权限不能代替整个进程的操作系统隔离。
- 每次请求只允许一个临时回环 Responses 地址调用一次原有模型。网关核对问题后只使用 Orange 已准备的模型输入，不将 Codex 的环境上下文、工具定义或开发者指令传给模型。收到完整模型回复后才转换为文本事件。终态必须与线程、轮次及回答一致。此模式用于验证引擎协议，尚不具备 Codex 自主编程循环。
- 网关不返回工具调用，不处理提升权限请求。取消时中断当前轮次并关闭进程。没有开放项目写入、命令执行、远程算力、付费调用、持久线程或跨会话恢复。

## 本地验证

在仓库根目录使用锁定的工具链和已有 0.5B CPU 测试模型。开发检查脚本不下载 CLI 或权重。

```sh
export ORANGE_CODEX_BIN="$(command -v codex)"
cargo test --offline --locked -p orange-agent-adapter --lib
python3.12 -IB scripts/check_agent_adapter.py
cargo build --offline --locked -p orange-model-runtime --bin orange-model-host
CARGO_TARGET_DIR="$PWD/apps/desktop/target" rustup run 1.98.1 cargo build --offline --locked -p orange-desktop-bridge
python3.12 -B apps/desktop/scripts/check-chat.py --codex --runtime server/.local/model-runtime --model-host server/target/debug/orange-model-host
```

## 发行前

代码仓库不附带现有编辑器或其扩展中的二进制文件。正式内置前须独立选定并构建可分发的 [Codex 开源源码](https://github.com/openai/codex)，锁定构建产物，逐平台实测与签名。按实际分发内容附上 Apache 2.0、原始 NOTICE、修改说明及第三方许可，单独审核模型及服务条款。开发机 CLI 的通过记录不代表发行资格。

下一步先接入只读项目工具，复用 Orange 的工作区授权和撤权。允许写入前再核对单次审批、预算、执行回执与异常恢复。
