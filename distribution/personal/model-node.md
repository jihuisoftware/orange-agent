# Orange Agent · Ubuntu 个人 GPU 节点

本开发包用于已有个人节点环境的 Ubuntu x86_64 测试机。仅启动前台进程。没有自动安装、开机启动或常驻服务迁移。模型、CUDA 和推理后端不随包提供。使用普通用户、Python 3.12、已有 Orange CUDA 12 后端与该用户的 GPU 配置。请先解压并核对清单。

```sh
sha256sum -c SHA256SUMS --quiet
python3 -I model-node.py models
python3 -I model-node.py start --model 14b --bind 你的Ubuntu局域网IPv4地址 --pair --pool
```

先看 models 列出的可用显存、启动要求和权重状态，再用 --model 选择 14b、9b 或 0.5b。把命令中的地址换成机器实际的私有地址。省略 `--bind` 时只监听本机。端口 43138 留给已有服务。14B 默认端口 43139，9B 为 43140，0.5B 为 43141。首次配对会显示私有配对文件位置。请安全传给自己的 Mac，使用构建 59 的“自有设备推理”打开文件，核对设备、后端和模型后批准。不要公开配对文件或将其纳入项目。

每个模型有独立的设备身份、配对和计划。默认不加入个人算力池，只有需要时才传入 `--pool` 并在桌面确认加入。发送问题时核对文本及上限。持久计划按步骤批准，只有节点运行时才推进。保持终端打开，重启时使用同一模型、地址和端口。复用已有配对时省略 `--pair`。

在同一台机器的另一个终端管理节点。下面各命令独立使用。

```sh
python3 -I model-node.py status --model 14b
python3 -I model-node.py pair --model 14b
python3 -I model-node.py pause --model 14b
python3 -I model-node.py resume --model 14b
python3 -I model-node.py revoke --model 14b --peer 已配对客户端的UUID
python3 -I model-node.py stop --model 14b
```

权重按 SHA-256 与文件长度匹配。14B 使用 Qwen3，显存至少空闲 13500 MiB。9B 使用 Qwen3.5，至少空闲 10500 MiB。两者从 Snap Ollama 的本地 GGUF 目录读取。0.5B 使用原有 Qwen2.5 模型，至少空闲 2048 MiB。启动和推理前均核对文件。此节点不会下载权重、自动换模型、追加思考预算或使用真实资金。

独立状态目录为 `~/.local/share/orange-model-nodes/<模型标识>`。也可以用 `--state-root` 提供独立的绝对私有目录，后续控制命令需要使用同一目录。单用户 GPU 互斥只覆盖支持同一锁的新版进程。请勿让旧版常驻节点或其他应用在同一卡上同时发起任务。节点发现活跃计算时拒绝占用。显存未确认回收时不会把本次结果记为成功。

从构建 60 起支持在配对后点击“检查可用性”，无需加入算力池。结果仅反映当时的显存和占用情况，不预留资源。计划任务遇到资源不足时保持排队，原截止时间不变。新节点的 0.5B 已在 Ubuntu 通过 GPU 选机、发送、重开取回和撤权。9B 和 14B 已在同机独立命令中实测，新节点的大模型实测待完成。

## 构建 61 的计划控制

在 Mac 的“设备计划任务”里，点“跟踪进度”只查看状态与等待原因。停止跟踪或关闭桌面不会取消计划。选择单个排队计划可以暂停或恢复它，需再次确认，原截止时间不变。此操作不影响别的任务。节点收到取消后不再调度该计划。命令行的 pause 和 resume 仍作用于整个节点。

本版 Linux 节点为交叉编译的开发包，计划界面主流程在 Mac CPU 上验证。此前构建 60 的 GPU 主流程记录仅适用于该版本。
