# Orange 本机平台服务开发包

目标为 macOS arm64。构建回执记录实际构建系统，其他 macOS 版本需单独验证。包内含六个本机进程、对应数据库迁移、接口契约和示例配置。用户服务与管理服务各自验证身份。准备独立的开发 PostgreSQL 和 OIDC 服务，向每个进程提供所需私有配置；已存在的开发环境可直接复用。模型、证书、数据库内容和服务账号均由部署者另行准备。

先使用旁附构建回执的 SHA-256 校验整个归档，再解压并运行 `python3.12 -I verify.py` 复核内容。首次连接专用开发数据库时，服务运行内置 SQLx 迁移。建立私有对象根目录时设为 0700。凭证配置文件置于 0700 的目录，文件权限 0600。

| 入口 | 配置与启动 |
| --- | --- |
| bin/orange-user-api | 设置 ORANGE_ENV=development、DATABASE_URL、ORANGE_USER_CONFIG_FILE 和 ORANGE_USER_BIND。按需设置 ORANGE_ARTIFACT_ROOT、ORANGE_AUDIO_METER_CONFIG 或已审核的计量器配置 |
| bin/orange-admin-api | 设置 ORANGE_ENV=development、DATABASE_URL、ORANGE_ADMIN_CONFIG_FILE 和 ORANGE_ADMIN_BIND。管理 OIDC 客户端及管理会话独立 |
| bin/orange-worker-gateway | 设置 ORANGE_ENV=development、DATABASE_URL、ORANGE_WORKER_GATEWAY_BIND、ORANGE_WORKER_GATEWAY_CONFIG，并提供专用 mTLS 证书。独立 Gateway 使用对象只读入口；需要输出写入时，由用户服务共同承载网关并共享对象写入器 |
| bin/orange-worker | 参数为节点自己的私有开发配置文件。设备证书、已审核模型、进程程序和用户授权需分别准备。进程在前台运行 |
| bin/orange-cloud-host-gateway | 设置 ORANGE_ENV=development、DATABASE_URL、ORANGE_CLOUD_HOST_BIND 和 ORANGE_CLOUD_HOST_TLS_DIR。平台 Host 使用独立的身份 CA |
| bin/orange-cloud-host-node | 设置 ORANGE_ENV=development 与 ORANGE_CLOUD_HOST_CONFIG，使用独立的平台 Host 配置和本机 OCI/gVisor 执行池。宿主只接收平台工作区租约。启动参数和证书部署见包内云 Host 文档 |

在两个终端分别运行 `bin/orange-user-api` 与 `bin/orange-admin-api`。服务监听各自的开发回环地址。包内保留契约、固定模型和审核连接器的目录描述。实际使用某一可选后端前，需单独安装其运行环境和权重。读取用户接口需用户会话，管理操作仍遵守独立 MFA、双人批准和审计规则。

发行验收使用一次性 PostgreSQL 数据库与实际本地 OIDC 发现，启动解包后的用户和管理进程并检查独立入口、匿名拒绝、一个已授权的开发用户会话、迁移及停机。Worker 与云 Host 的运行资格还取决于对应的设备、凭证、隔离环境和单独的集成证据。

包内 config/user-oidc.example.json 和 config/admin-oidc.example.json 给出独立的开发客户端、回调 origin 与 ACR。将示例复制到本机私有配置目录，分别填入对应客户端的私有 secret。config/worker-gateway.example.json 列出 Worker 网关需要的证书路径。

用户 API 和 Admin API 可分别设置本机回环指标端口。指标字段、取消语义和启动示例见[本机 HTTP 指标](docs/local-http-metrics.md)。

用户 API 和 Admin API 支持分层启动配置及 --describe-config。配置字段、错误分类、重试语义与作业关联方式见[配置与诊断](docs/engineering/api-configuration-diagnostics.md)。

schema 67 为个人与组织任务提供状态版本，旧客户端可以继续使用原取消接口。读取、条件取消、幂等重试及升级行为见[作业状态与版本](docs/engineering/job-state-revisions.md)。

