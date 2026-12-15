# 个人桌面存储与跨版本验收

[桌面使用说明](studio-preview.md) 中的“存储与备份”只适用于本机个人资料。测试必须使用独立临时目录。无需指向用户真实数据目录。

## 数据边界

- personal-jobs.sqlite 保留原始会话和每份备份的独立随机密钥。conversation-backups.sqlite 存储不可修改的 AES-256-GCM 密文。每个密钥只使用一次，认证数据绑定格式、备份、会话、项目和源版本。原项目、会话的外键删除同时移除密钥。撤权后仍有项目记录时，读取和恢复均重新检查原权限版本。
- 恢复要求原会话头仍存在，当前没有未确认发送。用同一 SQLite 事务核对源版本、备份版本、新会话和消费标记。跨库写操作用 ATTACH 和回滚日志，未确认事务从日志恢复。删除旧版本建立的源记录后，只能确认清理没有对应密钥的密文。有效备份不在清理范围。
- 本功能可以恢复对话内容损坏或误改时保存的历史轮次。不能替代异机备份。没有个人库或其密钥时不要清理失效备份，先保留完整目录。旧系统备份、整库快照或已另存副本不在删除范围。
- 容量统计不遍历工作区。文件长度与物理分配可能不同。数据库检查使用单独连接，执行结构与外键核对，长查询使用 SQLite 进度回调限制。逐会话选择后另验密文。低空间保护只作用于明确列出的入口，实际 I/O 失败仍可能发生。

## 开发复测

在桌面工程根目录使用已锁定的环境。SERVER 指向有本机运行环境的服务端目录，MODEL_HOST 指向个人模型服务，PREVIOUS 与 APP 分别是构建 18、19 应用包的绝对路径。测试仅使用已安装的 0.5B 模型。

```sh
cargo test --locked --offline -p orange-desktop-bridge --lib -- host::resources:: host::studio::snapshots::
CARGO_TARGET_DIR="$PWD/target" python3.12 -B scripts/check-model-storage-pressure.py
python3.12 -B scripts/check-chat.py --resources --previous-build18 "$PREVIOUS" \
  --runtime "$SERVER/.local/model-runtime" --model-host "$MODEL_HOST" \
  --bridge "$APP/Contents/Frameworks/orange_desktop_bridge.framework/orange_desktop_bridge"
```

压测脚本仅使用 24 MiB 的临时 HFS+ 镜像，停止后卸载。合成文件只验证缓存错误与重试。跨版本测试核对构建 18 的签名和桥接库摘要，从固定提交归档中临时取出配套生成客户端。真实应用包内的桥接库按 18、19、18、19 的顺序打开同一份临时数据。另一个子进程在双库写入未提交时退出。验收覆盖回滚日志、删除后的密钥失效和新授权不能读旧内容。未安装或切换用户实际使用的应用。省略 --previous-build18 将不包含跨版本检查。
