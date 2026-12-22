# 个人桌面版本与更新

在快速导航中选择“版本与更新”，或按 ⌘0 跳转后展开面板。显示当前桌面版本、构建号、macOS 版本、应用签名标识、Worker 与 Runtime 来源、应用和模型服务各自的系统要求。未通过完整性检查或原生通道不可用时，不提供下载。

## 本地核验

本版仅启用本地开发包核验。选择“核验已下载的开发包”，可核对已固定的测试充值版与钱包版。二者虽然都显示 0.1.0，实际签名标识、桥接 ABI 和归档摘要不同。

- 选择原始归档时，通过不跟随链接的文件描述符读取，核对大小、摘要及读取期间的文件变化。归档匹配不代表已经检查解包后的应用签名。
- 选择解压后的 .app 时，校验 macOS 代码签名、嵌套代码、应用标识和已固定的签名摘要。此检查不启动目标程序，也不授予生产安装或回退权限。
- 供给状态仅来自当前已配对的个人设备面板。状态超过七秒、授权失效、页面不完整或连接异常时，不确认已排空。可通过“核对设备与接单策略”转到供给面板。管理接单与排空仍需对应权限和单独确认。
- 排空表示停止接收新派单并等待当前任务完成。账户下已无任务不能证明本机独立 Worker 已退出。请另行核对本机进程。桌面关闭、停用本地模型、暂停接单和停止 Worker 分属不同操作。

## 发行与下载边界

默认的[构建策略](../config/personal-update.json)将 feed 设为 null。本地包不连接网络更新源。若要启用在线检查，需在签名前固定 HTTPS 来源、十位 Apple 团队标识和 Base64 格式的 32 字节 Ed25519 公钥。当前应用必须通过代码签名检查并匹配该团队和应用标识。Flutter 不提供修改更新地址、公钥或签名要求的入口。

原生通道只提供以下四项操作。

| 调用 | 输入与行为 |
|---|---|
| desktopUpdateStatus | 只读核验本应用的签名、实际版本、平台与模型服务要求 |
| inspectDesktopPackage | 请求系统文件选择器，检查已固定开发归档或应用，不返回路径 |
| checkDesktopUpdate | 读取已绑定来源上的 /desktop/macos-arm64/manifest.json |
| downloadDesktopUpdate | 仅传入用户已确认的完整清单 SHA-256，使用系统保存面板选择新文件，下载到应用私有临时目录并复核后导出 |

更新清单外层包含 payload 与 signature 两个 Base64 字符串。签名对象为 ASCII 域分隔符 `orange.desktop.update.v1`、一个零字节与 payload 解码后的原始字节。内外层 JSON 都必须使用 UTF-8、按 ASCII 键排序、无空白、斜线不转义。拒绝未知字段、重复字段、过期、未来签发、超过七天的有效期、过旧序号及同序号不同内容。设备偏好中只保留最高序号、其摘要、最低安全构建号和已撤销构建号集合。后续清单不得降低安全下限或撤回已有的撤销记录。清空本机偏好会移除此本地历史，不能据此承诺防止整机快照回滚。

| 清单字段 | 语义 |
|---|---|
| schema、bundle、platform | 1、dev.orangeagent.orangeDesktop、macos-arm64 |
| version、build、minBuild | 版本字符串、新构建号、最低安全构建号，构建号为正整数 |
| minProtocol、maxProtocol | 能覆盖当前协议版本的闭区间 |
| minimumOS、modelOS | 应用、内置模型服务各自的最低 macOS 版本 |
| sequence、issued、expires | 发布序号、签发时间、到期时间。时间为 Unix 秒 |
| revokedBuilds、rollbackBuilds | 不允许使用的构建和明确允许回退的构建。撤销及安全下限优先 |
| archive、size | 归档 SHA-256 小写十六进制与字节数，上限 96 MiB |
| worker、runtime | 配套 Worker 的 SHA-256 与 Runtime 源码提交 |

归档地址只能来自已固定来源，路径按 /desktop/macos-arm64/ 加归档摘要和 .tar.gz 构造。传输使用独立的临时会话，拒绝跳转、超限、错误状态和不完整文件。下载之前和导出之前重新验证清单签名、有效期、兼容要求、版本和摘要，任意变化均终止。不覆盖已有文件，不执行所选应用，不自动安装到系统。回退提示只表示清单是否允许保留当前构建。实际回退仍需重新验证原包、业务状态和数据兼容性。

## 本地测试

执行 `python3.12 -B scripts/check-desktop-update.py <已验证归档目录>`。测试使用真实的两份本地开发包、临时随机签名密钥和进程内 URLProtocol 替身，不访问正式服务。追加 `--app <解包后的应用路径>` 可核对包内只读更新探针。使用 `flutter test --no-pub test/personal_update_panel_test.dart test/personal_supply_test.dart` 检查界面与供给数据来源。

[本机升级与回退演练](macos-desktop-distribution.md)使用临时目录。真实发布者签名、在线更新服务、系统安装、真实系统回退和非 macOS 平台尚未认证。
