# 个人 Linux GPU 节点

适用于 Ubuntu 24.04 x86_64、单张 NVIDIA 显卡和 Python 3.12，使用本机已有的 Ollama 0.40.10 所附 llama-server 与 CUDA 12 库。文本任务限于 Qwen2.5-0.5B-Instruct Q4_K_M 单次问答和逐步批准的计划。V3 虚拟工作区须另行启用，默认关闭。不会开放远程终端、主机目录或支付权限。

## 同一设备上选择 9B 模型

构建 83 的 Linux NVIDIA 节点可在原有 0.5B 配对和地址上额外发布 Qwen3.5 9B。节点所有者通过私有状态目录中的 studio-9b.enabled 文件选择启用，内容必须为已锁定权重的 SHA-256（64 个小写十六进制字符，无换行）。启动时核对权重和推理后端。移除标记并在空闲时正常重启即可停用。默认仅限工作台文本，配对身份始终使用主模型。9B 独立记录执行和回收状态，共用原账户的 GPU 互斥锁。客户端不能指定任意权重路径或降低显存要求。

构建 90 起，设备计划单独授权。节点所有者在同一私有目录中提供 plan-9b.enabled，要求与 studio-9b.enabled 相同，两个文件须各自为本人持有、仅本人可读写的独立普通文件。空闲时正常重启节点生效。仅有工作台标记时不允许计划使用 9B。撤销计划授权时只需移除 plan-9b.enabled 并正常重启。已排队的 9B 计划会失败并清除输入，不自动改用主模型或重发。已启动但结果未知的步骤保持未确认。

已配对客户端通过 GET /v1/plan-models 查询计划可用模型。计划仍按 run_v2 的完整摘要逐步批准。节点检查审批模型与本机配置，排队时从持久化的批准计划选择对应显存限制。Qwen3.5 9B 至少需要 10500 MiB 可用显存。任务启动前再次核对队首、模型和权限，执行后释放资源。

## Ubuntu 单次同意配对

适用于已安装并运行的个人节点。以当前桌面用户在本目录运行 `python3 -I install-nearby.py`。需要 Avahi、python3-dbus、Zenity、OpenSSL、iproute2 和 desktop-file-utils。只安装用户级菜单项和独立程序，不注册后台服务或修改推理端口。已存在不同版本时安装会停止。

在可信私有局域网中，从 Ubuntu 应用菜单打开“Orange Agent 配对”。最多五分钟，使用节点对应的私有 IPv4 接口、临时 TLS 端口和 Bonjour 服务 `_orangepair._tcp`。Mac 构建 80 展开“自有设备推理”，点附近设备的“请求连接”。检查两端标识一致，在 Ubuntu 点一次“同意”。拒绝或 45 秒内未同意不会签发凭据。单次尝试完成后入口关闭。若收到意外请求请拒绝。网络需要允许局域网设备互访和 mDNS，程序不会自动修改防火墙。

同意后程序从既有节点控制接口取一次性配对信息，通过该请求的 TLS 连接交给 Mac，用后不保留明文文件。已有未使用的手动配对文件时不会覆盖它。客户端仍核对节点证书、地址和模型，设备配对不批准推理、文件操作或交易。需要解除绑定时在桌面点“撤销配对”。要移除启动入口，可在窗口关闭后移除用户目录下的 `.local/share/applications/orange-agent-pair.desktop` 与 `.local/share/orange-agent-pair/nearby-pair.py`。删除程序不撤销已经建立的配对。

## 安装一次

由普通用户在受信任的私有局域网中运行。准备已解压的 ded7623 Linux 测试包，目录中应有 `node`、`run-llama12` 和单独复制的 `qwen2.5-0.5b-instruct-q4_k_m.gguf`。在服务器仓库中运行以下命令，提前设置 `KIT` 为该目录、`NODE_IP` 为本机固定私有 IPv4 地址。

```sh
python3 -I distribution/personal/linux-node.py install "$KIT" --ip "$NODE_IP" --port 43138
```

安装器校验程序、模型、启动脚本和指定的两个后端文件。其他动态依赖由测试机管理。已有服务或数据目录时拒绝覆盖。不要将服务暴露到公网。用户登录后由 systemd 启动，异常退出时等待 20 秒再试。完整注销后不保证运行。安装器不会打开 linger、改防火墙或创建配对码。

