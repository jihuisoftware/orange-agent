# Orange Network · 个人设备验证

本机隔离试验，支持 macOS / Unix。SDK 和协议位于 `crates/orange-network` 与 `crates/orange-network-protocol`。本例不需要账户、现有应用数据或在线服务。首次构建需具备 Cargo.lock 对应的依赖和个人节点构建环境。

从服务端仓库根目录执行

```sh
cargo test --offline --locked -p orange-network-protocol -p orange-network -p network-coordinator -p network-relay --tests
cargo build --offline --locked -p network-coordinator -p network-relay --bins
cargo build --offline --locked -p network-coordinator --example owned-link
cargo build --offline --locked -p orange-worker --bin orange-personal-node
python3.12 -B scripts/check-network.py --runtime "$MODEL_RUNTIME"
```

`MODEL_RUNTIME` 指向本机已有且符合锁文件的 CPU 0.5B 运行包。脚本独立创建测试密钥和本机节点，只发送合成文本。退出码 77 表示可用内存不足，未进行模型验证。

- 测试启动独立协调、专属中继和节点进程。仅三个预登记的端点可接入该中继。两端分别确认完整绑定，节点上线后才能申请操作许可。控制面仅处理身份、租期、操作类型和带随机值的请求摘要。
- 节点必须在线领取绑定到请求和会话的一次许可，验证后才进入业务处理器。连接中断后按原任务号只读查询。网络撤权与删除原 LAN 配对分开。执行中任务不因网络撤权被当作已取消。
- `owned-link` 是使用本地专用配对的验证适配器，调用固定的回环 HTTPS v1 接口。仅在测试中以文件传递专用凭据，切勿复制已有用户的密钥。手动调用时用仅本人可读写的目录并核对对端公钥。
- 当前中继仅监听 127.0.0.1，限定时长、流量速率和固定三端组。用 `network-coordinator managed DIR BINDING_JSON SECONDS` 启动同进程专属中继。仅允许原绑定，协调层提交撤权后立即禁止新领取，监视器每 200 毫秒核对授权，保留 350 毫秒回执时间后关闭中继。单独启动的中继无此联动，只用于独立传输试验。禁止将此试验配置直接公开。直连已在回环和两台同一局域网内的机器验证。未证明 NAT 穿透、跨网中继、签名应用内传输或跨设备撤销时延。

## 两台测试机

`ZIG_BIN` 指向已验证的 Zig 0.14.1，安装 Rust 1.97.1 的 x86_64-unknown-linux-musl 目标。下列用例仅适用于已核准的 Ubuntu 构建 101、固定 GPU 和 9B 权重，使用已认证的 SSH 控制连接。Linux 临时目录会在退出时清理。

```sh
scripts/build-network-linux.sh "$NEW_OUTPUT_DIRECTORY"
python3.12 -B scripts/check-network-ubuntu.py --host "$TEST_HOST" --socket "$CONTROL_SOCKET" --linux "$NEW_OUTPUT_DIRECTORY"
```

在同一私有 IPv4 /24 网段的已授权测试机之间，可增加 `--private-direct`。仅使用已认证 SSH 会话两端的私有 IP，临时启用独立 iroh UDP 端点。控制面始终经过专属中继。调用者在提交前选择传输，回复丢失或切换路径时只查原任务。测试分别从中继和新直连核对同一回执。默认不开放 UDP。无论哪种方式，都不转发推理端口。

`orange/network/owned/2` 在单次许可内绑定直接或中继传输方式。两端必须使用同一版网络适配器，控制协议保持 v1。切换数据通道不产生第二份授权关系，也不改变原节点。

SSH 只将 Ubuntu 上的回环端口转向本机临时中继。GPU 节点和授权凭据留在 Ubuntu。此实验验证双机代码和模型执行，不代表跨运营商可达性或公网服务已启用。
