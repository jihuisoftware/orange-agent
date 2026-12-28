# 在隔离副本中测试和修复

仅用于你信任的个人开发工程。匹配本版的 Orange-Project 工具在 Mac 上执行固定测试命令，测试进程不连接网络。它不会在原目录安装依赖，不接受模型提供的程序路径、命令行或脚本。测试本身是可执行代码，选择项目前请检查来源。

| 工程 | 输入目录 | 本机工具与限制 |
|---|---|---|
| Rust | Cargo.toml、Cargo.lock、src、tests 及获准工作区成员 | 使用原有离线、冻结依赖的 Cargo 测试。只考虑可达的生产模块。 |
| Dart | pubspec.yaml、lib、test | 普通 Dart 包使用本机 SDK 和离线依赖，先编译，再执行最多 8 个 test 下的 *_test.dart 入口。大型 Flutter 包请在工作台使用限定测试。 |
| Python | pyproject.toml、src、tests | 独立安装的 Python 3.12。先检查全部选定文件的语法，再以隔离模式运行标准库 unittest，发现 tests 下的 test_*.py。仅支持标准库与本地模块。 |
| TypeScript | package.json、src、tests | TypeScript 6.0.3 严格类型检查，Node 22.23.2 执行 node:test。只接受 ES 模块和可直接擦除的类型语法，测试入口为 tests 下的 *.test.ts。使用固定的 Node 类型、内置及本地模块，不执行 npm 脚本，也不加载工程的 tsconfig 或 node_modules。 |

Python 和 TypeScript 工程的两个目录均只保留对应语言的源码。请把依赖、编译产物、缓存和生成物放在目录外。暂不支持嵌套、跳过、待办和重名测试。工作区内的测试、清单和包入口声明不能作为脚本修复目标。一个工程中同时有多种清单时，选择具体子包的根目录。

1. 启动 Orange-Project，在终端选择自己的工程并同意配对。按需从可信安装位置设置 `ORANGE_PYTHON`、`ORANGE_NODE` 或 `ORANGE_CARGO` 的绝对路径。桌面授权同一目录，输入一次性配对码。
2. 点击「运行测试」。失败后可以选择「隔离修复并复测」。工具重新核对快照和测试集合，根据失败用例名称给文件排序，轮流检查算术、比较、布尔及常用 min/max 边界。最多可把 4 份文件的改动一起复测。核对原用例集合，已通过的测试不得回退。最多 24 个候选、4 处表达式修改，仅覆盖受支持的语句模式。不会把项目交给模型或外部服务。
3. 编译失败时，面板会单列诊断，测试计数为零。在关联项目的「根据编译错误修订并复测」中，可以选择读取报错源码并准备本机草稿。当前支持部分 Python 返回语句缺右括号及 TypeScript、Rust、Dart 简单函数返回类型不符。源码被截断、原文重复或诊断不明确时请手动修订。核对函数接口和每份草稿，再点「在隔离副本中验证补丁」。准备草稿不会改写源码、执行测试或调用模型。编译成功且原项目中的测试全部通过后才能查看写入提案。后续复测须匹配首次通过的测试清单。回滚时重新编译原件并核对原来的错误。
4. 通过后逐文件审阅差异，再单独批准写入。审批绑定本次版本，旧审批不能重放。回滚需要重新核对。测试不能通过、工具失联或原件变化时，请检查报告并重新选择。
5. Flutter 的本机 Codex 方案见[失败测试修复](codex-adapter.md#根据失败测试连续修复)。

## 开发验证

开发环境的 TypeScript 工具链从 npm 本地缓存读取。缓存中需有 `typescript@6.0.3`、`@types/node@22.20.7` 和 `undici-types@6.21.0` 的原始归档。脚本使用 `typescript.lock.json` 中的摘要核验，缺失时停止，不自动联网。开发时直接启动助手可先执行 `python3.12 -B scripts/project_typescript.py`，将输出目录设为 `ORANGE_TYPESCRIPT_DIR`。工具包启动器使用随附的 archives 目录。

在桌面工程目录准备与源码匹配的开发版桥接及 orange-project 后，运行以下命令。测试仅处理脚本自己创建的临时工程，逐项检查批准与回滚。

```sh
python3.12 -B scripts/check-script-projects.py --desktop --node "$HOME/.nvm/versions/node/v22.23.2/bin/node"
```

追加 `--coupled --chain` 验证四种语言的跨文件修复，或用 `--coupled --compiler` 验证编译错误修订。追加 `--coupled --chain --panel` 可单独验证 Python 三文件桌面操作。批准前相对 HEAD 必须无差异，批准后只出现审阅过的修改，回滚后再次核对 HEAD 和全部文件。
