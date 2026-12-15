# 本机扩展联调

产品入口与限制见 [个人预览](studio-preview.md)。开发时运行 `scripts/Orange-Tools.command`，示例在 `examples/tools`。桌面不会启动进程，也不将外部程序加载进自身地址空间。

## 复测

沿用桌面工程的固定 Flutter、Rust 和 Python 3.12 环境，先用 `cargo build --locked --offline -p orange-desktop-bridge` 构建本机库。使用临时目录和独立环境，以下命令从桌面项目根目录运行。将 SERVER 指向已有模型运行目录所在的服务端仓库，将 MODEL_HOST 指向已构建的个人模型服务。只选已安装的 0.5B 测试模型。

```sh
set -eu
scratch="$(mktemp -d)"
python3.12 -I -m venv "$scratch/sdk"
"$scratch/sdk/bin/python" -I -m pip --isolated install --only-binary=:all: --no-cache-dir --index-url https://pypi.org/simple -r scripts/mcp-interop.requirements.txt
python3.12 -B scripts/check-chat.py --extensions --sdk-python "$scratch/sdk/bin/python" \
  --runtime "$SERVER/.local/model-runtime" --model-host "$MODEL_HOST"
swiftc -module-cache-path "$scratch/swift" apps/desktop/macos/Runner/PersonalAttachment.swift \
  scripts/check-personal-attachment.swift -o "$scratch/files"
"$scratch/files"
```

验收安装包时另传 `--bridge "$APP/Contents/Frameworks/orange_desktop_bridge.framework/orange_desktop_bridge"`，其中 APP 为应用包目录。联网安装仅用于准备独立 SDK 互操作测试。省略 --sdk-python 只测随附服务、故障注入及界面，不可计为独立 SDK 联测。生产工具脚本仅需 Python 标准库。完成后可以清除本次创建的临时目录。

## 观察点

- MCP_DRAFT 与 MCP_UI 必须实际调用模型和回环服务。MCP_DATA 覆盖结构化字段和文件内容。MCP_INTEROP 仅在独立 SDK 服务通过时产生，服务端需观察到会话 DELETE。
- MCP_FAULTS 使用本地故障服务。检查描述漂移、错误结构、响应丢失、执行中撤权。MCP_RESTART 用第二个桌面测试进程核对未知状态不重放。SQLite 先按当前启用版本预记 unknown，再发送一次工具调用。结果也按同一版本原子提交。执行中撤权无法取消已经送达的外部效果。
- 协议范围见 [传输](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)、[初始化](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) 和 [工具](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)。只使用受限工具子集。输入附件为单个 media_base64 字段，需声明 type 为 string、contentEncoding 为 base64、contentMediaType 为 image/png 或 audio/wav。不会向服务传递路径。
