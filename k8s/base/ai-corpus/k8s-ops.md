# k3s 集群运维手册

## 节点与调度

- 查看节点：`kubectl get nodes -o wide`；节点异常先看 `systemctl status k3s` 与 `journalctl -u k3s -n 200`。
- 排水（维护）：`kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`；完成后 `kubectl uncordon <node>`。
- 单节点故障时，先确认 Pod 是否已被重新调度；使用 hostPath/local-path 的有状态负载不会自动迁移。

## 镜像与发布

- 内网集群常用 imagePullPolicy: Never + 本机导入镜像：`ctr -n k8s.io images import app.tar`（每个节点都要导入）。
- 改动镜像内容但 tag 不变时，必须 `kubectl rollout restart deploy/<name>`，否则 Pod 不会重建。
- 发布后校验：`kubectl rollout status deploy/<name> --timeout=300s`，再看 Pod 的 imageID 是否为新镜像的 config digest。

## 端口与访问

- NodePort 暴露时，访问地址是 `http://<节点IP>:<nodePort>`；节点防火墙需放行。
- 前端容器是 nginx 静态资源 + 反向代理；代理改写错误会导致 `/api/*` 404 而页面本身正常。
- 排查顺序：Pod 就绪 → Service Endpoints 是否有地址 → nginx 到上游连通 → 上游 `/readyz`。

## 日志与诊断

- `kubectl logs deploy/<name> --tail=200`；崩溃重启看 `kubectl describe pod` 的 Last State。
- 容器内 DNS 解析失败：检查 `/etc/resolv.conf` 与 CoreDNS Pod 状态。
- 磁盘告警：`df -h` 看 `/var/lib/rancher`（镜像与卷都在这），清理无用镜像用 `crictl rmi --prune`。

## 升级

1. 阅读版本变更说明，确认无需手动迁移数据库。
2. 逐节点升级 server/agent，先升级 server，确认 API 可用再升级 worker。
3. 升级后逐个验证：节点 Ready、系统 Pod Running、业务探针通过。