## 可选的隔离工作区

只有设备所有者信任准备配对的客户端、同意接收文件与无导入的 Wasm 程序时，才在新装命令末尾加 `--workspaces`。任何已配对客户端均可按对应的批准流程提交。开启后，在 status 中核对 workspaces 为 true。桌面 1.4.1 支持内置文件统计，命令行可提交自定义程序，见新包内的 workspace.md。此能力不支持在主机直接运行项目代码。

## 我的算力池

新装或升级时显式追加 `--pool`。先核对 status 中的 pool 为 true，再在配套桌面打开“自有设备推理 → 我的算力池”，将自己已配对的设备加入。手动检查时只查询已加入设备的模型、后端及空闲状态。凭证最长 90 秒，不预留资源。暂停、启动其他任务、撤销配对或服务重启会使旧凭证失效。原 V1 功能不依赖这个开关。

构建 92 起，启动时额外允许池使用 9B 需要同时满足 --pool、studio-9b.enabled 及同一私有状态目录中的 pool-9b.enabled。两个模型标记须为分开的私有文件，均写入上述 9B 权重的锁定摘要。plan-9b.enabled 只管设备计划，不授予池权限。取消 9B 池权限时移除 pool-9b.enabled 并在空闲时重启，不影响普通配对。

已配对客户端使用 GET /v4/pool/profiles 一次读取所有允许的模型。响应为现有 Capacity 结构的数组，第一项是配对主模型，同一设备上最多另有一个 9B 模型。每个模型按其显存门槛判断，空闲凭证绑定设备会话、配对方和模型。POST /v4/pool/tasks 仍须逐次确认，显存和独占租约在提交时重新核对。

每次只选择一台设备，预览并单独批准发送。重开应用后点击“同步原设备”获取同一编号的结果。原设备不可用时不会自动换机重发。单次任务不使用积分。池成员只在桌面端维护，移出池不会撤销配对。需要完全断开时在节点或桌面另行撤销。不要将测试机的模型、配对文件、密钥或运行状态放入发布包。

## 日常操作

```sh
cd "$HOME/.local/share/orange-personal"
systemctl --user status orange-personal.service
./node --control "$PWD/state" status
./node --control "$PWD/state" pair
```

最后一条命令仅在需要新增设备时执行。通过受保护的通道将 `state/pair.json` 内容交给自己的桌面端，在“自有设备推理”粘贴并核对地址、指纹和 NVIDIA GPU。配对码只用一次，十分钟到期。勿将文件加入版本库、日志或聊天。服务重启后未使用的配对码失效，已完成配对和设备身份保留。节点从不自动重放状态未知的操作。

```sh
./node --control "$PWD/state" pause
./node --control "$PWD/state" resume
./node --control "$PWD/state" revoke "$PEER_ID"
```

暂停拒绝新任务。需要撤权时从 status 读取对应的配对 ID，再执行 revoke。停用登录自启和监听时执行 `systemctl --user disable --now orange-personal.service`。保留私有状态，避免丢失设备身份。恢复时执行 `systemctl --user enable --now orange-personal.service`。

后端更新导致摘要不匹配时，服务会停止。核对安装来源、重新验证并更新版本锁后再启动。出现隔离状态或缺少回收证据时先检查 GPU 进程与任务记录，禁止直接清空数据库后复用资源。

## 已批准的计划任务

使用支持 V2 的桌面和节点。配对后在“自有设备推理”选择设备，打开“设备计划任务”。输入每一步的问题、可选的检查文字和输出上限。如需附带上一条回答，逐步勾选。预览后逐项批准，再提交一次。确认节点接收后可以退出桌面。重新打开后在原设备下点击“同步结果”，不会再次提交推理。

