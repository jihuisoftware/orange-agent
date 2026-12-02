# 本机用户 Web 与 Admin 的 HTTPS 入口

先用发行回执校验并解包用户 Web、Admin 和服务端。复制服务端包内的 `config/browser-ingress.example.json`，填写两个静态发行目录、各自 `manifest.json` 的 SHA-256、对应证书和私钥路径。站点私钥位于静态根目录外。所有相对路径以这份配置的目录为基准。

```sh
python3.12 -I render-browser-ingress.py /path/to/browser-ingress.json > orange-vhosts.conf
```

将生成的配置包含在独立的本机 Apache 2.4.47 或更高版本实例中，使用 `httpd -t` 验证后再重载。该实例需启用 SSL、proxy、proxy_http、rewrite、headers、alias、dir 及相应 MIME 类型。默认用户 Web 使用端口 43122，Admin 使用 43112，分别对应 OIDC 回调配置。四个前后端监听器均使用独立的 127.0.0.1 端口。此配置面向本地开发，真实公网 TLS、域名与生产访问控制另行验收。[Apache WebSocket 代理配置](https://httpd.apache.org/docs/2.4/mod/mod_proxy.html)

用户 Web 的 `/api/v1/` 可转发作业事件 WSS 升级；Admin 的 `/admin/v1/` 只访问管理 API。两端都保留原始 Origin、HTTP 错误和业务响应。代理在转发时移除另一端会话与流程 Cookie，管理端还会移除 Authorization。静态资源摘要会在生成配置时核对。浏览器深链接由对应站点处理，缺失资产、内部探针和另一套 API 均返回 404。

通过 HTTPS 访问用户 API 的授权对象内容时，下载仍由服务端核验所有者和版本。启用直连版本化对象存储时，可在 web 配置中增加 `object_config`，指向站点外的公开 JSON 文件。其内容与用户 Web 的 `artifact-download.json` 格式一致；配置生成器只允许单个规范化 HTTPS 源，HTTP 限本地回环。该公开文件应由操作者管理，变更对象源后需重新生成并重载入口配置。对象源需要单独配置桶 CORS 和已批准的 TLS，入口不会转发对象存储密钥。
