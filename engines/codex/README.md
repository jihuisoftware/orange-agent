# Codex 稳定版引擎

本机开发目标为 Apple Silicon macOS。默认 Orange 路径无需安装引擎。Codex 在独立进程中执行，Orange 管理授权、上下文、预算、取消和结果提交。桌面只接纳编译时指定的程序摘要。运行时路径无法改变这个摘要。

## 目录

| 路径（相对 Orange 根目录） | 用途 |
|---|---|
| `engines/codex/source/codex-rs/` | 可在 IDE 直接打开的上游 Rust 源码。先看 `cli/src/main.rs`、`app-server/src/` 和 `core/src/`。 |
| [engines/codex/patches/](patches/README.md) | 经审阅的定制补丁，随 Orange 提交。 |
| `.local/engines/codex/` | 独立工具链、Git 对象、依赖、构建产物和暂存目录。 |
| [core/agent-adapter/](../../core/agent-adapter/src/) | Orange 维护的引擎接口、模型转接与权限校验。 |

源码副本和缓存均由 Git 忽略。第一次运行引擎命令时，若只有旧的桌面缓存，会将它整体迁到根目录。若两处都有缓存则保留旧目录，使用根目录。迁移后已打开的终端需要重新载入下方的环境变量。

## 开发

在 Orange 仓库根目录执行。首次构建需要 Git、Python 3.12、rustup、Xcode 和网络。检查需要 Orange Rust 离线依赖。当前个人版验证使用已授权 Ubuntu 的 Qwen3.5 9B。先在本地配置指向该 SSH 主连接的 `ORANGE_ADAPTER_TEST_HOST`（用户名和主机），再在同一终端运行。

```sh
./dev engine status codex
./dev engine fetch codex
./dev engine build codex
export ORANGE_ADAPTER_TEST_HOST="${ORANGE_ADAPTER_TEST_HOST:?请先配置已授权的私网测试主机}"
adapter_socket="$(server/.local/ubuntu-ssh open)" && \
  ORANGE_ADAPTER_TEST_SOCKET="$adapter_socket" ./dev engine check codex --offline
./dev engine stage codex --offline
```

- `fetch` 将固定提交导出到 `engines/codex/source/`，并核对文件、可执行位和符号链接。首次执行 `build` 或 `check` 也会自动准备源码。此目录用于阅读和搜索。实际编译使用独立的干净副本，只应用 `patches/` 中按名称排序的补丁。
- `build` 使用[构建配置](engine.toml)和[源码锁](../engines.lock)。首次安装独立的最小 Rust 工具链。默认只用两个编译任务。Codex 的 Cargo 工作区独立于 Orange。
- 个人版构建会映射本机源码与 Cargo 缓存路径。`dev-small` 下，`age` 及其资源加载库 `rust-embed` 使用相同的发行配置，将翻译资源嵌入程序并保留整数溢出检查。构建与缓存复核会拒绝含本机主目录或源码目录的程序。旧版缓存不满足这一要求时需重新运行 `build` 和 `check`。
- 官方发布提交的 Cargo.lock 可能还将工作区包标为 0.0.0。仅在构建副本替换这些占位版本，验证变更前后的摘要，再执行 `cargo build --locked`。V8 绑定源码取自上游锁定的 Git 提交，预编译 V8 静态库和绑定文件按该提交的 MODULE.bazel 核对。无需自行构建 Chromium。
- 引擎源码、补丁、目标、Rust、SDK、编译器、配方和配置决定构建缓存。命中缓存时再次核对程序及许可摘要。适配器变化后需重新 `check`，不必重新编译引擎。
- `check` 运行模型问答、只读 MCP、未命中和停止调用。9B 路径只转发临时 Unix 套接字，验证后端和模型摘要、账号锁、显存与退出状态。只发送内置合成输入。设备不可用时停止，不回退到本机。两个环境变量均省略时仍保留旧版 CPU 检查路径，当前验收请显式使用上方 9B 配置。失败的候选不能进入 `stage` 或导出开发环境。仔细检查日志，未确认的调用不能当成已完成。
- `stage` 只准备待嵌入 macOS 应用的目录。其中 `Helpers/codex` 与 `Resources/Licenses/Codex/` 对应应用的 Contents 子目录。未执行应用签名或分发。正式发布需先完成第三方许可清单和内层签名，绑定签名后的文件摘要，随后进行整包签名和独立安装验证。

在已配置的 Flutter 开发终端中载入通过检查的程序。首次切换引擎需重建原生桥接，热重载不会更新 Rust 编译常量。

```sh
engine_env="$(./dev engine env codex --offline)" && eval "$engine_env"
cd apps/desktop/apps/desktop
flutter run -d macos --no-pub --dart-define=ORANGE_CODEX_PREVIEW=true
```

## 主动升级

`./dev engine update codex` 查询官方仓库的数字稳定标签，解析带注释标签对应的提交，排除预发布版本和降级。核对上游版本，独立构建并通过本机检查后才切换源码目录和源码锁。若本地参考副本有改动，将停止替换并保留改动。请先将修改保存到参考目录外，再运行 `fetch`。提交前审阅锁文件差异。已经运行的应用不受此命令影响。需要回退时恢复已审阅的旧锁后执行 `fetch` 和 `check`。普通 Orange 构建不会查询最新版本。

`--offline` 要求本地已有源码、工具链和依赖。`--ssh` 只对该次 GitHub Git 操作使用本机已配置的 SSH，保持主机密钥校验。其余依赖通过原有官方 HTTPS 来源下载。独立测试命令为 `python3.12 -IB scripts/test_engine.py`。
