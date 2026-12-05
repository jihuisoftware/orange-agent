# 启动本机开发平台

先按发行回执校验并解包平台归档。将 `config/development-roles.example.json` 复制到操作者的配置目录。文件中的相对路径以这份配置所在的目录为基准。启动前准备开发 PostgreSQL、用户与 Admin 各自的 OIDC 配置、Worker 网关证书、托管 Host 网关证书以及私有对象目录。数据库连接文件保存一行连接串，访问权限设为 0600。

```sh
python3.12 -I platform-role.py describe /path/to/development-roles.json
python3.12 -I platform-role.py run /path/to/development-roles.json user-api
```

每个独立角色在前台运行，可交给服务管理器监督。示例用三个进程运行四个监听器：用户 API 同时承载 Worker 网关，Admin API 和托管 Host 网关分别使用自己的进程。共同承载时，Worker 网关与用户 API 共用数据库连接池及产物写入器。将 `worker-gateway.placement` 设为 `standalone` 并提供其 `database_url_file`，即可单独运行只读网关。

对象存储可选 `artifact_root` 或 `artifact_s3_config`。版本化对象存储与本地目录沿用各服务原来的授权与租约边界。开发环境中的 Redis 可由现有依赖编排启动，Job 和 outbox 的权威记录保存在 PostgreSQL。每个 API 和网关只监听配置中的回环地址。浏览器 HTTPS 入口、OIDC 重定向与两个静态站点使用各自配置的 origin。

在提供算力或托管工作区的机器上，分别添加 `worker` 或 `cloud-host-node` 角色并指定 `config_file`。这些进程只获得自己的配置入口。启动器不从父进程复制数据库、商户或管理员凭据。每个角色启动时都会复核归档内的文件摘要。

Linux 用户服务可以用以下命令生成对应角色的单元。文件仅包含启动器路径、部署配置路径和角色名。服务管理器发送 SIGINT 使服务正常关闭，启动失败按单元的重试限制处理。生成单元无需修改系统配置。[systemd 服务命令参数规则](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html)

```sh
python3.12 -I platform-role.py systemd /path/to/development-roles.json admin-api
```

### 存活与就绪

在用户 API 或 Admin API 的回环监听端口请求 `GET /livez`，HTTP 服务可响应时返回 204。部署工具可用 `GET /readyz` 检查同一个业务连接池是否能查询到可写主库。两个端点响应体均为空，响应禁止缓存。数据库只读、连接失败或查询超过两秒时，就绪检查返回 503，并给出一秒的重试提示。并发请求共享进行中的查询，下一次独立探测会重新读取数据库。

出现就绪错误时应停止向该实例分派新请求，保留原请求的幂等键。恢复后重新探测，再按原键核对或提交。业务处理继续在自己的数据库事务内检查权限、报价与冻结。OIDC、对象存储和设备执行资格有各自的检查。[HTTP 探针契约](../../contracts/openapi/service-health.v1.json)

### 重复部署与激活顺序

使用可信渠道取得归档、SHA-256 与发行源码提交。归档内的 `config/deployment-inputs.json` 列出 Linux 运行环境、开发 PostgreSQL、Redis、OIDC 的固定镜像摘要和本机 S3 测试服务的二进制摘要。安装器使用已准备的依赖。开发签名包可先用随包签名核验器检查签名与公钥指纹。创建一个属于部署账户的 0700 安装目录，将数据库连接文件、OIDC 配置、私钥和对象数据放在版本目录外。

```sh
python3.12 -I install-platform.py --archive "$ARCHIVE" --sha256 "$APPROVED_SHA256" \
  --source "$APPROVED_SOURCE" --directory "$INSTALL_ROOT" --database-url-file "$PRIVATE_DATABASE_FILE"
```

安装器在锁内验证归档、目标平台、每个文件的摘要和权限。候选存入 `releases/<归档摘要>`，随后调用候选二进制执行已有数据库的 SQLx 迁移。迁移成功才会原子切换 `current`。切换版本时提供 `--previous <当前归档摘要>`，可防止过期部署操作覆盖并发更新。重复安装同一版本会复核现有文件和数据库迁移。校验或迁移失败会保留原指针，已暂存的新版本可在修复问题后重试。

通过 `current/platform-role.py` 生成单元或运行服务；已有进程在服务管理器重启它之后才使用新版本。应用升级不创建或替换外部数据库、密钥与用户数据。数据库迁移只向前执行。已提交的迁移在后续故障后仍保留，跨不兼容版本的回退需要独立的恢复验收。

## 使用已迁移的数据库

完成安装迁移后，可在 `user-api`、独立的 `worker-gateway` 和 `cloud-host-gateway` 的角色配置中设置 `"schema_mode": "verify"`。启动器将该选项传给监听进程。运行账户只需读取迁移历史，并保有该角色原本所需的业务访问权。缺失迁移、校验和值变化、失败或额外版本会阻止监听。与 User API 共进程的 Worker 网关继承 User API 的设置。省略此字段沿用自动迁移，显式设置 `"apply"` 也使用原开发模式。
