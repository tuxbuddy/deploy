# 20 环境的 Manage 与 Ark 单点登录

2026-12-22 在 `prod-home` 验收。Manage 与 Ark 使用同一个 Zeus issuer，各自换票并签发本站 Cookie。从 Manage 打开 Ark 时，链接片段只提示要查看的部门。两端分别核对身份和权限。

| 入口 | 用途 |
| --- | --- |
| [Manage 登录](https://manage.10.10.10.20.nip.io:30743/#/manage/login) | 选择统一身份登录。已登录 Zeus 时可以[直接进入控制台](https://manage.10.10.10.20.nip.io:30743/#/manage/sso/redirect) |
| [业务归属](https://manage.10.10.10.20.nip.io:30743/#/manage/instances?project_id=1&view=ownership) | 有部门 1 权限才能看到数据。未分配部门的账号先联系管理员授权，再刷新权限 |
| [Ark 台账](https://ark.10.10.10.20.nip.io:30743/#/sso/redirect) | 已授权成员可从 Manage 顶栏进入本部门的台账。Ark 的「控制台」按钮可返回 Manage |
| `http://10.10.10.20:30999/` | 保留本地登录，关闭 OIDC。日常操作优先使用 HTTPS |

## 登录后分配权限

先用 Zeus 登录 Manage，再请有权限的管理员到[系统管理 → 部门信息](https://manage.10.10.10.20.nip.io:30743/#/manage/projects)，在对应部门的「成员」添加该账号。Manage 点击「刷新部门权限」，Ark 点击「刷新权限」。两个后端只按同一 issuer 下的 `sub` 匹配身份。首次登录不会自动合并同名本地账号或赋予权限。

| Manage 身份 | Ark 可用操作 |
| --- | --- |
| 未绑定、停用或未加入部门 | 显示处理提示，不能查阅资产 |
| 部门成员 `member` | 查阅本部门的资产、关系、拓扑和已标注范围的变更 |
| 部门管理员 `admin` | 维护本部门资产及关系，部门由服务端填写，不能跨部门移动或启动全库同步 |
| 超级管理员 | 可以切换部门，也可在全部部门视图执行同步、批次撤回及查阅旧历史 |

Ark 从 `GET /api/v1/auth/me` 获取当前可选部门。`X-Ark-Project` 只表达选择。每次业务请求都由 Ark 通过 `POST /internal/v1/ark/access` 重新获取 Manage 决定。主机编号、UUID、环境、部门或来源不再匹配时，旧快照即使仍有数据也会隐藏。无权限返回 403，越界详情返回 404。授权服务不可用时拒绝读取，恢复后可刷新。管理员可以另设 `ARK_OIDC_ALLOWED_SUBJECTS` 缩小 Zeus 准入范围。

### 20 环境如何验收

用平台运维部管理员从 Manage 打开 Ark，核对 7 台真实主机及其演示应用、负责人，再切到应用研发部核对同一人是只读成员。另用研发部管理员登录，只能看见研发联调环境及该部门的演示资产。运维部只读成员没有编辑入口，无部门身份不能查询台账。详细结果见[部署记录](20-deploy-log.md)。实际账号和口令单独交付。

## 1. 在 Zeus 保留两个客户端

Zeus 对外 issuer 为 `https://zeus.10.10.10.20.nip.io:30743`。浏览器和两个后端使用相同地址。在 `zeus/sso-bootstrap` ConfigMap 的 `config-prod.yaml` 中按 `client_id` 合并以下 `sso.clients` 条目，保留其他客户端和原配置。各客户端使用独立随机密钥。下面只引用环境变量，不能把占位值作为密钥。

```yaml
sso:
  clients:
    - name: tuxbuddy-manage
      client_id: tuxbuddy-manage
      client_secret: ${ZEUS_SSO_CLIENT_TUXBUDDY_MANAGE_SECRET:CHANGE_ME}
      redirect_uris:
        - https://manage.10.10.10.20.nip.io:30743/api/v1/auth/oidc/callback
        - https://manage.10.10.10.20.nip.io:30743/api/v1/auth/oidc/logout/callback
      backchannel_logout_uris:
        - https://manage.10.10.10.20.nip.io:30743/api/v1/auth/oidc/backchannel-logout
    - name: tuxbuddy-ark
      client_id: tuxbuddy-ark
      client_secret: ${ZEUS_SSO_CLIENT_ARK_SECRET:CHANGE_ME}
      redirect_uris:
        - https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/callback
        - https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/logout/callback
      backchannel_logout_uris:
        - https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/backchannel-logout
```

| 客户端 | 应用 Secret 与键 | Zeus Secret 与键 |
| --- | --- | --- |
| `tuxbuddy-manage` | `manage/manage-oidc` · `AUTH_OIDC_CLIENT_SECRET` | `zeus/manage-oidc-client` · `ZEUS_SSO_CLIENT_TUXBUDDY_MANAGE_SECRET` |
| `tuxbuddy-ark` | `ark/ark-oidc` · `ARK_OIDC_CLIENT_SECRET` | `zeus/ark-oidc-client` · `ZEUS_SSO_CLIENT_ARK_SECRET` |

每行两端共用该客户端的密钥。在 `zeus/sso` Deployment 中用 `secretKeyRef` 注入表中同名环境变量。轮换时同步更新对应两端，在维护窗口重启并验证。登记仅在 20 集群生效，后续从外部 Zeus 仓重新部署时也要保留这两个条目和引用。备份现网配置时按敏感文件保管，不提交真实配置、凭据和会话。

跨应用统一退出使用标准 Back-Channel Logout：Zeus 调登出时向每个已登记客户端的 `backchannel_logout_uris` 投递 logout token。20 环境的域名解析到 `10.10.10.20` 私网，需在 `config-prod.yaml` 的 `sso.oidc` 下增加 `backchannel_allow_private: true`（默认关闭，仅放行已登记 HTTPS 通知的私网投递），并让 `zeus/sso` Pod 的 `hostAliases` 包含 `manage.10.10.10.20.nip.io`、`ark.10.10.10.20.nip.io` → `10.10.10.20`；再把 `manage-tls`、`ark-tls` 的证书公钥合并进 ConfigMap（如 `zeus/apps-trust` 的 `apps.crt`），挂到 `/app/apps-trust/apps.crt` 并设置 `SSL_CERT_FILE`，让 Zeus 能校验两个应用的 HTTPS 证书。 2026-12-23 已在 20 现网按本节完成登记并开启 `backchannel_allow_private`（zeus `sso` 升级至 `v0.58.0-id-286a968`，两端应用升级至最新 main），浏览器实测双方向统一退出后两站会话均失效。

## 2. 准备入口与信任

需要已有 Manage 和 Ark 服务、Traefik `websecure`、cert-manager 的 `zeus-selfsigned` ClusterIssuer、Zeus 和 Ark 的 HTTPS Ingress。三个域名应解析到 `10.10.10.20`。客户端需核对并信任自签证书。以下命令在 deploy 仓根目录执行。

```bash
k20() { kubectl --context prod-home "$@"; }
dir=k8s/examples/zeus-20
k20 apply --dry-run=server -f "$dir/manage-ingress.yaml"
# 确认 Service manage-frontend 的 http 端口与现网一致后执行
k20 apply -f "$dir/manage-ingress.yaml"
k20 -n manage wait --for=condition=Ready certificate/manage-tls --timeout=120s
```

[入口清单](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/manage-ingress.yaml) 为 Manage 单独签发证书。以下命令通过受信的集群 API 只取出三份公有证书，供检查和更新信任使用。不要导出 `tls.key`。

```bash
set -euo pipefail
certs=$(mktemp -d)
for app in manage ark zeus; do
  k20 -n "$app" get secret "$app-tls" -o jsonpath='{.data.tls\.crt}' |
    openssl base64 -d -A > "$certs/$app.crt"
  openssl x509 -in "$certs/$app.crt" -noout -subject -enddate -fingerprint -sha256
done
for ns in manage ark; do
  k20 -n "$ns" create configmap zeus-trust --from-file=zeus.crt="$certs/zeus.crt" \
    --dry-run=client -o yaml | k20 -n "$ns" apply -f -
done
```

Zeus 自签证书续期后，重新同步两个 `zeus-trust` 并重启两个后端。若只是更换信任文件，Deployment 补丁可能不会自动触发重启。确认两个 Pod 的 `SSL_CERT_FILE` 指向新文件。Manage、Ark 和 Zeus 的浏览器证书也要分别更新信任。

## 3. 配置应用与反向代理

本次组合为 [manage-service 1cb3342](https://github.com/tuxbuddy/manage-service/commit/1cb3342)、[Ark cec2049](https://github.com/tuxbuddy/ark/commit/cec2049) 和 [manage-frontend a5b328c](https://github.com/tuxbuddy/manage-frontend/commit/a5b328c)。先使用支持这些选项的镜像。旧版 Ark 可能忽略新增变量并向已登录用户开放全库。在客户端限制准入，验证无部门账号被拒绝后再开放入口。

### 分开管理凭据

保留已有采集 API Key 和 `ark-context-v1` 反向归属摘要凭据。两侧另建同名 `ark-access-v1`，键 `access-token` 独立随机生成（旧的 `logout-key` 已不再使用，可随轮换移除）。凭据仅用于服务端，禁止进入前端构建、Git、访问日志或命令行参数。下面命令仅用于首次创建，已有 Secret 请核对引用并通过密钥管理工具轮换。轮换后需重启两端。

```bash
(
  set -euo pipefail
  set +x
  for ns in manage ark; do
    existing=$(k20 -n "$ns" get secret ark-access-v1 --ignore-not-found -o name)
    if [[ -n "$existing" ]]; then echo "已有 $ns/ark-access-v1，保留原值" >&2; exit 1; fi
  done
  access=$(openssl rand -hex 48)
  for ns in manage ark; do
    printf 'access-token=%s\n' "$access" |
      k20 -n "$ns" create secret generic ark-access-v1 --from-env-file=/dev/stdin
  done
)
```

`ARK_ACCESS_TOKEN` 用于授权查询。Ark 开启 `ARK_AUTHORIZATION=manage`，`ARK_MANAGE_URL` 指向受保护的 Manage 服务根地址。`ARK_MANAGE_SOURCE` 与 Manage 的 `ARK_CONTEXT_SOURCE` 同为 `prod-home`。`ARK_MANAGE_CONSOLE_ORIGIN` 填 Manage 的公开 HTTPS 源（Ark 顶栏返回控制台入口）；前端构建变量 `VITE_ARK_CONSOLE_ORIGIN` 填 Ark 的公开 HTTPS 源。旧 Ark 会话需要重新登录一次。

### 按顺序发布

- 发布前记录工作负载（StatefulSet）的版本、镜像摘要、ConfigMap、Ingress 和数据备份。两份补丁只用于已有 StatefulSet（存量 Deployment 环境迁移前打 deploy 路径），保留 PVC、探针、同步配置和镜像。若已有相同 IP 的 `hostAliases`，先合并主机名，避免替换同一 IP 下的其他记录。
- Manage 开启 Cookie 会话，保持 `AUTH_OIDC_REDIRECT_URL` 为空，由 `AUTH_OIDC_PUBLIC_ORIGINS` 只允许表中的 HTTPS 源。Nginx 在 `/api/` 用 `proxy_set_header Host $http_host` 保留 `30743`，透传可信入口的 `X-Forwarded-Proto`。访问日志省略查询参数与来源页。挂载配置与镜像分开升级时，核对实际 ConfigMap 并验证 `nginx -t`。
- 用 Node.js 22.24 在 manage-frontend 仓执行 `npm ci` 后运行 `VITE_AUTH_MODE=cookie VITE_ARK_CONSOLE_ORIGIN=https://ark.10.10.10.20.nip.io:30743 npm run build`。用 [20 环境镜像构建流程](20-env-image-build.md) 将 `dist` 与同版本 Nginx 配置打包。`gzip_static` 需要镜像支持，ConfigMap 以 `subPath` 挂载时需创建新 Pod 才能加载更新。该入口在构建时写入，单独改 Pod 环境变量无效。
- [Manage 补丁](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/manage-service.patch.yaml) 和 [Ark 补丁](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/ark.patch.yaml) 指向同一 issuer。Ark 通过 `ARK_MANAGE_CONSOLE_ORIGIN` 返回控制台。`ARK_OIDC_TRANSPORT_ORIGIN` 在此环境留空。Manage 补丁打在 manage-service 的 StatefulSet 上（issue deploy#28：清单由 Deployment 改为 StatefulSet，存量 Deployment 环境迁移完成前仍打 `deploy/manage-service`，路径相同）。

```bash
k20 -n manage patch sts/manage-service --type=strategic --patch-file "$dir/manage-service.patch.yaml" --dry-run=server
k20 -n ark patch deploy/ark --type=strategic --patch-file "$dir/ark.patch.yaml" --dry-run=server
# 核对引用、证书与现网差异后，逐个发布
k20 -n manage patch sts/manage-service --type=strategic --patch-file "$dir/manage-service.patch.yaml"
k20 -n manage rollout status sts/manage-service --timeout=6m
k20 -n ark patch deploy/ark --type=strategic --patch-file "$dir/ark.patch.yaml"
k20 -n ark rollout status deploy/ark --timeout=6m
```

## 4. 复核与回退

用 Python 3 和 curl 运行[匿名检查](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/check.py)。它验证 Zeus discovery、Manage 的两个入口、两侧匿名 401、缺少退出状态返回 400、客户端、回调、state、nonce 和 PKCE S256。它不跟随授权跳转，不打印授权地址或 Cookie。

```bash
python3 "$dir/check.py" --cert-dir "$certs"
```

如果 HTTPS 经本机同端口转发，可追加 `--connect-ip 127.0.0.1`。HTTP 30999 仍需直连节点。用两个独立浏览器会话验收，测试账号分配和移除均在 Manage 完成。

1. 先进入 Ark 核对未绑定提示，再使用同一账号打开 Manage。仅输入一次 Zeus 口令。确认默认看不到台账，直接读取资产也被拒绝。
2. 加入部门，核对只读成员看得到对应主机且无法写入。提升为部门管理员，核对编辑入口。降级、移除或停用后，下一次访问应立即受限。
3. 分别从 Manage 和 Ark 点「统一退出」。发起站先吊销本站会话，再以自动提交的 POST 表单（`id_token_hint` + `post_logout_redirect_uri` + `state`，不进入 URL）经 Zeus endsession 回本站登录页；Zeus 同时向另一站 `backchannel_logout_uris` 投递 logout token，对端按 `sid` 精确吊销对应 OIDC 会话。确认两站原有 Cookie 访问 `/api/v1/auth/me` 均为 401，Zeus 再次要求登录，另一个浏览器会话仍可使用。直接在 Zeus 退出或中途关页时，后端通知仍会送达对端。禁止记录 Cookie、授权码、logout token 或完整跳转地址。

**退出边界**　后端通知为尽力投递（5 秒超时），对端按 `sid` 精确吊销该浏览器的 OIDC 会话并联动吊销其 JWT；其他设备和本地口令登录保持独立。投递失败时对端会话保留到自身过期或被后续通知吊销，可查看 Zeus / `zeus/sso` 日志中的 back-channel 投递失败记录。

**回退**　先确认 HTTPS 本地管理员可用。按[部署记录](20-deploy-log.md)中的旧镜像摘要和保存的配置逆序回退，保留 PVC、采集配置及 Zeus 的其他客户端。旧版 Ark 或独立模式允许已准入账号维护全库，应先限制 Ark 客户端或暂停入口。只停用 Manage SSO 会使依赖它的 Ark 授权不可用。不要为排障直接清空授权配置。参见[镜像构建和回退](20-env-image-build.md)。
