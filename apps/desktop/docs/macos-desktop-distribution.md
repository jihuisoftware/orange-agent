# macOS 桌面 Release 开发包

在 macOS arm64 服务环境准备好仓库固定的 Flutter、Rust、pub 缓存及审核过的模型服务组件后，执行 `python3.12 scripts/package-desktop-release.py`。构建机需要支持 APFS 文件克隆，私有模型缓存与真实用户数据单独管理。构建器从本仓库一个完整 Git 提交解包到两个不同的干净目录，核验受管 Runtime，分别执行离线 pub 安装与 Flutter Release 构建。

当前 Rust 桥接目标是 aarch64-apple-darwin。构建只为子进程启用 FLUTTER_MACOS_ARM64_ONLY，使目标与工具链锁一致。桥接库在链接时就采用最终框架安装名。Xcode 的 Release 阶段剥离本机调试对象路径并在外层签名前完成资源嵌入。沙箱、用户选定文件读写和网络客户端权限保留，打包验收会拒绝带有 get-task-allow 的 Release。

归档放在 `.local/desktop-distributions/`，文件名包含内容摘要。核对旁附 JSON 的 SHA-256，将包解压到自选目录。可在该目录运行只读安装自检。

```sh
orange_desktop.app/Contents/MacOS/orange_desktop --verify-installation
```

自检在 Flutter 引擎及用户工作区初始化前从应用自身的 Frameworks 装入 Rust 库，读取公开 FRB 内容哈希后退出。发行脚本核对这个值与固定 Dart 绑定一致，并对解包前后应用执行 codesign --verify --deep --strict。两次归档逐字节相符才保留成功记录。失败时会记录有差异的文件，原应用包及签名维持实际构建结果。

本包使用本机开发签名。当前验收平台为 macOS 27.2.1 arm64，应用和内置模型后端分别声明最低系统版本，启动模型前还需满足后端要求。开发包不包含权重。公证、Developer ID 分发和其他操作系统另行验收。

## 本地升级与回退演练

从仓库根运行以下命令，两个参数依次为已验证的旧版和候选版归档。

```sh
python3.12 -B scripts/check-desktop-upgrade.py \
  /path/to/orange-desktop-macos-arm64-58fd7028a6750186.tar.gz \
  /path/to/orange-desktop-macos-arm64-b377cea82ea04aba.tar.gz
```

脚本只接受本次演练固定的两个完整 SHA-256。它在临时目录解包，执行 macOS 签名检查和桥接只读自检。切换版本时先记录待确认版本和上一个可用版本，复验成功后才确认。若中途退出，新进程优先验证上一个版本。负例在临时副本中修改受签名保护的资源，预期看到 codesign 拒绝该副本，随后验证旧版可用。

这两份开发包使用同一 Runtime，演练只验证本地包切换。未启动用户工作区，未迁移用户数据，也未替换系统应用。公开更新还需要独立的发布者身份验证、更新清单、防降级策略、兼容性检查及后台任务排空。

## 充值版与钱包版的同版本号演练

目前两个开发包都声明版本 0.1.0。使用归档完整摘要、应用目录内容、Worker 配套版本、受管 Runtime 和原生桥接 ABI 识别各自的构建，避免仅凭显示版本决定升级或回退。仓库内的[本地演练清单](../config/desktop-rehearsal.lock.json)只信任这两个已验证的开发构建。脚本还固定清单摘要，不会加载外部更新源。

在桌面仓库根目录执行以下命令。参数按充值版、钱包版排列。

```sh
python3.12 -B scripts/check-personal-upgrade.py \
  /path/to/orange-desktop-macos-arm64-0321c2ea10fa8a0e.tar.gz \
  /path/to/orange-desktop-macos-arm64-1bf2be75d818b15f.tar.gz
```

两份归档在临时私有目录内解包。每次选择候选或回退目标都核对完整内容与签名，并通过只读探针确认桥接 ABI。演练包含切换后进程异常退出、重新选择上个已验证版本、确认新版、主动回退、交换两个有效应用、修改已签名资源、重复日志字段和错误归档。脚本不修改系统安装位置、服务端数据库或用户工作区。该结果只适用于本地已固定的版本对，不表示实际桌面已有发布者签名、更新下载或自动安装能力。
