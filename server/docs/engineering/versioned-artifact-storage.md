# 版本化对象存储与下载授权

User API 可从 `ORANGE_ARTIFACT_S3_CONFIG` 指定的私有 JSON 文件读取 S3 配置。原本使用 `ORANGE_ARTIFACT_ROOT` 的本地文件配置继续可用。每个进程选择一种后端。已有文件系统根保留自己的数据库标识，切换后端需要另行迁移已有内容。

```json
{
  "endpoint": "https://storage.example.invalid",
  "region": "us-east-1",
  "bucket": "orange-private",
  "prefix": "development/artifacts",
  "credentials_file": "/private/orange/artifact-credentials.json"
}
```

配置及凭据文件由运行账户持有并设置为 0600。凭据格式为 `access_key`、`secret_key` 和可选的 `session_token`。生产形态的端点使用 HTTPS；开发测试允许显式回环 IP 上的 HTTP。为该根分配专属私有前缀。写入账户需要查询桶版本配置，以及该前缀的读写、复制、列举版本和精确版本删除权限。只读服务使用各自的低权限凭据，须能查询版本配置及读取同一前缀的根标记和已固定对象版本。

| 进程 | 配置变量 |
| --- | --- |
| User API 与内置 Worker 写入路径 | `ORANGE_ARTIFACT_S3_CONFIG` |
| 独立 Worker Gateway 只读路径 | `ORANGE_ARTIFACT_S3_CONFIG` |
| 云 Host Gateway | `ORANGE_CLOUD_HOST_ARTIFACT_S3_CONFIG` |
| Admin 支持读取 | `ORANGE_ADMIN_SUPPORT_S3_CONFIG` |

第一次打开根时由写入服务确认桶已启用版本控制，在 PostgreSQL 中保存根标记身份，在对象提供商中以条件写入创建对应标记。重启及读取会核对固定标记版本和内容。相同数据库和同一存储根只允许一个写入进程持有 PostgreSQL 会话锁。

现有上传接口保留原有 upload_id、容量预留及确认流程。S3 写入取得具体暂存版本，校验声明的 SHA-256 后从该版本复制到独立发布键。服务端固定复制响应中的目标版本，重新读取该版本并核对内容，最后通过现有数据库事务检查当前授权、删除状态和传输有效期。读取、分段读取和删除均使用保存的提供商版本。

已登录客户端向 `POST /api/v1/owners/{owner}/uploads/{upload}/download-authorizations` 提交 `version_id`，并发送 Origin、CSRF 及幂等头。只有当前可读且已发布的版本可以获得 GET 链接。Worker 生成的结果还需与成功作业的交付引用相符。重试必须使用原请求键，回复中的到期时间不会因此后移。客户端应核对版本、字节数及 SHA-256，并将返回的 URL 作为临时凭据处理。

停止授权或逻辑删除后，平台拒绝新签发。已签发的链接最多 60 秒后无法发起新的读取，已经获得的响应和下载副本不能收回。Worker 的租约签发仍需单独验收。

## 用户直传与断线恢复

客户端先通过已有接口建立带有 upload_id、长度和 SHA-256 的上传记录。取得逻辑 version_id 后，可在该上传记录下使用以下接口。团队写入需要当前成员和内容写权限。Worker 输出有单独的租约授权边界。

| 方法 | 上传记录下的相对路径 | 用途 |
| --- | --- | --- |
| POST | `/upload-authorizations` | 以稳定请求键和 version_id 取得五分钟暂存 PUT；已发布时返回当前可用版本。 |
| GET | `/upload-authorizations` | 根据原 upload_id 恢复当前请求者最近的传输及原请求键。 |
| GET | `/upload-authorizations/{transfer}` | 查看具体传输、已观测或已确认的提供商版本，不返回签名 URL。 |
| POST | `/upload-confirmations` | 以 transfer_id 作为幂等键，提交逻辑 version_id 和明确的 provider_version。 |

PUT 仅允许写入平台分配的暂存键，签名包含准确的 Content-Length、SHA-256 校验头、If-None-Match 和归属元数据。首次成功后，对同一键的重复 PUT 会被条件写拒绝。调用方应先查询原传输，使用观测到的版本进行确认。状态 `unconfirmed` 表示平台还没有观测到完整版本，网络中断时不能据此断定提供商未收到请求。

确认在 PostgreSQL 中固定源版本，按该版本读取和校验，通过 CopyObject 生成独立发布版本。复制响应丢失时，重试核对已有目标的归属、版本、长度和完整摘要。只有原传输及当前权限仍有效，才会写入 available。重新提交同一上传或恢复确认不会产生新的任务或账本分录。

暂存容量一直保留到已签发 PUT 到期。清理使用带归属的零字节条件写标记封住该键，按确切版本删除暂存数据，确认后才归还这部分容量。标记只包含传输用随机标识，不包含文件内容。发布副本按独立保留策略处理。


## Worker 按执行租约下载模型输入

Worker Gateway 使用只读 S3 配置。要启用直连，在执行 Worker 进程设置 `ORANGE_WORKER_ARTIFACT_DOWNLOAD_ORIGIN`，值为对象服务的精确来源，例如 `https://storage.example.invalid`。来源不含路径或尾随斜线。开发环境允许显式回环 IP 的 HTTP。未配置时沿用现有 mTLS 分段读取。启用直连的 Worker 需要支持 `AuthorizeInputDownload` 的 Gateway、schema 90 和启用版本控制的桶。先升级数据库及 Gateway，再启用 Worker 配置。

执行已启动后，Worker 用设备证书、当前会话、租约、命令和输入描述申请 GET。Gateway 固定提供商对象版本。授权受租约、会话、证书、作业截止时间和 60 秒上限共同约束。重试同一授权沿用最初的截止时间。Worker 核对响应的版本、长度、SHA-256、模型版本和请求摘要，随后通过 mTLS 再次检查执行权限，成功后才把模型请求交给执行器。删除输入或丢失租约时，已下载的数据也不能越过这道检查。签名链接在过期前可能仍可被存储服务接受，应当作为临时凭据保护。模型执行器只接收验证后的模型请求。

本路径适用于单一的 JSON 模型输入，上限 256 KiB。语音输入沿用自身的授权流程。本地联调使用以下命令，数据库连接和测试身份文件由开发环境预先准备。

```sh
python3.12 scripts/check-s3-source.py --artifact-versions --worker-input \
  --weed-binary .local/seaweedfs/weed --database-url-file .local/database-url \
  --identity-config .local/identity/user-config.json
```

在 macOS ARM64 上，可用 `python3.12 scripts/check-packaged-worker-input.py` 验证当前提交的本地发行包。工具从已验证的归档解包并启动 Worker 与 User API，使用指定版本的本地 llama.cpp 和 GGUF 模型执行一项 CPU 推理，再核对已授权用户读到的结果字节、摘要及对象版本。要复测历史包，可传入 `--archive` 和发行记录中的完整 `--sha256`。开发数据库、身份、模型及离线存储工具通过 `--fixtures` 指定。测试只使用本机私有对象存储与开发账户。
