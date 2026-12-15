# V0.3 自有设备

本机对话继续使用“本地会话”。额外的“自有设备推理”面板用于把单条问题明确发给自己管理的节点。账户余额、报价、积分、市场队列和工作区授权均不参与。

1. 在节点端启动前台程序，指定个人私有目录，首次配对时开启 `--pair`。保持配对文件私密。仅在同一用户控制的设备上使用。
2. 展开“自有设备推理”，粘贴一次性的 `pair.json`。先点“本机核对配对信息”，将指纹与节点控制台显示的值逐字核对，确认地址无误后点“确认联网配对”。配对授权 10 分钟后失效，当前预览两分钟后失效。
3. 选中设备，输入问题，核对原文、目标设备和用途后再批准。文本不超过 3000 个 UTF-8 字节。一次批准只授权一次推理，不附加本机文件、记忆和聊天历史。点击“查询原任务”读取状态与回答。应用失去焦点后需再次选择和查询。
4. 断开连接或重启后，在原设备下按原编号查询。不要再次提交问题。取消以设备回执为准。已完成的回答可单独删除，撤销配对会令凭据失效并清除关联回答。配对凭据只保存在当前系统用户的应用私有目录。尚未核对时请勿把设备状态视作已撤销。

## 单机联调

协议来自 `config/owned-node.lock.json` 中固定的服务端提交，构建只用仓库内快照。先在服务端编译 `orange-personal-node`，再在桌面端使用已锁定的 Rust 和 Flutter 工具链。以下两个命令分别走桌面 API 和 Flutter 组件。均启动独立的临时节点，监听 127.0.0.1，真实 0.5B 推理，无需运行账户服务。

```sh
cargo build --locked --offline -p orange-desktop-bridge --lib --example owned-node-acceptance
python3.12 -B scripts/check-owned-node.py --node "$NODE_BINARY" --runtime "$MODEL_RUNTIME"
python3.12 -B scripts/check-owned-node.py --node "$NODE_BINARY" --runtime "$MODEL_RUNTIME" --flutter
```

以上是同机回环验证，不能替代真实 Windows、GPU 和跨机网络测试。

设备详情显示 CPU 或 NVIDIA GPU。收到的配对信息、实际服务端响应和每次发送的问题都必须对应原执行后端。切换处理设备需重新确认。服务端可用同一系统账户执行 `orange-personal-node --control <状态目录> status`，核对客户端编号后执行 `revoke <客户端编号>`。节点主动撤销后，点击“联网核对设备”清除失效的本机凭据。此版本没有远程 GPU 真机或多机验收。

## 计划任务 V2

配对和单次问答沿用 V1 协议。计划接口独立锁定在 config/owned-run.lock.json。操作说明见[桌面预览](studio-preview.md)。执行计划不需要打开桌面模型。客户端批准后仅提交一次，在请求前持久化任务编号与摘要，断线、切后台或重开后只同步原任务，不自动发送提示词。

桌面验收运行 `python3.12 -B scripts/check-owned-runs.py --node <本机节点> --runtime <本机0.5B目录>`。如使用已授权的独立临时 GPU 节点，改用 `--pair <专用配对文件> --device <核对过的指纹> --endpoint <核对过的私有地址>`，测试结束会撤销专用配对。可选 `--bridge` 指向同版应用包内的桥接库。不要传递日常使用的配对文件。

## V3 远端副本与验收

协议和无系统导入的统计程序固定在 config/owned-workspace.lock.json。桌面不读取相邻仓库。运行 scripts/verify-owned-node.py 核对三个版本。使用 scripts/check-owned-runs.py 的 --workspace 选项和独立临时节点验收。第一次进程只批准上传，第二次进程先重新取得目录授权，再核对并批准执行。CLI 支持显式选择自己的模块。不同配对之间不共享文件和执行记录。

### 可选 Rust 项目测试

构建 23 将 `5350940` 的 V3 协议快照和独立的 Linux KVM 镜像摘要锁在桌面仓库。Rust 预览入口显式加入 src/lib.rs、模块清单和最早执行时间，不会把普通统计任务升级为编译任务。镜像不匹配、节点未开启 Rust 或设备拒绝时不发送文件。上传资格与执行资格单独核对。同步前重新检查原目录授权和所有源码。工作区历史不返回文件内容、路径清单或诊断，只有重新核对成功后才能显示结果。completed 表示收到了报告，另行核对 testVerdict 与诊断明细。输入、授权变化时收起报告。

`scripts/check-rust-workspace.py` 使用已验证的 Linux 开发包和隔离测试数据，要求既有的所有者 SSH 连接和临时目录。参数为 --socket 本机复用套接字、--host 目标别名、--remote 远端临时测试包根、--package 本地锁定归档、--bridge 匹配的桥接库，以及 --case（passed、compile_error、test_failed 或 incomplete）。Linux 端需事先完成离线镜像构建。每个案例启动三个独立 Flutter 测试进程，执行期间关闭工作区的临时回环转发，管理连接保留。仅在自己的测试设备上运行，避免使用日常配对信息。

### 可选 Cargo 多包模式

构建 25 将个人节点 `1bbb82f` 的协议和目录规则固定在 config/owned-workspace.lock.json。预览在授权目录内进行，不联网。层摘要与节点身份共同绑定上传和执行批准。成员集合按每次新扫描复核，重开需重获原目录授权。仅同步结果时读入诊断，历史不保存文件路径清单和日志的显示副本。结果附加的退出状态与每个测试汇总相互核对，零测试和跳过测试单独标明。使用与单库同一验收入口，附加 --cargo。passed 用例还需 --runner 指向配套 Orange-Project.command，--runtime 指向已有 0.5B Coder 所在的本机测试目录。仅在独立测试状态运行。
