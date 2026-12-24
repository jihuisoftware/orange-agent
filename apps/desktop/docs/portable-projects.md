# 在隔离副本中测试和修复

仅用于你信任的个人开发工程。匹配本版的 Orange-Project 工具在 Mac 上执行固定测试命令，测试进程不连接网络。它不会在原目录安装依赖，不接受模型提供的程序路径、命令行或脚本。测试本身是可执行代码，选择项目前请检查来源。

| 工程 | 输入目录 | 本机工具与限制 |
|---|---|---|
| Rust | Cargo.toml、Cargo.lock、src、tests 及获准工作区成员 | 使用原有离线、冻结依赖的 Cargo 测试。只考虑可达的生产模块。 |
| Python | pyproject.toml、src、tests | 独立安装的 Python 3.12。以隔离模式运行标准库 unittest，发现 tests 下的 test_*.py。仅支持标准库与本地模块。 |
| TypeScript | package.json、src、tests | 已验证 Node 22.23.2。包需声明 type 为 module，使用可直接擦除的类型语法和 node:test，入口为 tests 下的 *.test.ts。仅支持内置和本地模块，不运行 npm 脚本。 |

Python 和 TypeScript 工程的两个目录均只保留对应语言的源码。请把依赖、编译产物、缓存和生成物放在目录外。暂不支持嵌套、跳过、待办和重名测试。工作区内的测试、清单和包入口声明不能作为脚本修复目标。一个工程中同时有多种清单时，选择具体子包的根目录。

1. 启动 Orange-Project，在终端选择自己的工程并同意配对。按需从可信安装位置设置 `ORANGE_PYTHON`、`ORANGE_NODE` 或 `ORANGE_CARGO` 的绝对路径。桌面授权同一目录，输入一次性配对码。
2. 点击「运行测试」。失败后可以选择「隔离修复并复测」。工具重新核对快照和测试集合，用规则搜索算术、相等与大小比较运算符的有限修改。每个候选都执行原测试，最多 24 个候选。不会把项目交给模型或外部服务。
3. 通过后逐文件审阅差异，再单独批准写入。审批绑定本次版本，旧审批不能重放。回滚需要重新核对。测试不能通过、工具失联或原件变化时，请检查报告并重新选择。
4. Flutter 的本机 Codex 方案见[失败测试修复](codex-adapter.md#根据失败测试连续修复)。

## 开发验证

在桌面工程目录准备与源码匹配的开发版桥接及 orange-project 后，运行以下命令。测试仅处理脚本自己创建的临时工程，逐项检查批准与回滚。

```sh
python3.12 -B scripts/check-script-projects.py --desktop --node "$HOME/.nvm/versions/node/v22.23.2/bin/node"
```
