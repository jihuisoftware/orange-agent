# E08 本机资源仲裁内核

2026-11-04。核心工程 `services/worker`（`orange-worker`）对应既定 E08，不新增仓库或第 12 个核心工程。首次切片曾位于`crates/worker`，接入控制客户端时按原仓库布局规范移至`services/worker`。当前**没有启动 GPU 供给服务，没有把探针替身当作真实 GPU 清理证据**。

## 已实现的执行边界

Broker使用私有SQLite/WAL/FULL和独占文件锁，存储固定设备/审核profile、监督器身份、命令、grant、slot与不可变审计。schema2另保存固定node绑定和平台策略阻止，参见[本机策略接线](node-policy-implementation.md)。一个实例持有数据库；配置变化被拒绝，不能丢弃旧任务后换配置启动。

首次启动及重启均进入 `reconciling`。重启递增 broker epoch 和 slot generation，撤销远程供给开关，将仍未清理的 grant 隔离。已有监督器句柄不能沿用；真实 OS 连接重新认证后才可登记。世代溢出明确拒绝，不回绕。

`Acquire` 校验已登记监督器、固定设备和审核 profile；持久保存 request ID、请求摘要及结果。同键不同内容或主体拒绝；同键旧许可失效时不能重新创建执行。预留 15 秒，`ConfirmStart` 是一次性启动屏障，已经确认过的许可不会再次给出启动许可。远程预留还必须有同 node/attempt/lease/connection epoch/fencing 的已验证云端 StartGrant，接受分配或 ACK 本身不能启动引擎。

已验证云许可按单调发送时间、授予时长减 1 秒余量计算停止期限，最多 45 秒。响应接收时间不会延长授权，未来发送时间被拒绝。本机监督器续租最多 15 秒，未提供新的有效云许可时不能跨过已有云停止期限。租约过期进入排空；它不是释放设备的证据。

本地请求可原子撤销未启动的远程预留并取得更高 generation；运行中的远程任务则进入 draining/local_pending，先停远程新分配，等待真实监督器排空。旧 StartGrant、Renew、Drain 或 Release 不能作用于新持有者。抢占后远程供给保持关闭，需重新评估用户贡献策略。

`Release` 与 `Reconcile` 调用独立可信 OS 探针。先持久化隔离，再发带 device、epoch、generation、旧 grant 和随机 nonce 的 challenge；最多等待 5 秒。全部受管任务结束、全部受管进程退出、设备探针可用且健康、challenge/旧 grant 一致，才能增加 generation 并变为 idle。缺失、超时、错误或调用 Future 被丢弃均保留隔离。成功观测正文及其证据摘要写入不可变事件，远端布尔 CleanupReport 不能直接转换成本机证明。

休眠恢复、设备重置、OS 身份变化入口会原子失效所有旧许可、停止供给并进入核对。真实平台事件监听器尚待接入，不能把内核的 `invalidate` 单元测试视为已经通过真实休眠或驱动重置。

## 接口的信任来源

`VerifiedPeer::from_verified_os_identity` 仅供 OS 鉴权适配器使用；PID 单独不构成身份，必须包含用户、进程启动身份及实例 nonce。`Supervisor` 凭证无公开字段、无序列化或 Debug 输出。当前没有对外暴露接收任意身份字符串的 IPC/HTTP 入口。

`VerifiedCloudGrant::from_verified_start` 仅供完成 mTLS、当前云端 lease 与 StartGrant 校验的客户端适配器使用；该构造器本身不是 mTLS 或证书校验实现。`ResourceProbe` 仅由可信本机 OS 适配器实现，不能把不可信 JSON 反序列化为“设备已清理”。可信适配器尚未完成时不能注册供给。

云许可还必须带原分配ACK所对应的完整Broker Grant，包括grant_id、device、broker_epoch、slot_generation、监督器、Remote模式与profile。ConfirmStart与Renew同时核对云lease绑定和本机grant绑定。回归测试曾复现“清理后用相同云lease的新预留复用旧StartGrant”被接受；现在旧许可无法启动或续约新槽持有者。真实云执行适配器仍须从持久ACK/StartGrant关联中取得该Grant，不能接受用户随意提供的grant参数。

`set_remote_allowed` 和 `invalidate` 是可信宿主钩子；未来 IPC 必须分别绑定已登记用户和真实 OS 事件权限。Broker 不接受用户文件正文、任意 shell 命令或任意 PID 终止请求。

2026-11-05补充：显式关闭贡献策略会在同一SQLite事务内关闭新供给、将当前已预留/运行远端grant置为draining并记录事件。旧预留不再能ConfirmStart，旧运行不能Renew，同一Acquire请求也不能取回已失效许可。重新启用贡献不会复活旧grant。本地Agent许可不受此操作影响。`draining_grants`仅向当前已认证监督器返回其自身待停止任务，不把读取列表当完成回执；仍需实际停止后通过Release探针。重复关闭不重复记录同一grant排空，写盘/审计失败使整个策略变更回滚并返回错误，调用者不能显示已关闭成功。

## 验证与待办

