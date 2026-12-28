# 本机扩展联调

产品入口与限制见 [个人预览](studio-preview.md)。开发时运行 `scripts/Orange-Tools.command`，示例在 `examples/tools`。桌面不会启动进程，也不将外部程序加载进自身地址空间。

## 从个人会话创建工作流

在工作台输入「先统计字数，再检查 CSV 表头和空值」，点任务预览中的「编排工作流」。也可以从项目工具点「工作流」。预览先在本机核对已安装插件的启用状态、只读声明、输入规则和配对状态，不探测服务是否在线。缺少插件或同名来源不唯一时会显示原因。核对并确认调整后的步骤，才能继续。聊天和文件不会自动填入资料框。

手动提供最多 16,000 字节的同一份文本。每次计划使用 1–4 个不同的、已启用的单文本字段插件。核对服务、端口、版本摘要和每步参数后逐项勾选，点执行。只读等标记是插件声明，使用前仍需信任该服务。如需摘要，选择已启用的纯文本 Skill，看到最后一个插件的输出后单独批准本机模型处理一次，最多输出 256 个 token。

只勾选前几步可中途暂停。重开原会话，点击插件工作流进度，或从「任务进度 → 继续已有任务」展开原编号，点「继续未派发的步骤」，重新填写原资料。失焦、关闭或超时会清除临时内容。结果未确认时核对原编号，禁止重放。已完成的计划可复用步骤，需另填资料、重新授权。

最后一步插件已完成但还未开始本机摘要时，新工作流会为不超过 2900 字节的非空文本结果保留校验值。原文、参数、临时批准和模型回答不会据此恢复。打开「提供原结果，继续本机摘要」，粘贴当时保留的准确文本，点「仅核对原结果」。换行、空格、插件版本、模板和会话授权都要匹配。核对不会重跑插件或调用模型。确认后可单独批准一次本机摘要，仍受模板和输入长度限制。原结果丢失或旧记录没有校验值时，可以结束后续步骤。

本机验收用 `python3.12 -B scripts/check-studio-tools.py --flows`。它使用临时个人资料、回环 Orange Tools 和合成输入，不加载模型。

在记录中选「调整未派发步骤」可替换、删减或重新排序。插件明确报错后，可以跳过失败项，核对仍可用的后续步骤。失败也占用一次调用，已完成的步骤和失败回执都会保留。保存调整不执行，新计划仍需原资料和逐项批准。结果未确认时不能调整或重试。摘要默认使用 Orange，已启用 Codex 预览时可仅为本次摘要选择 Codex。

## 配对和回退

- 只在用户终端启动配套服务。临时回环 HTTP 端口仅提供公开的 DER 证书。桌面在核对配对码内的 SHA-256 后，使用该证书作为唯一信任根，验证 127.0.0.1 的 TLS 证书。请求不跟随跳转、不走代理、不自动重试。配对码含 192 位随机秘密，过期时间为 180 秒。HTTPS /pair 仅可兑换一次，成功后作废。令牌只在配套进程和 Rust 客户端内存中使用，/check 不续期，/revoke 成功后进程退出。终端和剪贴板仍可能保留用户复制的一次性配对码。
- 本机工具共用一次配对，每个插件独立开关，每次调用单独预览批准。凭据不写入 SQLite。已配对注册记录位于独立表，旧 HTTP 客户端看不到。旧版普通工具不会自动获得新会话。撤销时先清除本机权限，取消等待，再请求服务撤销。未确认时手动结束配套进程。临时证书私钥使用权限受限的临时目录，TLS 加载后清除。无法防御已控制本机用户会话的进程。
- 可运行 `python3.12 -I -B scripts/test-tools-pairing.py -v` 验证真实回环 TLS 和拒绝规则。下方 --extensions 另通过伪终端启动配套程序，以仅本机可读的管道传递一次性码，测试配对、旧批准、同端口重启、撤销与持久化检查。

## 复测

沿用桌面工程的固定 Flutter、Rust 和 Python 3.12 环境，先用 `cargo build --locked --offline -p orange-desktop-bridge` 构建本机库。使用临时目录和独立环境，以下命令从桌面项目根目录运行。将 SERVER 指向已有模型运行目录所在的服务端仓库，将 MODEL_HOST 指向已构建的个人模型服务。只选已安装的 0.5B 测试模型。

```sh
set -eu
scratch="$(mktemp -d)"
python3.12 -I -m venv "$scratch/sdk"
"$scratch/sdk/bin/python" -I -m pip --isolated install --only-binary=:all: --no-cache-dir --index-url https://pypi.org/simple -r scripts/mcp-interop.requirements.txt
python3.12 -B scripts/check-chat.py --extensions --sdk-python "$scratch/sdk/bin/python" \
  --runtime "$SERVER/.local/model-runtime" --model-host "$MODEL_HOST"
swiftc -module-cache-path "$scratch/swift" apps/desktop/macos/Runner/{PersonalAttachment,OfficeReader}.swift \
  scripts/check-personal-attachment.swift -o "$scratch/files"
"$scratch/files"
```

验收安装包时另传 `--bridge "$APP/Contents/Frameworks/orange_desktop_bridge.framework/orange_desktop_bridge"`，其中 APP 为应用包目录。联网安装仅用于准备独立 SDK 互操作测试。省略 --sdk-python 只测随附服务、故障注入及界面，不可计为独立 SDK 联测。生产工具脚本仅需 Python 标准库。完成后可以清除本次创建的临时目录。

## 观察点

- MCP_DRAFT 与 MCP_UI 必须实际调用模型和回环服务。MCP_DATA 覆盖结构化字段和文件内容。MCP_INTEROP 仅在独立 SDK 服务通过时产生，服务端需观察到会话 DELETE。
- MCP_FAULTS 使用本地故障服务。检查描述漂移、错误结构、响应丢失、执行中撤权。MCP_RESTART 用第二个桌面测试进程核对未知状态不重放。SQLite 先按当前启用版本预记 unknown，再发送一次工具调用。结果也按同一版本原子提交。执行中撤权无法取消已经送达的外部效果。
- 协议范围见 [传输](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)、[初始化](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) 和 [工具](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)。只使用受限工具子集。输入附件为单个 media_base64 字段，需声明 type 为 string、contentEncoding 为 base64、contentMediaType 为 image/png 或 audio/wav。不会向服务传递路径。

更换 MCP 工具时，界面会标记读写声明、媒体输入、参数与结果结构、协议、相同版本号但摘要变化及数字版本回退。遇到这些变更须核对后才能替换，替换后保持停用。只读声明是服务提示，不能代替每次调用授权。