用户作业的持久事件支持 HTTP 快照和只读 WebSocket。反向代理需将 /api/v1/owners/*/jobs/*/events/ws 的升级请求传给同一个用户 API，并保留浏览器 Origin。确认、游标和关闭语义见[作业事件](docs/engineering/owned-job-events.md)。

数据库维护随包提供[关键表与事务说明](docs/database/transactions-and-retention.md)和[业务键字典](docs/database/transaction-keys.json)。升级前请核对迁移版本与目标数据库。

用 `python3 reconcile-wallets.py --database-url-file <本地数据库连接文件>` 可从复式分录重新汇总钱包的七个余额字段。购买来源的作业预留与退款预留都计入 reserved_purchased，供应者待释放收益按分录中的供应者匹配。一个 PostgreSQL 快照同时读取账本与钱包。输出按字段报告差异数量；退出码 0 表示本次读取一致，2 表示存在差异，1 表示检查未完成。历史直接拨入的夹具余额会显示为差异，应先查清来源。此命令只读，不生成调账分录。

接管或恢复前，加上 `--include-pending-jobs` 可在同一个只读快照中核对未结 Job。命令检查预算冻结总量、原报价与所有者、提交幂等回执、原冻结分录的资金来源、各所有者三类 Job 冻结余额的覆盖情况，以及未结 Job 是否已出现结算或释放分录。购买积分的退款冻结按独立分录账户处理。零金额 Job 也须保留原冻结交易。输出仅含各类差异的数量；发现差异返回 2。正在对账的数据库仍须保持写入隔离，放行还需独立核对租约、撤权及删除墓碑。 对于 Unix 套接字，可将连接文件参数换成 `--socket-dir <私有目录> --database <库名> --user <只读角色>`；端口默认为 5432。目录须归当前操作系统用户所有且仅该用户可访问。

切换写库时先隔离旧写端、停止两侧的新 Worker 接入和派单，再执行 `python3 reconcile-wallets.py --worker-cutover --database-url-file <本地数据库连接文件>`。命令在同一个只读快照核对钱包、未结 Job 和 Worker。即使租约已过期，处于 offered、started、unknown 的尝试仍阻止放行。对于 closed 和 rejected，命令分别核对原清理回执与事件、拒绝确认与启动记录。未过期的会话或已签发的 Worker 输入下载授权也阻止放行。输出只含计数。退出码 2 时保持写入关闭，根据原操作与受信设备回执核查，等签发的访问权到期后复查。退出码 1 表示权限、架构或读取失败。退出码 0 只覆盖该快照内的检查项。存储隔离、云端工作区、外部付款和多卡物理回收各需单独核验。

迁移 108 支持为个人或团队账户绑定唯一写登录和递增代际。新代际无法使用先前未提交的报价创建 Job，已接受的 Job 保留原始归属。[账户写入归属、切换命令和错误处理](docs/operations/owner-write-authority.md)

商户账务的物理接管还可分别使用 `--capture-merchant-witness` 与 `--compare-merchant-witness <源端见证文件>`。两个选项都沿用同一组本地连接参数。停止应用写入后，从源端执行采集，将标准输出写入受信存储。随后在候选写库上读取原见证进行比对。它在单一只读快照内对测试商户的购买、退款、争议、事件、钱包及复式分录共 19 张表按主键排序，再按行计算摘要。输出只含物理库身份、WAL 位置、行数及摘要；审计登录需要这些表的 SELECT 权限和 `pg_catalog.pg_control_system()` 的 EXECUTE 权限。同一物理数据库、目标 WAL 位置已达到见证位置且所有表相符时返回 0，差异返回 2；读取或格式错误返回 1。表内容一致仍须结合独立见证确认 WAL 历史、旧端隔离和外部商户状态。此检查适用于同一集群的物理复制，逻辑导入的新库需要另一套迁移核验。