`python3 scripts/check-broker.py` 运行实际临时 SQLite/文件锁与并发测试，覆盖单例、唯一获准者、幂等内容冲突、ACK 与启动分离、预留/运行抢占、旧世代拒绝、重启、保守期限、缺探针隔离、探针 Future 中断、私有路径/链接防护、休眠失效入口和不可变审计。

当前19项Broker测试还覆盖贡献撤销、旧云授权跨许可拒绝、节点绑定、平台阻止跨重启保留、本地任务保留、schema1迁移、期限及审计故障回滚。Worker库另有3项NodeJournal测试，合计22项。没有新增真实GPU或OS身份认证声明。

测试明确使用 OS 身份、云授权、设备探针替身。当前真实证据只有本机 Rust/SQLite/文件系统行为；Windows Named Pipe/DACL、SID/进程创建时间核验、Job Object/WSL 监督、NVML、GPU 型号映射、真实驱动重置和清理仍未认证。纯 CPU 任务不需要这个 GPU Broker。

实际mTLS控制会话/世代、节点命令/接收日志和版本2本机策略授权已实现。后续仍需公开注册/CSR、常驻Worker Host、两阶段用户态监督器、平台安全IPC、真实设备探针、原命令核对及恢复后的配置/profile升级。库级策略接线不代表E08整个工程或实际设备清理完成。

### 同机 GPU 拓扑观察

`orange-worker probe-gpu-topology` 只读取本机驱动。需要检查指定的 2 卡或 4 卡组合时，可在命令后传入对应物理 GPU 的规范 UUID。返回值含各卡 PCI 地址、驱动版本、单卡总显存、卡间连接类型及整组 SHA-256。卡的枚举顺序和瞬时空闲显存不进入摘要。在采集矩阵的前后会两次核对索引与物理卡的对应关系，缺行、非对称矩阵或采集中发生的驱动与设备变化会产生失败状态。

Worker 优先查询 GPU 间矩阵；旧驱动查询失败时再读取 GPU/NIC 矩阵的 GPU 列。调用方只能选择成员，驱动程序的位置、参数、进程回收与输出上限由 Worker 控制。单卡库存继续使用现有的 `probe-gpu`。多卡原子预留、模型适配、驱动回收和 2/4 卡真实认证分别验收。[NVIDIA System Management Interface](https://docs.nvidia.com/deploy/nvidia-smi/index.html)

`orange-worker assess-gpu-group < requirements.json` 比较固定的模型摘要、执行 profile、拓扑摘要以及每一张卡的显存需求。输入按 rank 0 开始列出 2 或 4 个物理 UUID，容量以正整数 MiB 字符串表示。需求摘要区分 rank 的顺序。驱动两次读取中较低的空闲值用于比较；任一张卡不足、数据未知或拓扑不符，整组均无法取得 `fits`。该命令用于本机可行性预览，原子预留、开始执行和回收使用独立的授权与回执。

### 本机资源组预留与回收

`Broker::open_with_gpu_groups` 使用本机受信配置登记 profile 和逐卡需求的摘要。旧的 `Broker::open` 继续服务单卡，不会取得新的组预留权限。SQLite v3 在同一事务写入 2 或 4 个成员、各卡代次和原请求回执，任一成员忙或写入中断都不能留下部分预留。单卡接口不能启动或释放已入组的成员。组过期、宿主重开和探针结果未知时，成员持续占用。在同一轮挑战中，每一张卡的 nonce、epoch、代次和清理证据都核对后，整个组一起恢复空闲。

Linux 操作者可以使用 `orange-worker verify-gpu-group /absolute/private/new-evidence-dir < requirements.json` 验证该路径。命令使用独立的新建验收日志，检查实际 NVIDIA 拓扑、显存、MIG 状态、恢复动作和计算进程，并保留 SQLite 回执。该验收只执行资源预留及回收，延续已有公共 Worker 的能力声明。同机组模型进程启动、云租约联动和计费仍需独立验证。

`python3.12 scripts/check-gpu-group-broker.py` 从固定旧提交编译 v2 客户端，用真实 SQLite 文件验证旧预留和原命令保留、失效 epoch、旧版拒开及故障迁移回滚。硬件矩阵与回收失败位的测试使用显式夹具。[NVIDIA 查询与恢复状态](https://docs.nvidia.com/deploy/nvidia-smi/index.html)

### 读取组回执

运行中的 Broker 按已认证的主管实例读取原请求的记录。Unix 上，账户所有者可在宿主关闭后执行 `orange-worker inspect-gpu-group /absolute/private/broker.sqlite REQUEST_ID`。闭库读取仅打开已有的属主私有日志和锁，使用共享锁拒绝与活动写宿主并存。查询保留原 epoch、槽位代次、请求及审计记录，缺少的请求返回 JSON `null`。Windows 的文件属主读取路径待单独验证。

回执中的 `recorded_outcome` 表示原请求结果，`recorded_state` 表示组的记录状态。每个成员只显示自己的原始分配和最近一轮确认。跨 epoch 的旧回收挑战标为 `superseded_by_epoch`；已经释放的组保留历史完成状态。回执不包含新的占用者、启动令牌或复用许可。
