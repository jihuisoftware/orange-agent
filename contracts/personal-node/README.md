# 自有设备推理 v1

独立于交易调度的个人节点。当前验证 Linux 类系统接口和 macOS 本地 CPU 路径。Worker 只接收本次授权的原文，不接收目录、工具、URL、账户令牌或价格。不会将任务交给其他设备。接口定义见 [v1.rs](v1.rs)。

在源码根目录运行 `cargo build --locked --offline -p orange-worker --bin orange-personal-node`。临时或持久状态目录应为当前系统用户独占的 0700 短绝对路径，使用实际路径，避开授权工作区。每个节点只有一个前台实例和一个 CPU 执行槽。

配置为本机私有 JSON，含 `bind`（单机可用 `127.0.0.1:0`，持久配对应选固定端口）、`allow_private_lan`（单机为 false）、`executable`、`executable_sha256` 和 `model`。两个文件名均使用绝对路径。仅接受已固定的通用 0.5B 权重。模型由受管子进程按请求启动，使用私有 Unix 套接字，确认进程结束后才提交结果。

运行 `orange-personal-node <配置文件> <状态目录> --pair` 生成本机私有的 `pair.json`。此文件包含十分钟内单次有效的授权秘密，只能由设备所有者私下转交。核对节点显示的设备指纹后确认。重启会废止未使用的配对码。日常运行省略 `--pair`。切勿把配对文件、凭据、数据库或私钥放入项目、工单和测试证据。

| 操作 | 方法和路径 |
|---|---|
| 消耗一次性配对授权 | POST /v1/pair |
| 核对当前客户端身份和模型 | GET /v1/device |
| 撤销当前客户端、停止其运行并清除结果 | DELETE /v1/device |
| 启动经过明确批准的单个问题 | POST /v1/tasks |
| 按原编号读取结果 | GET /v1/tasks/{id} |
| 请求取消，等待最终回执 | POST /v1/tasks/{id}/cancel |
| 删除已结束任务的结果并保留防重放标记 | DELETE /v1/tasks/{id} |

客户端凭据在本机生成，仅将其 SHA-256 作为配对验证值。后续请求以独立的 Bearer 凭据认证并校验设备证书。批准绑定客户端、设备、用途、模型、操作编号、文本、输出上限和截止时间。120 秒内提交，结果有效期 24 小时。响应未知时只查原编号。节点不持久化输入正文。回答可能包含输入内容。原任务被删除或过期后不能重启或再次交付。

开发机可执行 `python3.12 -B scripts/check-owned-node.py --binary <节点程序> --runtime <模型缓存目录>`。回环测试不涵盖多机、Windows 驱动、显存或生产网络。

## 本机所有者控制

节点运行时，在同一系统账户下使用 `orange-personal-node --control <状态目录> <命令>`。控制端只接受受保护目录内的 Unix 套接字连接，检查对端 UID。不会复用远程推理端口。

| 命令 | 作用 |
|---|---|
| `status` | 查看设备指纹、地址、后端、配对编号、当前任务和隔离状态 |
| `pair` | 使旧配对码失效，重新生成单次配对文件。成功配对会移除文件 |
| `pause` / `resume` | 暂停或恢复新配对及新任务，暂停状态跨重启保留。已接受任务可继续完成 |
| `revoke <客户端编号>` | 立即撤销该客户端，丢弃其保存的回答并请求停止正在运行的任务 |
| `stop` | 请求停止节点，等待当前子进程退出。仍需以进程退出和资源核对结果为准 |

节点使用 Worker 的 Broker。自有推理占用本机授权的执行槽，不开启公共 Worker 权限。推理期间续租，结束后需取得进程停止回执和独占锁。回收证据不足时保持隔离，不交付答案。

## NVIDIA 目标配置

Windows 目标采用 Linux 用户态节点和 WSL2。运行环境须能提供已核验的 CUDA 版 llama-server、私有 Linux 状态目录和可查询的 NVIDIA 驱动。配置可选字段为 `nvidia`，内含 `uuid`（完整物理卡标识，格式为 GPU- 加规范 UUID）和 `min_free_mib`（整数，至少 1024）。首次联调保留回环监听。缺失驱动、余量未知、其他计算进程占用、目标模型 PID 或实际显存分配无法确认时拒绝结果。停止后还需观察空闲显存回到任务前水平附近及无占用进程。不自动回退 CPU。

当前测试只覆盖单机 CPU 的真实推理。NVIDIA 驱动及 WSL2 网络、实际内存回收和从 Mac 配对 Windows 的验证须在相应设备上另行执行。

## V2 个人计划任务

[run_v2.rs](run_v2.rs) 与 V1 共享设备配对、证书、单个推理槽及本机控制。旧节点不会提供以下接口，客户端不得改为顺序发送多次 V1 请求。

| 操作 | 方法和路径 |
|---|---|
| 提交完整计划与每一步的批准摘要 | POST /v2/runs |
| 按固定身份和计划编号获取进度与最终回答 | GET /v2/runs/{id} |
| 取消未执行步骤或请求终止当前推理 | POST /v2/runs/{id}/cancel |
| 删除排队中或已终止任务的正文，保留防重放记录 | DELETE /v2/runs/{id} |

