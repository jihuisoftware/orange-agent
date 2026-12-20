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
- 当前中继仅监听 127.0.0.1，限定时长、流量速率和固定三端组。撤权后协调层禁止新的领取，中继传输连接仍可能保留到实例结束。禁止将此试验配置直接公开。已验证的直连仅限本机，未证明 NAT 穿透、跨网中继、系统沙盒或跨设备撤销时延。
