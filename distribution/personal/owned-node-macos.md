# Orange Agent 个人节点 · Mac 本机 CPU

此包供 Apple Silicon Mac 开发验证。仅监听本机回环地址，不向局域网开放服务，不连接市场，也不收取费用。需要 Python 3.12 和本机已有的通用 Qwen 0.5B GGUF。桌面端可配合构建 53 使用。程序使用本地开发签名，未公证。

## 第一次启动

1. 在下载目录用 `shasum -a 256 -c SHA256SUMS` 核对文件。解压后进入 `orange-platform` 目录。请勿移动或单独替换其中的程序。
2. 先停止占用相同端口的旧测试节点。以下示例使用独立的短路径私有状态目录，请将 `MODEL` 改成自己的模型绝对路径。启动器会验证模型及包内文件，不会下载权重。

```sh
umask 077
MODEL="/absolute/path/to/qwen2.5-0.5b-instruct-q4_k_m.gguf"
python3.12 -I owned-node.py --state "$HOME/.orange-node-local" --model "$MODEL" --port 43139 --pool --workspaces
```

`--pool` 允许已配对的客户端查询可用性。`--workspaces` 允许单独批准的文件摘要工作区。两项均可省略。Mac 节点不提供 Linux 虚拟机编译能力。启动本身不会生成配对文件或授予任务权限。

3. 在另一终端进入同一目录，用以下命令查看状态并生成一次性配对文件。

```sh
python3.12 -I owned-node.py --state "$HOME/.orange-node-local" --control status
python3.12 -I owned-node.py --state "$HOME/.orange-node-local" --control pair
```

在桌面“自有设备推理”选择状态目录中的 `pair.json`，核对地址和设备指纹后再批准配对。不要分享凭据。单次推理、计划步骤和工作区操作各自需要批准。计划和必要的中间结果在私有状态目录内暂存，未额外加密。

## 暂停、退出与恢复

将控制命令末尾的 `status` 改成 `pause`、`resume` 或 `stop`。暂停不取消当前推理。正常退出请使用 `stop` 或前台 Ctrl+C，等待完成回收。撤销某个配对用桌面“撤销配对”或 `--control revoke <配对编号>`。

如果节点在推理中意外退出，独立监督进程会在发现连接关闭后停止本次模型并等待退出。若两者同时退出，本包的 CPU 后端也会在输入管道关闭后自行退出。可在原解压目录中检查本机状态。

```sh
python3.12 -I owned-node.py --state "$HOME/.orange-node-local" --check-recovery
```

检查不会启动模型、申请配对、删除记录或恢复任务。看到 `ready_to_recover` 时，请用原启动命令重启。节点将重新核对执行锁、原进程是否已退出、实例及文件身份、密钥摘要和套接字状态。证据齐备后才清理遗留文件，随后资源管理器仍会独立检查。启动输出中的 `engine_recovered` 为 true 表示完成遗留引擎清理，不表示原推理成功。

在桌面选择“联网核对设备”，按原任务编号查询结果。结果未知时不自动重跑，若确实需要重新执行，须新建请求并单独批准。重启会使未使用的旧配对文件失效。

若提示 `Busy`，先用 `--control status` 确认是否已有节点运行。监督进程回收期间请等待，稍后再试。若检查提示 `unconfirmed`，请保留原状态，不要删除锁、篡改运行记录或根据历史 PID 结束进程。在引擎完成启动前中断可能没有足够证据，节点会拒绝复用。整机断电、其他后端和 GPU 恢复尚未验证。