- 一次提交 1 到 4 步。每步文本最多 1800 个 UTF-8 字节，输出可选 64、128、256 或 512 tokens，合计最多 1024。可指定回答必须包含的文本和距上一步完成的等待秒数。第一步不引用历史。后续只有逐步授权后才能附带上一条回答，按 JSON 引用，组合超过 3000 字节时失败。模型输出不能添加步骤、命令或文件。
- 计划按结构体字段顺序和紧凑 JSON 编码，摘要覆盖协议、设备、配对、模型、后端、目的、全部原文、约束与时间。每个步骤序号与整个计划摘要绑定。120 秒内提交，最晚截止时间在提交后 24 小时内。每个客户端最多 4 个未结束计划，节点最多 16 个。服务器只返回进度及最终回答。
- 因需独立执行，V2 在受保护的 SQLite 中暂存完整计划和必要的上一步回答，未另行加密。每一步先落盘独立执行编号再占用资源。重启只继续尚未开始的步骤，失去执行结果的步骤进入 unknown。回收不明时停止调度。暂停不取消已经开始的推理。取消、失败、过期、删除及撤权清除可读取的正文。最终回答完成后保留至多 24 小时。删除后仍保留无正文的防重记录。
- 只有首次批准后发送一次。断线恢复使用原编号查询，按同一身份和摘要核对，响应不确定时不重发。超过执行期限的运行不能提交回答。
- 在服务端源码目录执行 `cargo test --locked --offline -p orange-worker --lib owned::`。真实回环测试使用 `python3 -I scripts/check-scheduled-node.py --binary <节点程序> --runtime <CPU 模型目录>`。在已授权且空闲的 GPU 测试机上，可用 `--gpu-config <已核验的配置>` 代替 CPU 参数。只用 0.5B，临时状态与现有服务分离，测试只绑定本机回环。不要让两个实例同时占用同一块 GPU。

## V3 隔离工作区

仅在启动个人节点时显式添加 `--workspaces` 才注册 [V3 接口](workspace_v3.rs)。原 V1、V2 文本服务默认关闭此能力。仅向自己管理、已核实指纹的设备发送选定的副本。客户端在首次上传前展示清单，在执行前再次核对文件版本并单独批准。不向远程开放本机目录、账户、记忆或命令行。

| 路径 | 行为 |
|---|---|
| POST /v3/workspaces | 以完整清单和上传批准创建记录，120 秒内提交 |
| PUT /v3/workspaces/{id}/parts/{index} | 编号 0 为程序，其后按清单顺序传输。重复的相同内容可确认，摘要不符拒绝 |
| GET /v3/workspaces/{id} | 仅原配对可读取，返回已接收编号、状态和经核对的最终结果 |
| POST /v3/workspaces/{id}/commit | 核对独立执行批准和所有分片。已经启动的操作不能再提交 |
| DELETE /v3/workspaces/{id} | 丢弃输入及输出，停止在途工作，保留无正文防重记录 |

工作区不是可登录的主机。运行时为固定 Wasmi 2.0.6 解释器，每次执行使用独立子进程和空白线性内存。拒绝模块导入，不提供 WASI、文件系统、网络、系统调用或工具入口。虚拟文件名只作为数据传入。程序和单个文件各不超过 64 KiB，最多 16 份输入、合计 256 KiB。限制 4 MiB 线性内存、1000 万执行燃料和 5 秒等待，Linux 子进程另限 256 MiB 地址空间、3 秒 CPU。超限时不交付部分结果。只接受一份至多 32 KiB 的有效 UTF-8 输出。不支持直接运行原生项目、shell 或任意依赖。

状态目录内的 SQLite 暂存经过明确批准的输入，未另行加密。上传窗口最长 15 分钟，排队时限不超过提交后 24 小时。启动前在同一事务中记录租约并移除输入分片。执行过程中节点重启会标记 unknown，不重跑。最终回答保留至多 24 小时。撤权会删除所关联的工作区内容。客户端主动导出的独立文件不会因远端删除而移除。

### 自定义程序

使用 `examples/personal-workspace/build.sh /绝对路径/summary.wasm` 编译无外部依赖的示例，ZIG_BIN 指向 Zig 0.14.1。模块导出 memory 和 `orange_run(input_ptr, input_size, output_ptr, output_capacity) -> i32`，四个参数均为 i32，返回实际字节数。输入按小端 u32 文件数量开始，每份文件依次为小端 u32 名称长度、u32 内容长度、名称字节和内容字节。运行时在模块已有内存末尾追加缓冲区，不复用其他任务内存。

命令行工具为 `distribution/personal/workspace.py`，Python 3.12。使用专属一次性配对，状态目录必须独立于输入目录。以下变量由操作者从私有路径与已核对的节点取得。不要把配对凭据或本地状态文件发给其他人。

```sh
python3 -I workspace.py "$STATE" prepare --offer "$OFFER" --device "$DEVICE" --endpoint "$ENDPOINT" --module "$MODULE" --source "$SOURCE" readme.txt src/notes.txt
python3 -I workspace.py "$STATE" upload --approve "$UPLOAD"
python3 -I workspace.py "$STATE" execute --approve "$EXECUTE"
python3 -I workspace.py "$STATE" result
python3 -I workspace.py "$STATE" export --sha256 "$RESULT_SHA256"
python3 -I workspace.py "$STATE" delete
python3 -I workspace.py "$STATE" revoke
```

逐项核对预览后才使用对应的 upload 和 execute 摘要。上传中断时可重复 upload，只补缺失文件。execute 响应不确定时只用 result 查询。export 仅在私有状态目录新建 result.txt，拒绝覆盖。文件或授权已变化时仍可删除与撤权。若配对或建立会话时丢失响应，先查节点状态并撤权，再使用新配对和新目录。

开发验证使用 `python3 -I scripts/check-workspace-node.py --binary <节点程序> --module <示例模块> --runtime <本机 CPU 模型目录>`。已有 Linux 测试节点配置可用 --config 代替 --runtime，测试在私有临时目录中只绑定回环，不启动模型。
