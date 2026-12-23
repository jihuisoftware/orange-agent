# Orange Network · 个人设备验证

本机隔离试验，支持 macOS / Unix。SDK 和协议位于 `network/orange-network` 与 `network/orange-network-protocol`。本例不需要账户、现有应用数据或在线服务。首次构建需具备 Cargo.lock 对应的依赖和个人节点构建环境。

在单仓的 `server/` 目录执行，Cargo 会自动向上定位根工作区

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
- 当前中继仅监听 127.0.0.1，限定时长、流量速率和固定三端组。用 `network-coordinator managed DIR BINDING_JSON SECONDS [LOOPBACK_PORT [BYTE_LIMIT]]` 启动同进程专属中继。缺省随机分配端口。可显式选择 1024 至 65535 的本机端口，重启时复用原目录、绑定和端口，仍需原绑定有效。端口已占用则拒绝，不切换地址。进程重启后只按原作业号核对，不能补发未确认的推理。仅允许原绑定，协调层提交撤权后立即禁止新领取，监视器每 200 毫秒核对授权，保留 350 毫秒回执时间后关闭中继。单独启动的中继无此联动，只用于独立传输试验。禁止将此试验配置直接公开。直连已在回环和两台同一局域网内的机器验证。未证明 NAT 穿透、跨网中继、签名应用内传输或跨设备撤销时延。

## 中继资源与失联处理

- 每组最多 12 条入口 TCP 连接，每秒最多接入 32 条，每个已认证端点最多 2 条连接。单连接接收速率上限为 512 KiB/s。运行时间限制为 1 至 3600 秒，始终只监听回环。中继只向同进程的 iroh 服务传递数据，入口不能指定目标地址。
- `managed` 默认给一个绑定分配累计 256 MiB，首次启动可指定 65536 至 268435456 字节。入口双向合并计数，包含握手、探测、拒绝请求及协议开销。按 64 KiB 分块预留，使用前落盘，重启不重置，未用完的预留也不回补。达到上限或无法持久化时关闭整组。仅限可信回环入口，尚无公网上游防滥用验证。独立试验程序 `network-relay` 的限额只在本次进程内有效。
- `network-coordinator traffic DIR BINDING_JSON` 查询上限、累计预留和未分配字节。数值不代表模型用量，不进入积分账本。当中继已耗尽或不可达，可在协调器私有目录核对双方公钥后用 `network-coordinator retire DIR BINDING_JSON CALLER NODE` 撤销该绑定。不能扩容或复活旧绑定。此操作不等于节点已确认撤权，也不会取消原任务或删除 LAN 配对。
- 节点连接失败后带随机延迟重试，最多 8 次。首次有效续租后清除失败计数。用 `orange-personal-node --control STATE network-status` 查看 `redials`，`retry_unix` 为下一次可尝试的时间，空值表示没有剩余自动重试。修复可达性后，可在节点本机执行 `network-retry 请求编号`，只恢复该登记的连接尝试。撤权走独立计数，不重发推理。
- 使用 `ORANGE_RELAY_SOAK=1 cargo test --locked --offline -p network-coordinator --test relay_lifetime -- --nocapture` 测量本机 120 次合成查询、续租和撤权。未接入模型，不能据此推算异地可达率或生产吞吐量。

## 两台测试机

`ZIG_BIN` 指向已验证的 Zig 0.14.1，安装 Rust 1.97.1 的 x86_64-unknown-linux-musl 目标。下列用例仅适用于已核准的 Ubuntu 构建 101、固定 GPU 和 9B 权重，使用已认证的 SSH 控制连接。Linux 临时目录会在退出时清理。

```sh
scripts/build-network-linux.sh "$NEW_OUTPUT_DIRECTORY"
python3.12 -B scripts/check-network-ubuntu.py --host "$TEST_HOST" --socket "$CONTROL_SOCKET" --linux "$NEW_OUTPUT_DIRECTORY"
```

在同一私有 IPv4 /24 网段的已授权测试机之间，可增加 `--private-direct`。仅使用已认证 SSH 会话两端的私有 IP，临时启用独立 iroh UDP 端点。控制面始终经过专属中继。调用者在提交前选择传输，回复丢失或切换路径时只查原任务。测试分别从中继和新直连核对同一回执。默认不开放 UDP。无论哪种方式，都不转发推理端口。

网络协议使用 `orange/network/control/2` 和 `orange/network/owned/3`。协调器、节点、桌面须使用配套版本。SDK 只复用同一目标和协议上完成过请求的连接，最多缓存两条，8 秒后不再复用，单连接最多处理 64 条独立流。每条流都核验原身份、传输路径与绑定，并为每个业务请求重新申请一次性许可。切换数据通道不改变原节点。断线时未知结果只按原编号核对。

SSH 只将 Ubuntu 上的回环端口转向本机临时中继。GPU 节点和授权凭据留在 Ubuntu。此实验验证双机代码和模型执行，不代表跨运营商可达性或公网服务已启用。

## 在已有配对上登记网络身份

`scripts/check-network-enrollment.py --runtime "$MODEL_RUNTIME"` 使用临时资料，验证个人节点原生接入。此路径无需 `target.json` 或复制 LAN 密钥。当前使用本地操作员配置协调器，尚无首次异地账户配对。

