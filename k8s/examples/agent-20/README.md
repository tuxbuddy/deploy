# 20 环境的 Agent 隔离配置

适用于 `prod-home` 集群 `manage` 命名空间的 `manage-agent` DaemonSet。部分节点另有 systemd Agent 接入 31。两套进程共用主机网络，各自使用独立的工作目录和插件套接字。

| 项目 | 20 的设置 |
| --- | --- |
| 宿主机目录 | `/opt/manage-agent-20`，由 root 管理，权限 `0700` |
| 容器内目录 | `/opt/manage-agent`，主容器和 `prepare` 使用同一卷 |
| 节点身份 | `data/http-agent-state.json`，每台单独保留，权限 `0600` |
| 插件通信 | 容器内 `/opt/manage-agent/var/chan.sock`，对应宿主机 `/opt/manage-agent-20/var/chan.sock` |
| 本机指标 | `http://127.0.0.1:19720/metrics`，只监听回环地址 |
| 配置 | `manage-agent-config-env20` 的 `config.yaml` |

宿主机 `/opt/manage-agent` 留给原服务。`/host` 挂载、宿主网络、主机名和 machine ID 的采集方式维持原样。运维任务依然能访问宿主机，编写任务时要明确目标路径。

## 已迁移环境的升级

优先对现有 DaemonSet 的 `prepare` 和 `manage-agent` 更新同一镜像摘要，保留卷与 Secret 引用。`k8s/base/manage-agent.yaml` 和 `deploy.sh` 使用 43 环境的默认值，直接套用会把 20 指回共享目录。回退镜像时同样保留隔离配置。不要整份恢复隔离之前的 DaemonSet。

[补丁](manage-agent.patch.yaml) 只调整挂载和配置引用，并删除会读取 `/opt/ocm-agent` 的旧迁移步骤。它不包含凭据、镜像和自动重启命令。专用 Secret 需沿用 20 的控制面参数、注册凭据和容器内路径，在其 `config.yaml` 顶层设置以下字段。

```yaml
metrics:
  listen: "127.0.0.1:19720"
```

更新配置前先检查目标端口、Secret 和各节点状态。下面的命令只在 API 服务端预演，不会修改线上配置。

```sh
dir=k8s/examples/agent-20
kubectl --context prod-home -n manage patch daemonset manage-agent \
  --type=strategic --patch-file "$dir/manage-agent.patch.yaml" \
  --dry-run=server -o name
```

## 迁移与验收

1. 保存 20 的节点名、Agent ID、UUID、注册时间、Ark CI 和业务归属。记录原服务的 PID、启动时间、重启计数、已有连接、配置与插件校验值。核实旧套接字的实际监听进程。
2. 仅在本机复制已核实属于该节点 20 身份的文件和所需插件、清单、运行配置。检查队列无待发记录、目标端口空闲、新旧文件相互独立。不要复制整棵旧目录、跨机器复用身份、搬运旧数据库或套接字。缺少可信身份时先找回该节点原状态。
3. 将隔离模板和 `OnDelete` 策略一起提交，确认现有 Pod 均未被替换。按原 Pod UID 逐台正常驱逐，每次等上台验证通过。先试没有宿主 Agent 的节点。
4. 在每台确认身份恢复、插件归属、指标端口、重启后的新心跳、CPU、内存、负载与磁盘样本。核对原服务的 PID、配置、插件、控制连接及原有正常插件连接。异常时停在当前节点，不触碰另一环境的服务。
5. 全部就绪且版本一致后恢复 `RollingUpdate`，`maxUnavailable` 为 1。等待 Ark 自动同步并复核 7 条主机映射及应用归属。

从 `deploy` 根目录运行[只读复查](check.py)，需要 Python 3 和具有读取 Pod、DaemonSet 及执行 Pod 内检查权限的 kubectl。脚本检查 7 台实际挂载、状态文件是否存在、套接字、回环监听及指标响应。它不读取 Secret 或身份文件内容。身份和业务归属需另行通过 Manage 与 Ark 核对。

```sh
python3 k8s/examples/agent-20/check.py
```

使用已建立的本机隧道时，传入 `--tunnel-port` 和转发至 20 集群 API 的本地端口。证书仍按 `10.10.10.20` 校验。
