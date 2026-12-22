# 20 环境的 Manage 与 Ark 单点登录

2026-12-22 在 `prod-home` 验收。Manage 和 Ark 各自向同一个 Zeus 换票，分别签发仅供本站使用的会话 Cookie。跨站跳转只打开固定的登录入口，不携带用户标识、主机编号、令牌或 Cookie。

| 入口 | 用途 |
| --- | --- |
| [Manage 登录](https://manage.10.10.10.20.nip.io:30743/#/manage/login) | 选择统一身份登录。已登录 Zeus 时可以[直接进入控制台](https://manage.10.10.10.20.nip.io:30743/#/manage/sso/redirect) |
| [业务归属](https://manage.10.10.10.20.nip.io:30743/#/manage/instances?project_id=1&view=ownership) | 有部门 1 权限才能看到数据。未分配部门的账号先联系管理员授权，再刷新权限 |
| [Ark 台账](https://ark.10.10.10.20.nip.io:30743/#/sso/redirect) | Manage 超管可从顶栏进入。Ark 的「控制台」按钮可返回 Manage |
| `http://10.10.10.20:30999/` | 保留本地登录，关闭 OIDC。日常操作优先使用 HTTPS |

**授权范围**　Manage 不按同名邮箱合并已有账号，也不自动赋予部门权限。Ark 独立台账的登录用户可以读写全库，隐藏按钮无法限制直达访问。20 环境实测无部门权限的 Zeus 用户也能进入 Ark。扩大试用范围前，在 Zeus 限制客户端人员或为 Ark 设置 `ARK_OIDC_ALLOWED_SUBJECTS`，用逗号分隔已核实的 Zeus `sub`。当前未配置该名单。启用后还会检查已有会话。Manage 只读采集账号、归属查询令牌及部门白名单分别管理，均不用于浏览器登录。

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
    - name: tuxbuddy-ark
      client_id: tuxbuddy-ark
      client_secret: ${ZEUS_SSO_CLIENT_ARK_SECRET:CHANGE_ME}
      redirect_uris:
        - https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/callback
        - https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/logout/callback
```

| 客户端 | 应用 Secret 与键 | Zeus Secret 与键 |
| --- | --- | --- |
| `tuxbuddy-manage` | `manage/manage-oidc` · `AUTH_OIDC_CLIENT_SECRET` | `zeus/manage-oidc-client` · `ZEUS_SSO_CLIENT_TUXBUDDY_MANAGE_SECRET` |
| `tuxbuddy-ark` | `ark/ark-oidc` · `ARK_OIDC_CLIENT_SECRET` | `zeus/ark-oidc-client` · `ZEUS_SSO_CLIENT_ARK_SECRET` |

每行两端共用该客户端的密钥。在 `zeus/sso` Deployment 中用 `secretKeyRef` 注入表中同名环境变量。轮换时同步更新对应两端，在维护窗口重启并验证。登记仅在 20 集群生效，后续从外部 Zeus 仓重新部署时也要保留这两个条目和引用。备份现网配置时按敏感文件保管，不提交真实配置、凭据和会话。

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

- 发布前记录 Deployment 的版本、镜像摘要、ConfigMap、Ingress 和数据备份。两份补丁只用于已有 Deployment，保留 PVC、探针、同步配置和镜像。若已有相同 IP 的 `hostAliases`，先合并主机名，避免替换同一 IP 下的其他记录。
- Manage 开启 Cookie 会话，保持 `AUTH_OIDC_REDIRECT_URL` 为空，由 `AUTH_OIDC_PUBLIC_ORIGINS` 只允许表中的 HTTPS 源。Nginx 在 `/api/` 用 `proxy_set_header Host $http_host` 保留 `30743`，透传可信入口的 `X-Forwarded-Proto`。访问日志省略查询参数与来源页。挂载配置与镜像分开升级时，核对实际 ConfigMap 并验证 `nginx -t`。
- 在 manage-frontend 仓执行 `npm ci` 后运行 `VITE_AUTH_MODE=cookie VITE_ARK_CONSOLE_ORIGIN=https://ark.10.10.10.20.nip.io:30743 npm run build`。发布产出的 `dist`。该入口在构建时写入，单独改 Pod 环境变量无效。
- [Manage 补丁](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/manage-service.patch.yaml) 和 [Ark 补丁](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/ark.patch.yaml) 指向同一 issuer。Ark 通过 `ARK_MANAGE_CONSOLE_ORIGIN` 返回控制台。`ARK_OIDC_TRANSPORT_ORIGIN` 在此环境留空。

```bash
k20 -n manage patch deploy/manage-service --type=strategic --patch-file "$dir/manage-service.patch.yaml" --dry-run=server
k20 -n ark patch deploy/ark --type=strategic --patch-file "$dir/ark.patch.yaml" --dry-run=server
# 核对引用、证书与现网差异后，逐个发布
k20 -n manage patch deploy/manage-service --type=strategic --patch-file "$dir/manage-service.patch.yaml"
k20 -n manage rollout status deploy/manage-service --timeout=6m
k20 -n ark patch deploy/ark --type=strategic --patch-file "$dir/ark.patch.yaml"
k20 -n ark rollout status deploy/ark --timeout=6m
```

## 4. 复核与回退

用 Python 3 和 curl 运行[匿名检查](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/zeus-20/check.py)。它验证 Zeus discovery、Manage 的两个入口、两侧匿名 401、客户端、回调、state、nonce 和 PKCE S256。它不跟随授权跳转，不打印授权地址或 Cookie。

```bash
python3 "$dir/check.py" --cert-dir "$certs"
```

如果 HTTPS 经本机同端口转发，可追加 `--connect-ip 127.0.0.1`。HTTP 30999 仍需直连节点。浏览器另用两个干净窗口分别从 Manage 和 Ark 开始。每轮只输入一次 Zeus 凭据，进入第二个应用后检查两站 `/api/v1/auth/me` 都是 200。再检查未分配部门、深链回跳、超管入口与业务归属。不要在截图、日志或工单里记录授权码。

**退出边界**　Manage 本地退出仅清除本站会话。两站发起统一退出都能结束本站与 Zeus 的会话。20 环境没有登记后端登出通知，另一站已建立的会话会持续到独立退出或过期。在共享设备上分别退出两站。Zeus 当前的通知投递会拒绝私网地址。

**回退**　先用 HTTPS 验证本地管理员仍可登录。仅停用 Manage 的 SSO 时，将 `AUTH_OIDC_ENABLED` 设为 `false` 并等服务就绪。按变更前记录恢复受影响的 Deployment、Nginx 配置及镜像摘要，保持数据卷和采集配置。若回退 Ark 到不含准入名单的版本，应先在 Zeus 限制客户端访问。仅撤销本次新增的客户端时，保留其他应用的登记和凭据。更多信息见[部署记录](20-deploy-log.md)与[镜像构建和回退](20-env-image-build.md)。
