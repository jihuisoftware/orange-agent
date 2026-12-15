# 个人 Linux GPU 节点

适用于 Ubuntu 24.04 x86_64、单张 NVIDIA 显卡和 Python 3.12，使用本机已有的 Ollama 0.40.10 所附 llama-server 与 CUDA 12 库。该开发包只接受 Qwen2.5-0.5B-Instruct Q4_K_M 单次文本推理。节点不会接收工作区、工具执行权、支付授权或自动续发的任务。

## 安装一次

由普通用户在受信任的私有局域网中运行。准备已解压的 6ab6945 Linux 调试包，目录中应有 `node`、`run-llama12` 和单独复制的 `qwen2.5-0.5b-instruct-q4_k_m.gguf`。在服务器仓库中运行以下命令，提前设置 `KIT` 为该目录、`NODE_IP` 为本机固定私有 IPv4 地址。

```sh
python3 -I distribution/personal/linux-node.py install "$KIT" --ip "$NODE_IP" --port 43138
```

安装器校验程序、模型、启动脚本和指定的两个后端文件。其他动态依赖由测试机管理。已有服务或数据目录时拒绝覆盖。不要将服务暴露到公网。用户登录后由 systemd 启动，异常退出时等待 20 秒再试。完整注销后不保证运行。安装器不会打开 linger、改防火墙或创建配对码。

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
