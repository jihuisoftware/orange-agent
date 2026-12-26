# Orange Agent 独立个人服务 · V0.5 开发预览

用于把已批准的个人文本任务留给独立 Rust 进程。默认桌面仍使用进程内 Host。服务端复用同一份 Rust 桥接业务和 SQLite 日志，运行时不加载 Flutter。没有登录项、系统服务或网络监听器。直接关闭启动服务的终端可能停止执行。

## 试用

把 Orange-Service 和应用复制到本机。先在终端用单独的空目录试用。目录必须为当前用户独占的绝对真实路径，不能经符号链接，连同 /agent.sock 最长 100 字节。不要与正在使用的桌面共用资料。macOS 沙盒客户端只能访问已获准目录，未获准时使用同一用户的终端客户端，勿放宽目录权限。

```sh
cd Orange-Service
profile="$(mktemp -d /private/tmp/oa.XXXXXXXX)"
printf '%s\n' "$profile"
./orange-agentd serve "$profile"
```

在另一终端把 profile 指向刚打印的目录。下面只读取队列。

```sh
printf '%s\n' '{"command":{"op":"status"}}' | ./orange-agentd client "$profile"
```

可在启动桌面可执行文件时设置环境变量 `ORANGE_AGENTD_PROFILE` 为该目录，打开专用任务窗口。它不会初始化第二个 Host，也不会在断线后切回另一个资料目录。关闭客户端不停止服务。可先暂停调度，核对任务与结果，再在服务终端按 Ctrl+C。非正常中断后，重新启动并查询原任务，未知结果禁止自动重发。

在 Mac 的「项目与会话 → 后台任务 → 连接独立后台」选择刚才的资料目录，退出该面板后释放目录权限。普通桌面与独立服务的队列分开显示。断线时只重读快照，不重放提交。确认请求的回复丢失时可在同一进程内用 receipt 查询票据对应的任务编号，最多保留最近 256 条、15 分钟。若服务重启或未查到编号，请核对原任务列表。

受管模型空闲约 5 分钟后自动释放，队列中有本机任务或仍有有效预览时会等待。在面板中点「启动本机模型」可重新加载。手动释放后旧模型预览失效。仅连接外部模型时不会控制其进程。

## 选择能力

- 空服务只用于核对已有任务。使用 `--local` 连接该资料中已就绪的 service 模型会话。macOS 可改用 `--managed` 和环境变量 `ORANGE_AGENTD_APP` 指向本机 Orange-Service 文件夹的绝对真实路径，仅启动已有受管模型，不下载权重。两者互斥。Codex 为可选项，`ORANGE_CODEX_BIN` 必须指向 Orange-Service 内 Contents/Helpers/codex 且摘要匹配。默认使用 Orange。
- `--owned` 允许用户点选已配对设备。复用已有登记和路由，显示局域网、指定中继或私网直连。模型和路径绑定到本次预览，切换后需重新核对。登记、路由切换和撤销使用普通桌面。两种模式不可同时写同一资料。
- `--missions` 单独启用已授权协作调度，需要本机模型。独立窗口只提供个人单轮文本任务，不附带历史和项目工具。
- 客户端每次从标准输入读取一份 JSON。首次 status 获取 instance，后续命令在 command 同级带上 instance。协议 v1，命令见 core/agent-host/src/ipc.rs。preview 的确认票只用一次，90 秒失效。重启会换实例，未确认票立即作废。

已安装受管权重的开发资料可用以下命令启动。不要把这两个变量指向桌面 App，App 的助手需要继承其沙盒。独立服务使用同版本的命令行构建，以当前用户身份运行。两份程序的摘要分别固定，不能交换。

```sh
cd Orange-Service
export ORANGE_AGENTD_APP="$(pwd -P)"
export ORANGE_CODEX_BIN="$ORANGE_AGENTD_APP/Contents/Helpers/codex"
./orange-agentd serve "$profile" --managed
```

## 受限委托

默认关闭。显式加 `--delegation` 后，机主通过 client 的 grant 指定一个 job 与 may_cancel，获得最多五分钟的票据。新授权替换同任务旧票，withdraw 立即撤销。只通过可信私密渠道传票，不写入参数或日志。仅 task.sock 可接收受限命令。绝不能转发完整权限的 agent.sock。

另一设备需由机主另行配置双端认证的私有通道，只将 task.sock 连接到当前用户专有目录的同名套接字。运行 `./orange-agentd redeem "$profile"`，从标准输入提供 command（op 为 redeem，ticket 为该票，action 为 status 或 cancel）。只能读该任务阶段或在明确授权后请求取消一次。不能读取回答、下发任务或访问文件。该程序不安装隧道或开放远程登录。未验证公网、独立干净 Mac 或持续后台运行。