1. 提供方使用 `orange-personal-node --control "$STATE" network-open` 开放登记 5 分钟。已配对端按 `contracts/personal-node/network_v1.rs` 通过原 HTTPS 证书和个人凭据向 `POST /v1/network/requests` 提交请求编号、配对编号、设备摘要与调用端公钥。
2. 机主以 `network-status` 核对申请。协调器用 `propose` 绑定两端公钥。仅从可信本地操作员接收 `Approval`，保存至节点私有目录的 `network-<请求编号>.json`，权限 0600。机主确认后调用 `network-approve <请求编号>`。不会根据调用方传入的地址连接中继。批准一次后登记窗口关闭。
3. 调用方经原连接 `GET /v1/network/requests/{id}` 获取公开路由，核对后向协调器批准。仅允许单条推理、模型和就绪查询、按原编号查询或取消及清除结果。计划、工作区、文件和设备管理没有网络转发入口。默认仅用指定中继，重启恢复连接时不提交历史任务。
4. `network-revoke <请求编号>` 或已配对端在原连接 `DELETE /v1/network/requests/{id}` 立即阻断网络请求，保留局域网配对。总撤销同时阻断网络路径。未确认时显示 `revoking`，不把断线当作成功。单设备最多保留八个未终结登记，每个 LAN 配对只允许一条。

## 真实桌面桥接测试

在桌面工作树使用固定工具链构建 `orange-desktop-bridge`，在服务端构建上述个人节点与协调器。带入已验证的 Flutter、Cargo 工具路径，执行

```sh
python3.12 -B scripts/check-network-desktop.py --runtime "$MODEL_RUNTIME" --desktop "$DESKTOP" --bridge "$BRIDGE_LIBRARY"
```

测试在私有临时目录建立配对和登记。只在配对阶段保留固定回环 TLS 通道，核对公开路由后先关闭该通道，再通过真实 Flutter 原生桥接启用中继、查询工作台目录和执行受审单条任务。重开原应用资料按原编号取回结果。测试只验证调试桥接与本机链路，不代表已验证签名 GUI 或两地 NAT。

在已授权的 Mac 与 Ubuntu 之间，用 `apps/desktop/scripts/check-ubuntu-relay.py` 的 `--node` 模式可加载临时 Linux 节点。默认只通过专属中继测试。显式追加 `--private-direct` 时，只允许已验证 SSH 会话两端的同一私网 /24 地址。用内置 9B 测试场景验证直连提交一次、宿主重启后中继查询、再切回直连读取同一结果和撤销。该测试需要已配置的 Ubuntu 9B 模型、空闲 GPU 和私有 SSH 控制连接，不替换常驻节点。结果只能证明同网段行为。

## 个人节点可选私网直连

机主如需开放直连，在原审批文件的 `route` 内加入 `"direct":{"caller":"192.168.1.10","node":"192.168.1.20"}`，替换为可信设备的实际私网 IPv4。省略时只允许中继。仅本机测试可将两端都指定为 127.0.0.1。地址变化需撤销旧登记并重新核对。

桌面启用登记时仍使用指定中继。另行选择私网直连后，协调与授权继续经过原中继。节点仅在收到已验证的端口查询后打开指定接口的临时 UDP 端口，60 秒内没有新查询即关闭。切换不发送任务，未确认的操作只能按原编号查询。机主可在本机 `network-status` 的 `path_totals` 查看本进程各路径的成功提交和读取响应数，不作为账单依据。

在原 `scripts/check-network-desktop.py` 参数后加 `--direct` 可用临时回环资料验证两次切换。不包含公网 NAT 或外部中继验证。

## 生成机主待核对的配置

在完成原局域网配对后，机主可以从当前五分钟登记窗口导出一条待批准的申请。只在可信的私有目录中交换文件。下面的变量分别表示原节点状态目录、申请编号、协调器目录、已用 `propose` 生成的绑定文件和经机主核准的中继地址。若不在同一台机器上运行，分步传递申请和生成结果。

```sh
umask 077
orange-personal-node --control "$STATE" network-export "$ID" > pending.json
network-coordinator offer "$DIR" "$BINDING" pending.json "$RELAY" > approval.json
```

`offer` 仅读取绑定，校验有效期、双方公钥、等待批准状态和地址格式。默认只生成中继配置。如需私网直连，在最后依次追加调用端和节点的私网 IPv4。核对生成文件中的公钥、地址与申请编号后，将其作为 `network-<请求编号>.json` 放入节点私有目录，再按上文批准。调用端仍须独立确认。传入 HTTPS 地址不会创建入口或证明异地可达。

## 中继关闭后确认撤销

通常直接点击“撤销网络登记”。断线时本机会先阻断网络请求。若中继已关闭且无法收到回执，可在持有原绑定及密钥的协调器上运行以下命令。

```sh
network-coordinator receipt "$DIR" "$BINDING"
```

只有原绑定已在数据库中撤销时才会返回 `ow1.` 开头的回执。此命令不会发起撤销。若还没撤销，需先核对原绑定并按上文执行 `retire`。回执只证明该次绑定已撤销，不代表原任务已经停止。

- 桌面在“撤销待核对”状态下选择“已有撤销回执”，粘贴回执，在本机核对。无需重连中继。
- 节点处于 `revoking` 时，把回执保存到权限为 0600 的 `$STATE/network-$ID.receipt`，执行 `orange-personal-node --control "$STATE" network-confirm "$ID"`。文件仅由本机读取。

保留原局域网配对。核对失败时仍阻断网络，旧回执不能撤销新登记。回环验证可在 `check-network-desktop.py --direct` 的原参数中追加 `--online-withdrawal` 或 `--offline-receipt`，分别验证首次撤权和中继退出后的恢复。
