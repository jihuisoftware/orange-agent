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

## 双端确认的自动选路

默认继续仅用指定中继。为已配对的两台个人设备生成新提案时，可在 `offer DIR BINDING_JSON REQUEST_JSON RELAY` 后追加 `--adaptive CALLER_IP NODE_IP`。两个地址指各自同意使用的本地 IPv4 接口，允许位于不同私网。真实网络需指定可信 HTTPS 中继。双方须同意向对端交换网络候选地址，可能暴露公网 IP。不启用公共发现、UPnP 或路由器端口映射。

提供端在原有五分钟登记窗口中检查提案内容，用本地控制命令 `network-approve-adaptive REQUEST_ID` 单独同意。普通批准命令拒绝此模式。桌面核对接口、公钥和指定中继后再同意。路径变化沿用同一条认证 QUIC 连接，单次许可绑定所选模式。提交结果未知时只查原任务。面板仅显示最近可观测的连接路径。要更换授权接口，先撤销再重新登记。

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

## Ubuntu 模拟跨网故障

没有公网入口时，可让 Ubuntu 临时运行 Linux 协调器、中继、故障网关和空闲的个人 GPU 节点。Mac 通过已验证的 SSH 连接访问回环网关。配对后关闭引导通道，禁止直连。只有调用端经过故障网关，节点保留本机中继连接。测试只使用合成文本和临时资料，不修改系统路由、防火墙或常驻服务。

在单仓根目录准备两个空的输出路径、原有 9B 测试环境、已核对的 SSH 控制连接和匹配版本的桌面桥接。导出 `ZIG_BIN` 指向已验证的 Zig 0.14.1，`SSH_SOCKET`、`TEST_HOST` 分别指定私有控制套接字绝对路径及授权目标。下列命令使用两次编译分别报告的 SHA-256 校验节点和协调器。

```sh
bash server/scripts/build-network-linux.sh "$NODE_OUT" --node-only
bash server/scripts/build-network-linux.sh "$CONTROL_OUT"
cd apps/desktop
export PATH="$PWD/.local/toolchains/flutter-3.47.9/flutter/bin:$PATH"
export PUB_CACHE="$PWD/.local/pub-cache"
python3.12 -IB ../../scripts/pinned_build.py python3.12 -B scripts/check-ubuntu-relay.py \
  --host "$TEST_HOST" --socket "$SSH_SOCKET" --bridge "$BRIDGE_LIBRARY" \
  --node "$NODE_OUT/orange-personal-node" --node-sha256 "$NODE_SHA256" \
  --coordinator "$CONTROL_OUT/network-coordinator" --simulate-wan "$COORDINATOR_SHA256" \
  --delay-ms 35
```

`--delay-ms` 为每个方向每次转发增加 0–250 毫秒等待，默认 35。测试在提交完成后切断已连接的调用端，重启桌面宿主并查询原任务。只有工作台观察到读取失败且网关拒绝过连接后才恢复网络。工作台对临时故障最多再查询两次，不补发推理或已发出的取消请求。结束时核对原任务编号、审批、单轮答复、执行次数、撤权、GPU 回收和原配对。

`NETWORK_WAN_RECOVERY` 记录工作台收到恢复通知到确认答复的耗时。`NETWORK_UBUNTU_LAB` 记录中断、重连与授权情况。`NETWORK_UBUNTU_DESKTOP` 记录节点路径及回收结果。该试验没有物理隔离两个互联网接入点，不能证明公网 NAT 穿透、外部 HTTPS 入口可用性或生产延迟。

## 验证好友和公共订单共用一块 GPU

在 `server/` 目录中使用已授权的私网 Ubuntu 测试机、私有 SSH 控制连接和本机开发 PostgreSQL。测试使用三个隔离的个人身份。机主通过共享接口分别开放好友和公共供给，两个买家各自确认上传及费用。共享测试仅运行已审核的 0.5B 模型，机主自用的 9B 不参与共享。

```sh
bash scripts/build-network-linux.sh "$WORKER_OUT" --worker-only
python3.12 -B scripts/check-personal-order.py --gpu --gpu-market race \
  --gpu-host "$TEST_HOST" --gpu-socket "$SSH_SOCKET" \
  --gpu-binary "$WORKER_OUT/orange-worker" --gpu-sha256 "$WORKER_SHA256"
```

`WORKER_OUT` 是新的绝对路径，`WORKER_SHA256` 使用交叉编译输出的摘要。将 `race` 改为 `public-first` 可先让公共订单占用名额，再提交好友订单。两种情况都要求一次预留、一次执行、一次结算、无残余冻结，检查未获名额的买家和机主都不能读取回答。另核对撤销好友授权不会影响公共订单。

服务端明确拒绝提交时，需要重新选择和确认报价。断线或响应无法核实时，只按原调用编号查询，不重复提交。测试使用进程内 HTTP 路由、临时身份及测试积分，真实 GPU 经回环隧道和 mTLS 接单。未使用外部支付或生产账户。
