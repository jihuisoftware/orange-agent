# Cargo 来宾离线验收

本目录的 cargo_layer.py 与 scripts/check-frozen-cargo-vm.py 仅用于本人 Linux KVM 设备的离线实验。独立实验工具不注册节点路由、端口或服务。构建 24 的桌面多包工具在 macOS 本机执行。自构建 25 起，新增面向远程提交的 --cargo-vm 模式，操作方式见 README.md。

## 复测准备

使用本目录 README 中的要求。先在专用私有临时目录内通过 build.py 离线生成 vm 子目录。Cargo 增量层依赖官方 rustup 1.97.1 的 x86_64-unknown-linux-gnu 归档。来源为 https://static.rust-lang.org/dist/2026-07-16/cargo-1.97.1-x86_64-unknown-linux-gnu.tar.xz ，放在临时目录根。原始 SHA-256 和来宾增量层摘要固定在 cargo_layer.py。仅使用通过原始字节校验的编译器与 itoa 归档。

构建 24 配套的 Orange-Project 工具含 workspace 样例和 archives/itoa-1.0.18.crate。保留原始样例，另在可写副本中审核并批准模型给出的两个函数修改。将副本 crates/labels/src/lib.rs 和 crates/review/src/lib.rs 分别复制为临时目录中的 labels.rs 和 review.rs。只使用自己的测试数据。设 LAB 为上述临时目录的绝对路径，SAMPLE 为原始 workspace 路径，CRATE 为 itoa 归档路径。

在服务端源码目录运行 `python3 -I scripts/check-frozen-cargo-vm.py --dir "$LAB" --sample "$SAMPLE" --crate "$CRATE"`。脚本复核原镜像、工具和依赖摘要，再串行启动四个内存来宾。原文两项通过、两项失败。已批准候选四项通过。依赖版本改变或错误校验值均需在测试执行前停止。脚本打印原文、候选的输入摘要，供核对 Mac 和 Linux 测试的是同一批内容。完整的跨设备提交仍需扩展节点与桌面协议。

## 限制

仅针对固定的双包验收工程和一份锁定的第三方依赖。来宾不挂载宿主文件夹，没有网络设备。Cargo 只在来宾中由非特权账户运行。固定配置放在 /rust/config.toml，构建产物只写入 /work。来宾编译和测试分两步执行，输出限 8192 字节。没有对任意工作区或不可信代码做安全认证。