`bin/orange-worker probe-gpu` 在本机生成 NVIDIA 设备身份与显存读数。支持的字段、缺失读数和退出码见[设备预检](docs/worker/nvidia-inventory.md)。

私有对象根的备份恢复使用随包提供的 `recover-private-artifacts.py`。它在新建的隔离数据库离线迁移并重放签名删除清单，完成后关闭数据库连接。恢复回执仅覆盖指定对象根。[操作说明与开放流量前的核对范围](docs/security/quarantined-private-root-recovery.md)

开发设备签发方可从独立进程调用 `bin/orange-worker-gateway issue-one`。包内提供 `config/worker-device-issuer.example.json`。该进程只准备已经获用户或团队管理员授权的证书，设备还需完成一次性兑换。[签发、激活与撤销](docs/worker/development-device-issuer.md)

设备端可运行 `bin/orange-worker redeem-enrollment`。包内的 `config/worker-redemption.example.json` 列出私有配置字段。[设备证书安装](docs/worker/device-certificate-install.md)

包内 `licenses/inventory.json` 按 Cargo.lock 列出注册表依赖、校验和、声明许可及实际通知文件。缺少包内许可原文时使用发布提交中内容可核对的上游补充，实际文本与来源一同归档。

For model registration and activation on the development platform, follow `docs/model-registry-drafts.md`. Set `ORANGE_MODEL_REVIEW_PUBLIC_KEY_FILE` on the Admin process to the absolute path of the trusted Ed25519 public key. The reviewer can sign an inspected report offline using `python3.12 scripts/sign-model-certification.py --help` from the unpacked archive. Supply the signed report through the Admin model directory. Activation requires independent approval; existing jobs retain their original accounting when a model is withdrawn.

解包后可用 `python3.12 scripts/estimate-region-capacity.py config/regional-capacity.example.json` 估算分区数据库连接、模型分发、日志、备份及主机预算。[容量工作表](docs/operations/regional-capacity.md)

使用 `platform-role.py` 和部署角色清单可启动解包后的服务，并为各角色生成 systemd 用户单元。[角色配置与启动命令](docs/operations/development-role-stack.md)

由单独账户执行安装迁移时，可在用户服务、独立 Worker 网关、云 Host 网关的角色配置中设置 `"schema_mode": "verify"`。监听进程将逐条核对迁移记录，应用账户只需读取迁移历史。[角色配置与启动命令](docs/operations/development-role-stack.md)

迁移 114 增加个人只读密钥的接管核验。隔离源端写入后，以专用恢复读账号运行 `reconcile-wallets.py --socket-dir <目录> --database <库名> --user <读账号> --capture-personal-key-witness` 并保留输出。在目标物理库用相同连接选项和 `--compare-personal-key-witness <源文件>` 比对。此账号只需要读取 `public.personal_key_recovery_facts` 及执行 `pg_catalog.pg_control_system()`。见证覆盖钱包、预算与供给收益密钥的身份、登记与撤销状态、有效期及其所属用户与账户的状态。标准输出包括库身份、WAL 位置、行数和摘要。差异退出码为 2，无法读取或见证类型错误为 1。发生差异时保持目标写入隔离，核对原始撤权记录和复制历史后重新取证。

在当前用户持有且其他用户不可写的目录中，执行 `python3 -I personal-key.py prepare provider.json --scope earnings:read --label monthly-report --ttl-seconds 3600`。新文件以仅当前用户可读写的权限保存 SDK 所需的 `credential`。标准输出是登记意图，只含请求路径、幂等键、权限、有效期、标签和校验摘要。由已有的用户会话带上匹配的 Origin 和 CSRF 令牌提交该请求，服务端成功返回后凭据才生效。申请回执丢失时，`request provider.json` 可重新输出相同意图。使用 `prepare new.json ... --replaces <原编号>` 准备同用途换发；`withdraw provider.json` 输出撤销请求。钱包和预算分别使用 `wallet:read` 和 `budgets:read`。保持凭据文件私有，向授权会话交付工具输出即可。
