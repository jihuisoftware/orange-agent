# Orange Agent 个人服务开发包

本地 macOS ARM64 验证使用三个程序。用户 API、Worker 网关和供给 Worker 分别按需运行。用户 API 仍包含历史共享路由。本包只验证个人场景，不能据此认定其他功能已隔离或通过验收。

## 验证与启动

1. 先将 `shasum -a 256 <压缩包路径>` 的结果与独立回执核对。解压后进入 `orange-platform`，执行 `python3.12 -I verify.py`。包内清单只能核对完整性。生产签名和公证尚未完成。
2. 使用独立的本机开发 PostgreSQL 数据库和已配置的个人 OIDC 服务。将 `config/user-oidc.example.json` 复制到包外的私有目录，按部署环境替换占位符。配置文件权限为 0600，目录权限为 0700。不要把真实凭据放入本包。
3. 在启动进程的私有环境设置 `DATABASE_URL` 和 `ORANGE_USER_CONFIG_FILE`。配置中的登录回调和用户 origin 需与开发部署一致。首次迁移只允许使用空库或经验证的个人版 114、115 开发库，已存在其他分支的 115 迁移时请停止。
4. 运行以下命令启动本机用户 API。前端连接要求在固定地址提供受信任的 HTTPS。下列回环端口是 API 后端端口，不能直接用作桌面 TLS 入口。

```sh
export ORANGE_ENV=development
export ORANGE_USER_BIND=127.0.0.1:43123
bin/orange-user-api --migrate-development
bin/orange-user-api
```

5. 有供给任务时，先按 `config/worker-gateway.example.json` 准备独立的 mTLS 配置，设置 `ORANGE_WORKER_GATEWAY_BIND` 和 `ORANGE_WORKER_GATEWAY_CONFIG` 后启动 `bin/orange-worker-gateway`。Worker 主机需要经过登记、授权和模型校验，用 `bin/orange-worker /absolute/path/to/private-worker.json` 启动。不要在同一端口重复运行两个网关。当前归档不包含设备凭据、用户数据或模型权重。

## 本机桌面 HTTPS 入口

开发包内提供 macOS 专用的前台转发程序。使用普通账户运行，保持 User API 只监听 127.0.0.1。在包外的私有目录中提供证书 `cert.pem` 和私钥 `key.pem`，目录权限为 0700、私钥权限为 0600。证书需覆盖 127.0.0.1，使用前请确认系统浏览器及桌面客户端信任签发者。不要关闭证书验证。启动命令如下。

```sh
python3.12 -I job-ingress.py --tls /absolute/path/to/private-tls --api-port 43123
```

程序使用系统 Apache，在 `https://127.0.0.1:43122` 开放桌面配对、登录回调、作业和账户只读查询。只允许配对接口接受 POST 和 DELETE。个人登录 origin 与 OIDC 回调地址须与此入口一致。进程使用临时配置，不修改系统 Apache 配置或信任库。停止时按 Ctrl+C。若该端口已由其他服务占用，请先核对部署，不要并行启动第二个入口。仅用于本机开发，不能用于公开部署。

## 桌面登录与作业恢复

可在桌面“个人账户”里展开“恢复个人远程作业”，选择“登录并配对桌面端”。系统浏览器需要信任部署提供的 HTTPS 地址。完成登录后，核对浏览器和桌面端的配对编号，仅在发起请求的设备上粘贴三分钟内有效的配对码并确认。服务端只授权本人作业状态和费用查询，最长十分钟。断开授权后重新登录才可继续查询。授权不会给桌面端签发用户登录 Cookie。

版本 126 以个人版 115 的迁移历史为基础，迁移目录共有 116 个文件。编号 116 至 125 保留给已暂停的独立分支。旧 115 分支校验值不一致时拒绝迁移。不要修改数据库中的迁移历史来消除冲突。

## 手动准备短期作业密钥

在私有目录运行 `python3.12 -I personal-key.py prepare job.json --scope jobs:read --label 本机查询 --ttl-seconds 600`。授权必须由已登录的同一用户确认，登记时仅发送输出的校验请求，并带个人会话、Origin 和 CSRF 验证信息。参见 [作业接口](contracts/openapi/personal-job-recovery.v1.json) 和 [认证约束](docs/user-job-queries.md)。关闭桌面窗口不会停止供给，已有订单按原编号查询。正式服务切换、生产数据迁移与多域接管尚未验收。
