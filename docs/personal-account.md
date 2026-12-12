# 桌面读取个人平台账户

在桌面顶部打开“快速导航”，选择“个人账户”。macOS 也可按 ⌘4，其他平台的快捷键为 Ctrl+4。返回任务输入框用 ⌘1 或 Ctrl+1。切换位置保留当前草稿和工作区授权，输入密钥后可通过“清除密钥和结果”立即清空个人数据。

在用户 Web 的账户页登记钱包或预算读取密钥，然后展开桌面的“个人平台账户”，核对服务地址与读取权限，输入密钥并点“读取账户”。结果显示令牌实际所属的个人账户。预算支持分页，所有微积分使用规范十进制字符串，能保留超过 JavaScript 安全整数范围的金额。

面板先向桌面宿主核对服务地址。地址核对失败时可点“重新核对服务地址”；核对成功后才显示密钥输入框。钱包、预算和供给收益显示期间每五秒重新读取。若网络断开，面板清除上次显示的数值；连接恢复后可用当前密钥点“读取账户”。密钥已撤销时，输入框会清空。切换桌面宿主后，需重新核对地址并输入对应的开发证书和密钥。


目标来自桌面源码里的 `config/personal-account-origin.json`，通过原生桥返回给界面。部署构建时使用唯一、规范的 HTTPS origin。在公网部署上将 allow_local_development_certificate 设为 false；变更部署配置后重新生成绑定清单并构建桌面包。

本机开发默认连接 `https://127.0.0.1:43122`。可先运行下列命令，为同一开发 Web 服务准备回环 TLS 叶证书及独立的公开根证书。程序将叶私钥、叶证书和公开根放在选定的私有目录。随后将用户 Web 的 ORANGE_USER_TLS_DIR 指向该目录，在桌面“本机开发证书”中粘贴 ca.pem 的公开内容。系统信任库无须改动。Rust 客户端仍核对服务器证书与 IP，且不会跟随重定向。

```sh
python3.12 scripts/prepare-personal-account-dev-tls.py --output .local/personal-account-tls
```

Wallet 密钥访问 GET /api/v1/automation/account/wallet，Budgets 密钥访问 GET /api/v1/automation/account/budgets。FRB 暴露 personalApiEndpoint、readPersonalWallet 和 readPersonalBudgets 三个调用。每次读取独立验证当前 Host 句柄，固定目标、方法和凭据用途。预算翻页接受经过校验的游标及 1 至 100 的页大小。单次响应最多 64 KiB；同进程最多同时进行四次账户读取。UI 在折叠、切换 Host 或应用进入非活跃状态时清除令牌和结果，晚到响应须匹配原界面代次。密钥仅用于个人元数据读取，无法据此签发密钥、提交任务或付款。

[锁定的生产者契约](../config/personal-api-contract.lock.json) · [本地读取接口快照](../contracts/personal-account/read-operations.json)

可在桌面和服务端各完成本地双构建后执行下列验收。命令核验归档摘要，解出实际服务端和桌面框架，检查应用签名和桥 ABI，使用独立临时数据库读回金额、分页和撤销结果，最后驱动同一桌面源码构建的 macOS 测试窗口。

```sh
python3.12 scripts/check-installed-personal-account.py --server-repo ../orange-agent-server --environment ../orange-agent-server/.local --native-app
```

在“个人预算”中可核对每笔预算的关闭状态。面板按原预算编号显示未结束作业数、冻结、已消费的整数微积分和已登记的关闭编号。零费用作业也可能尚未结算。打开详情时，应用每五秒向固定的个人账户服务复核；更换密钥、折叠面板、切换应用或撤销密钥后会清除相关结果。此入口使用现有的 `budgets:read` 权限。

## 本机诊断

从快速导航选择“本机诊断”，或在 macOS 按 ⌘9。点击“预览本机诊断”可查看即将导出的 JSON。macOS 上选择“另存为 JSON”后，再在系统保存窗口确认路径。关闭预览或取消保存会放弃本次导出。其他桌面平台可选择预览中的文字手动复制。

预览只包含操作系统类型、可读取的版本号、共享内核修订、逻辑处理器数、可用读写工具数量，以及当前宿主最近 20 次不同的模型状态。模型错误只保留预定义的错误码，无法识别的值显示为 `unknown`。诊断在本机生成，不自动上传。运行状态在预览期间发生变化时，重新打开预览可取得新的快照。
