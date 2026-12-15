# 自有设备池复测

对应 [桌面使用说明](studio-preview.md)。节点使用服务端提交 ded7623 的 V4 协议，桌面固定副本在 config/owned-pool.lock.json。以下命令仅用于独立测试环境。服务器不修改已有设备的配置，不接入试点交易服务。

## 本机

使用锁定的 Rust 和 Flutter 环境，SERVER 为服务端工作树，RUNTIME 指向已核验的 0.5B CPU 目录。NODE 为同版本的 macOS 个人节点，BRIDGE 为当前桌面框架中的 orange_desktop_bridge 文件。自行构建可用锁定的 debug 库。运行目录为桌面工作树根目录。

```sh
python3.12 -B scripts/verify-owned-node.py
python3.12 -B "$SERVER/scripts/check-pool-node.py" --binary "$NODE" --runtime "$RUNTIME"
python3.12 -B scripts/check-owned-pool.py --node "$NODE" --runtime "$RUNTIME" --bridge "$BRIDGE"
```

节点检查需要 --pool，默认关闭时必须返回 404。桌面测试创建两份临时配置和配对，实际执行两次推理。第一个节点在选择目标前暂停，提交到另一台后将它停机再重启。仅用户确认的原设备接收问题，暂停后恢复不能复用旧票据。输出仅在临时测试目录检查，任务删除后撤销配对。0.5B 模型复述随机文字可能出错，需记录原始失败类别，不能把模型完成状态单独作为正确答案。

## Linux NVIDIA

需要已授权的独立测试设备、固定的 0.5B 权重、空闲 GPU、现有个人服务与配套后端。仅在设备没有其他工作时进入测试。SSH_TARGET 和 SSH_SOCKET 由测试人员提供，用于已经认证且主机身份已经核对的 SSH 控制连接。LINUX_NODE 为 Linux 开发包中经核对的 node 文件。脚本只创建临时目录和短时回环转发，不会切换现有服务。不要传入平时使用的配对文件。

```sh
python3.12 -B "$SERVER/scripts/check-private-pool-linux.py" \
  --socket "$SSH_SOCKET" --target "$SSH_TARGET" --linux-node "$LINUX_NODE" \
  --local-node "$NODE" --desktop "$PWD" --bridge "$BRIDGE" --runtime "$RUNTIME"
```

复测只证明一个 Mac CPU 加一个 Linux GPU 的单次授权与恢复。设备池直接使用私有连接，不是计费市场。该检查不证明机器断电重启、并发多卡、真实长期负载或公网部署可用。
