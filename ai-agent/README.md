# 20 集群的个人 AI Agent 终端

20 采用按需启动的 Linux arm64 Job。每次运行创建一个独立 Pod 和内存工作目录，退出后删除。没有常驻副本、对外服务、共享 Manage 账号或模型密钥。此入口使用 [AI Agent bdc3e21](https://github.com/tuxbuddy/ai-agent/commit/bdc3e21b882f7dcca85514f4b35817fc71527dcd) 和 [Manage SDK v0.2.0](https://github.com/tuxbuddy/manage-service/releases/tag/sdk%2Fv0.2.0)。20 当前支持普通终端命令和资产查询，未配置模型对话。已有 `ai-service` 不受影响。

## 使用

在可以访问 20 的工作站安装 Python 3 和 kubectl，使用本人已获授权的 Kubernetes 上下文。启动器只接受经 TLS 验证的 20 API 地址。首次使用先在 Manage 登录，准备本人的短期登录令牌。**只在隐藏输入提示出现后粘贴令牌**，无需 Bearer 前缀。请勿粘贴密码、服务密钥或他人的凭据。

```sh
python3 -B ai-agent/terminal.py --check
python3 -B ai-agent/terminal.py
```

默认上下文为 `prod-home`。可用 `--context` 选择指向同一集群的个人上下文。第一个命令核验登录并显示可见主机数量后退出。第二个命令开启终端。查询范围始终受个人权限限制。

| 输入 | 结果 |
| --- | --- |
| `:hosts` | 查看有权读取的主机 |
| `:hosts 1 1` | 限定项目 1 和集群 1 |
| `:hosts 1 1 2` | 查看该范围第 2 页 |
| `exit` | 离开并清理终端 |

启动时遇到网络超时，读取集群资源最多尝试三次。创建终端、登录和执行命令不会自动重发。如果创建时连接中断，请先按屏幕显示的任务名核对集群中的 Job 状态，避免重复创建。

不要把登录态写入配置、命令行、环境变量或历史。非交互的 `--check` 只从标准输入读取一行，可由受信任的凭据工具通过匿名管道提供。令牌失效后重新登录 Manage 并新开终端。退出释放本次终端持有的登录态，Manage 的原会话仍按原有策略管理。工作目录不持久化。异常断开时 Job 的 1 小时期限和结束后 60 秒 TTL 提供兜底清理。

## 运维和权限

- 仅向已有集群操作权限的可信用户开放。启动器需要读取固定 ConfigMap、创建和读删自己的 Job、列出生成的 Pod 以及使用 `pods/exec`。它不需要读取 Secret。不要给普通用户统一授予整个命名空间的 Job 创建和终端访问权限。Kubernetes 的命名空间级授权不会自动区分同一命名空间中的不同用户。需要互不信任的租户时，另行隔离 Kubernetes 权限和终端命名空间。
- 每个 Pod 使用 UID 10001、只读根目录和无 API 令牌的 `terminal` 服务账号。禁止入站，出站仅开放到网关的指定地址和端口。Manage 的域名、证书、容器摘要及挂载随发布固定。网关可承载多个域名，网络策略按 IP 和端口过滤。
- 先核对上下文和线上对象。首次部署按 `namespace.yaml` 准备命名空间、服务账号、网络策略，再在 `ai-agent` 命名空间预置 `ai-agent-image-pull`。仅授予对目标镜像仓库的拉取权限。镜像已存在时不需要重建。重建时校验 Linux arm64 二进制并用此目录的 `Dockerfile` 构建，只把命名为 `ai-agent` 的二进制放入构建上下文。
- 将受信来源提供的 **公开 PEM 证书链** 放入本地 `ca.crt`。禁止提交证书文件或私钥。以下步骤生成不可变 ConfigMap，不读取 Kubernetes Secret，也不更新现有 Job。首次创建前检查预演结果，若名称已存在先对比差异。

```sh
python3 -B -m unittest discover -s ai-agent
kubectl --context prod-home diff -f ai-agent/namespace.yaml
python3 -B ai-agent/render.py < ca.crt | kubectl --context prod-home create --dry-run=server -f -
python3 -B ai-agent/render.py < ca.crt | kubectl --context prod-home create -f -
```

## 更新、验收和回退

1. 证书或镜像变更时复核来源、证书有效期和摘要。同步更新启动器中的镜像、提交、二进制、配置与证书摘要，给 `RUNTIME` 分配新名称。用 `render.py` 生成新配置，保留仍在使用的旧配置。镜像拉取凭据单独轮换。
2. 用新启动器验证 `--check`、交互查询和退出。核对结果与本人在 Manage 的视图一致，过期登录态必须失败。用 `kubectl --context prod-home -n ai-agent get jobs,pods -l app=ai-agent` 确认自己的会话已清理。通过后再分发启动器。
3. 回退时恢复上一个仍受信任的启动器与对应的不可变配置。首次上线如需撤回，停止分发、等待已有终端退出，逐一确认归属后撤下该版本的配置及专用拉取凭据。不要删除其他人的会话或回退 Manage。

## A08 隔离验收

[个人会话任务 #19](https://github.com/tuxbuddy/ai-agent/issues/19) 的离线回归可在部署仓根目录运行。测试拦截所有集群命令，无需 Kubernetes 配置或登录信息。

```sh
python3 -B -m unittest discover -s ai-agent
```

2026-12-28 在临时单节点 kind 集群另做了实测。使用本文所列源码和 SDK 在本机重建 Linux arm64 包，使用本目录的 Dockerfile。试验副本指向独立命名空间、本机 API、试验证书、配置及预装镜像摘要，禁止远端拉取。启动、归属校验、重试和回收逻辑保持一致。未访问 20 集群，未验证线上镜像、网络策略或真实模型。

| 场景 | 预期与实测 |
| --- | --- |
| 读取 Pod 时依次注入连接重置和超时 | 等待 1 秒、2 秒后第 3 次读取成功。创建、执行和删除各 1 次 |
| 读取 Pod 时注入 Forbidden | 只读 1 次，未执行命令，按创建回执中的 UID 核对后删除 1 次 |
| 个人接口拒绝或超过 4 秒 | 每次只查询 1 次。无可见清单输出，终端返回 1，先核对 Job 再删除 |
| 个人 A 正常退出、B 中断、A 再登录 | 3 个不同 Job，退出码为 0、130、0。每轮各 1 次执行与删除。上一轮的临时文件和资产清单均未沿用 |
| Pod 缺少本地镜像，等待就绪超时 | 155 秒就绪预算耗尽，未调用 exec，删除 1 次。集群控制器繁忙时 Pod 的后台回收有延迟，随后核对 Job 和 Pod 均已清空 |
| 服务端已接收创建，连接中断导致回执丢失 | 只发送 1 次创建，不执行命令，不按名字自动删除。试验管理员在独立命名空间核对任务、配置、镜像和 UID 后回收，确认无残留 |

删除请求使用后台级联。收到删除响应后应另查 Job 与其所属 Pod，不能据此认定 Pod 已经退出。创建回执丢失时先查屏幕上的任务名和归属。无法确认归属时保留对象交由管理员核对，避免误删同名替代任务。1 小时运行上限和 60 秒 TTL 是控制器正常运行时的兜底设置，本轮未等待完整的自然过期周期。
