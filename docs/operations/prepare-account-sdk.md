# 独立准备账户 SDK 的构建输入

在服务端仓库运行 `python3.12 scripts/prepare-account-sdk-inputs.py --fetch`。该命令按 `sdk/typescript/package-lock.json` 和 `sdk/toolchain.lock.json` 获取当前平台的 TypeScript 编译器及 Python 构建 wheel，核对实际编译器版本和文件摘要。临时安装目录随命令结束清除。供后续离线构建使用的输入保存在服务端的 `.local/account-sdk-npm` 与 `.local/account-sdk-wheelhouse`。

已有官方 npm 缓存和固定 wheel 时，可使用 `--wheel-source /path/to/setuptools-84.2.1-py3-none-any.whl` 在离线环境导入。此后运行 `python3.12 scripts/prepare-account-sdk-inputs.py` 即可离线复验。Rust 工具链、Cargo 依赖和 Python 版本须与本仓库锁定环境一致。

从已提交的源码执行以下命令，可分别打包两次、从归档安装三个客户端，并用已配置的开发数据库核验两笔 0.5B 结算。SDK 功能验收使用独立的服务端缓存。若要额外联测历史版本，传入已验证的上一份 `--prior-release` 及其 `--prior-sha256`，并启用 `--legacy-server`。

```sh
python3.12 scripts/check-account-sdk.py --npm-cache .local/account-sdk-npm --wheelhouse .local/account-sdk-wheelhouse --environment .local --settled-earnings
```