- 计划按预览时的本地时间确定起始与截止时间，节点需要保持时钟准确和服务可用。只有排队中的步骤可在重启后续做。执行状态不明时不自动重发，资源回收不明也不会直接复用 GPU。
- V2 在节点私有 SQLite 暂存输入及必要的中间回答，未另行加密。终止后移除输入，最终回答最多保留 24 小时。撤销配对会移除该配对的正文和结果。具体限制见[计划协议](../../contracts/personal-node/README.md)。
- 旧版 6ab6945 仅处理单次请求，不支持计划。现有服务安装目录不会被新安装器覆盖。切换版本前应先核对未完成的任务及设备状态，保留旧程序与配套安装器。不要同时用两个实例占用同一 GPU。此测试包不包含模型、驱动和系统服务配置。

## 独立执行一次已核对的文本任务

`text-once.py` 是用户手动启动的客户端，不安装守护进程，仅对支持的个人 NVIDIA 节点使用固定 0.5B 模型。准备一个专用的一次性配对文件，先在节点本机通过 status 独立核对设备指纹和私有 HTTPS 地址，设置 `DEVICE` 和 `ENDPOINT`。在客户端脚本所在目录执行以下命令。不要复用已有桌面配对码。

```sh
job="$HOME/.local/share/orange-single-task"
printf '%s' '请用一句话回答这个问题' | python3 -I text-once.py "$job" prepare --offer "$HOME/.local/share/orange-personal/state/pair.json" --endpoint "$ENDPOINT" --device "$DEVICE"
```

逐字核对输出的文本、设备、模型、有效期和上限。决定执行时将本条摘要填入 `APPROVAL`。在有效期内使用当前已登录用户的临时任务运行。个人节点需要保持在线。任务完成与否请通过原编号查询。

```sh
systemd-run --user --collect --property=NoNewPrivileges=yes --property=RuntimeMaxSec=200 /usr/bin/python3 -I "$PWD/text-once.py" "$job" run --approve "$APPROVAL"
python3 -I text-once.py "$job" result
python3 -I text-once.py "$job" revoke
```

最后一条命令撤销配对并清除设备上的回答，执行前确认已使用结果。客户端私有目录包含本次凭据，禁止分享。发送结果未知时只查询，不能用同一条批准再次下发。若配对中断，使用节点本机 status 和 revoke 核对该 peer。此方式不会申请免登录常驻，完整注销或关机后的运行未验证。程序不执行来自用户文本的命令、文件编辑和项目构建。

## 从 6ab6945、625dbbe 或 0f3c179 离线切换及回滚

适用于使用旧版配套安装器安装的用户服务。切换程序仅支持上面三个已锁定的来源版本及本次发布版。它不启动服务、不改监听地址、不替换模型或配置，也不清空任务数据库。升级后设备可接收明确批准的文本计划。若不希望节点暂存输入，请继续使用单次任务。

1. 在解压的新包目录运行 `sha256sum -c SHA256SUMS`，并核对包来源。先确认没有正在运行的任务。切换前取消排队任务并删除保留的计划回答和远程工作区副本，等待资源回到空闲。执行历史仍使用原目录。若需开启或关闭工作区或设备池，先从原服务撤销所有现有配对，防止旧授权获得新权限。
2. 以原节点账户登录，按原版本设置 `PREVIOUS=6ab6945` 、`PREVIOUS=625dbbe` 或 `PREVIOUS=0f3c179`。执行 `systemctl --user stop orange-personal.service`，确认节点停止后运行 `python3 -I switch-node.py upgrade --previous "$PREVIOUS"`。启用工作区时加 `--workspaces`，启用算力池时加 `--pool`。两个选项均默认关闭，回滚也恢复为关闭状态。旧程序和旧安装器保留在安装根目录内的 `rollback-$PREVIOUS` 子目录。切换中断后，保持停止状态，重新运行同一命令或执行回滚。
3. 运行 `systemctl --user start orange-personal.service`，通过本机 status 核对设备、地址、GPU 和隔离状态。需要回退时，先完成第 1 步，再停服务，执行 `python3 -I switch-node.py rollback --previous "$PREVIOUS"`，然后按同样流程重新启动和核对。
4. 不要绕过旧包指纹、任务和资源检查。离线切换不能替代数据库备份。若有未确认的执行、残留配对口令或隔离中的资源，先按原版本的诊断与恢复流程核对。

已用四个实际二进制文件在隔离目录和测试数据库验证切换、拒绝及中断恢复。未在现有常驻服务上做就地升级。
