# 个人 Linux 节点 · Rust 测试虚拟机开发预览

适合自己的 Ubuntu 24.04 x86_64 测试机和可信的个人项目。仅在独立前台进程开启，不自动升级常驻节点。不要用于公有 Worker、多人共享或生产部署。运行需要普通用户已具备 KVM 权限。当前设备只有 0.5B 本机模型配置，项目测试不用模型。

## 准备环境

先核对外层归档摘要，解压到新建私有目录，在包根运行 `sha256sum -c SHA256SUMS`。已有个人 Linux 节点需在本机完成初始配置并保留工具及模型文件。脚本与配置均由设备所有者控制。不要使用 root，不要更改现有服务状态目录。

需要 Python 3.12、curl、dpkg、GCC 13.3.0 和 glibc 静态开发库。预留 4 GiB 可用内存和 3 GiB 临时磁盘空间。虚拟机固定为 1 vCPU、3072 MiB RAM，独立内存盘，每个任务重新创建。无数据盘、主机目录挂载或网络设备。来宾使用 UID 1000 编译和运行，输入只读。宿主 45 秒超时。并发最多一份工作区任务。仍需保持系统和虚拟化组件更新，版本不匹配应停用并重新审核，不能直接修改摘要。

在包根运行以下命令。第一条下载命令仅获取固定版本的 Ubuntu 和 Rust 包。已有经核验的缓存可以直接从离线检查开始。

```sh
umask 077
VMKIT=distribution/personal/rust-vm
python3 -I "$VMKIT/fetch.py" deps
python3 -I "$VMKIT/fetch.py" --offline deps
python3 -I "$VMKIT/build.py" deps vm
PIN=489351039a52cb764b2735d63c00de8f708eb011f638500f51c30fba319770c3
echo "$PIN  vm/profile.json" | sha256sum -c -
```

Linux 端两个独立验证命令只使用本机回环和临时状态。第二项会终止自己的临时节点以验证恢复。

```sh
CONFIG="$HOME/.local/share/orange-personal/config.json"
python3 -I scripts/check-personal-rust-vm.py --binary ./node --vm vm --pin "$PIN" --config "$CONFIG"
python3 -I scripts/check-rust-vm-interruption.py --binary ./node --vm vm --pin "$PIN" --config "$CONFIG"
```

## 可选的 Cargo 多包任务

运行单库任务不需要以下步骤。启用离线多包任务须先构建上面的 vm，再在同一私有目录执行下列命令。fetch.py --cargo 另外获取 Rust 官方 Cargo 1.97.1，已有对应归档时可加 --offline。不会改动原 vm。

```sh
python3 -I "$VMKIT/fetch.py" deps --cargo
python3 -I "$VMKIT/cargo_layer.py" --base vm --output cargo-vm --cargo deps/cargo-1.97.1-x86_64-unknown-linux-gnu.tar.xz --archives archives
CARGO_PIN=bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74
echo "$CARGO_PIN  cargo-vm/profile.json" | sha256sum -c -
python3 -I scripts/check-personal-cargo-vm.py --binary ./node --config "$CONFIG" --vm cargo-vm --sample workspace
```

下面启动节点时追加 `--cargo-vm "$PWD/cargo-vm" "$CARGO_PIN"`。可与 --rust-vm 同时启用。它们共享一个执行槽。关闭 Cargo 选项后不再接收新 Cargo 任务。确认状态中的 cargo_vm 指纹。请确保仅有自己信任的配对，本选项对该私有节点已授权的配对生效。

桌面构建 40 可选择 Cargo 根目录。命令行则在下面 prepare 示例中将 --source 和其后参数替换成 `--source "$PWD/workspace" --cargo-vm "$CARGO_PIN" --delay 30`。程序按清单枚举整个支持范围，务必逐项审核。含根清单、根锁文件、成员清单、各包 src 和 tests 下的 Rust 文件。最多 16 个包、96 个文件、单文件 64 KiB、合计 2 MiB。显式成员和如 crates/* 的单层通配可用。内置示例的预期结果是 2 项通过和 2 项断言失败。测试结果只展示，不写回本机源码。

来宾预装 7 个固定归档及许可材料，支持 itoa 1.0.18、form_urlencoded 1.2.2、percent-encoding 2.3.2、ryu 1.0.23、memchr 2.8.3、base64 0.22.1、fnv 1.0.7。直接依赖和间接依赖均须匹配版本及摘要，也支持成员间路径依赖。其他 registry 版本、未锁定或越界依赖、项目构建脚本、自定义目标和 Git 依赖不支持。Cargo 在无网来宾中用 --frozen --offline 分两步构建和测试。报告中 compile_exit、test_exit 和逐目标结果共同决定 verdict，编译错误不会计为运行测试。请不要把任务状态 completed 用作通过标识。

默认应用入口为 `src/main.rs`，可与 `src/lib.rs` 共存。暂不支持 `src/bin` 和自定义目标。运行 Cargo 的 `--workspace --tests`，不执行文档测试。来宾内部的编译记录和测试日志合计上限为 128 KiB，输出到桌面的测试日志上限仍为 8 KiB。节点通过 Cargo 报告的测试程序与源码路径核对每个测试目标，缺失或重复时拒绝返回可验收结果。

## 使用

新建一个仅供预览使用的配置副本。以下设置只在 Linux 回环端口运行。端口冲突时另选空闲的本机端口。此进程也包含个人推理路由，未选定个人设备和单独批准时不要发起模型调用。不要同时用两个节点调度同一张 GPU。

```sh
mkdir -m 700 demo
python3 -I - "$CONFIG" <<'PY'
import json,sys
from pathlib import Path
cfg=json.loads(Path(sys.argv[1]).read_bytes())
cfg.update(bind="127.0.0.1:43358",allow_private_lan=False)
with open('demo/config.json','x') as out:json.dump(cfg,out)
PY
./node "$PWD/demo/config.json" "$PWD/demo" --workspaces --rust-vm "$PWD/vm" "$PIN" --pair
```

在独立终端查看 `./node --control "$PWD/demo" status`，核对 rust_vm 和设备身份。配对信息在 demo/pair.json，仅限本人私有传递。Mac 客户端需经已授权的 SSH 连接将同一回环端口转发到本人设备，保留 HTTPS 证书校验。分别设置 OFFER 为私有配对文件的绝对路径，DEVICE 和 ENDPOINT 为设备端显示的身份和地址，PIN 为上面的固定值，CLIENT 为在项目之外的新建状态路径（由 prepare 创建）。以下使用包内三个真实领域库文件。

```sh
TOOL=distribution/personal/workspace.py
python3 -I "$TOOL" "$CLIENT" prepare --offer "$OFFER" --device "$DEVICE" --endpoint "$ENDPOINT" --source "$PWD/crates/domain" --rust-vm "$PIN" --delay 30 src/identity.rs src/price_units.rs
python3 -I "$TOOL" "$CLIENT" upload --approve "$UPLOAD"
python3 -I "$TOOL" "$CLIENT" execute --approve "$EXECUTE"
python3 -I "$TOOL" "$CLIENT" result
python3 -I "$TOOL" "$CLIENT" export --sha256 "$RESULT"
python3 -I "$TOOL" "$CLIENT" delete
python3 -I "$TOOL" "$CLIENT" revoke
```

逐条执行。核对清单后分别用上一次输出的 upload、execute 和 sha256 设置 UPLOAD、EXECUTE 和 RESULT。execute 确认 queued 后可以关闭客户端。重连时先查询原编号。unknown 不自动重放。删除和撤权清除服务器上的内容，已导出的个人副本由用户管理。完成后用 Ctrl+C 退出预览，原有个人服务保持原样。

## 结果边界

- 单库模式仅支持 `src/lib.rs` 和显式选定的 1 至 16 个 src 下的 UTF-8 Rust 模块。每份最多 64 KiB，附加模块合计最多 256 KiB。Rust 1.97.1 的 rustc --test 使用 2024 edition 与 musl 目标，无 Cargo 依赖解析、build.rs、集成测试目录、远程终端或宿主文件写回。
- completed 表示已经收到运行报告。判断测试必须同时检查 `tests_passed` 和 `verdict`。只有 passed 为通过。compile_error、test_failed、incomplete 分别表示编译错误、测试失败、零测试或跳过测试。测试报告来自提交的程序，不能充当第三方可信证明。日志超过 8192 字节、进程异常或无法确认输出会拒绝报告。
- 若虚拟机未启用、工具链或镜像摘要有变、文件类型不符或 KVM 不可用，停止操作。没有宿主执行降级路径。此能力不适用于公开算力市场。Flutter 仍可独立使用 Wasm 文件统计。
