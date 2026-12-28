# C02 · 上传索引修复后的节点复测

**修复后，只要包体所在的卷可见，按索引下载就能得到校验通过的字节。** 2026-12-28 UTC 再跑两套全新集群。独立卷组按索引下载 3/5 个时点成功，共用目录组 5/5。两组都在恢复数据库时丢失了备份后一条已确认写入。高可用仍暂缓。

[原包首轮](../README.md) · [原议题 #28](https://github.com/tuxbuddy/deploy/issues/28) · [服务端修复 #171](https://github.com/tuxbuddy/manage-service/pull/171) · [交付核验 #57](https://github.com/tuxbuddy/deploy/issues/57)

## 哪些输入发生了变化

沿用首轮的 kind 0.24.0、Kubernetes 1.31.0、四工作节点、配置模板、ARM64 基础镜像、PostgreSQL 16.16、Redis 7.4.12 和无执行能力的 RPM 样例字节。每组均用空库和空卷。唯一的服务源码改动是把 [v0.9.0 的源码](https://github.com/tuxbuddy/manage-service/tree/2ba74293b723f689224e5a9be7e9fbae681aee4d) 中的两个文件替换为 [#171 的 metadata.go](https://github.com/tuxbuddy/manage-service/blob/91a5c78c5d943792f850ce7dff8a89452d40df79/internal/app/repository/metadata.go) 和 [upload.go](https://github.com/tuxbuddy/manage-service/blob/91a5c78c5d943792f850ce7dff8a89452d40df79/internal/app/repository/upload.go)。临时目录内用 Go 1.27.5 单独构建，关闭 CGO。测试端从主索引读取实际位置，另查固定文件路径。

两台运行机的测试程序与本机交叉编译程序 SHA-256 均为 `6b4df7ba28edc9742101f6b0e19ea74a4fddce06ac7e1b880c827b445e3bf8c2`。没有给这个程序分配发行号。`candidate` 为 `null`，源码、编译参数及文件摘要在 `source_test`。未修改候选锁、历史签名或已发布二进制。重建的测试程序和原发行包的构建过程不同，恢复时间只按各自样本列示。

| 时点 | 原包两组按索引取包 | 修复后独立卷 | 修复后共用目录 |
| --- | --- | --- | --- |
| W1 上传并首次发布 | 均 404 | 200，摘要匹配 | 200，摘要匹配 |
| 停机前从 W2 读取 | 均 404 | 404 | 200，摘要匹配 |
| W1 停机，再从 W2 读取 | 均 404 | 404 | 200，摘要匹配 |
| 从空卷还原或共用目录原样复核 | 均 404 | 200，摘要匹配 | 200，摘要匹配 |
| W3 停机，在 W4 恢复状态后读取 | 均 404 | 200，摘要匹配 | 200，摘要匹配 |

从 `repomd.xml` 核对 `primary.xml.gz` 的摘要，再读取后者的包体摘要和 `location href`。原包给出 `uploads/…`，复测给出 `packages/uploads/…`。修复后，索引路径和底层路径一致，分别请求两次。底层对象仍只数五个。独立卷的对端在恢复前读不到这五个对象，改索引无法同步卷。共用宿主目录也未覆盖宿主机故障。另见[版本路径和旧记录的 HTTP 回归](https://github.com/tuxbuddy/manage-service/blob/91a5c78c5d943792f850ce7dff8a89452d40df79/internal/transport/http/mirror/upload_publish_test.go)。本次集群只观测新上传、首次发布和 current 路径，未在客户机执行安装或升级。

## 同一次试验中的恢复与损失

时间从发出对应节点的停止命令算起。业务稳定沿用首轮连续六次正确响应的判据。两个故障段独立计算。

| 观察项 | 独立卷 | 共用目录 |
| --- | ---: | ---: |
| W1 停机后完成五项文件复核 | 52.743 s | 39.502 s |
| 文件复核后达到稳定流量，从停机算 | 56.743 s | 43.502 s |
| W1 故障段历史任务探测成功 | 30/63 | 30/49 |
| W3 停机后确认冷缓存可读写 | 21.608 s | 4.763 s |
| 在 W4 的空数据库执行还原命令 | 0.818 s | 0.795 s |
| W3 停机后复核业务并达到稳定流量 | 37.416 s | 18.923 s |
| W3 故障段历史任务探测成功 | 16/51 | 13/25 |
| 快照到停机的区间 | 8.485–8.881 s | 8.462–8.861 s |
| 恢复的已确认任务 | 2/3 | 2/3 |

两组都丢失了 `after-backup`。新写入 `fresh` 复用了该任务和目标的编号 3。重试时必须核对原操作、尝试、目标和业务结果，不能仅凭相同编号判定恢复。两次备份相隔 60 秒，每组各一次故障注入，无法推算最坏损失窗口或承诺恢复时间。

## 记录与复跑

- [独立卷作业](https://github.com/tuxbuddy/deploy/actions/runs/52307308831/job/161768835726) · [本次序列](local.json) · [共用目录作业](https://github.com/tuxbuddy/deploy/actions/runs/52307308831/job/161768835219) · [本次序列](shared.json) · [归档摘要](index.json)。
- 在 deploy 根目录执行 `python3 -B scripts/ci/c02/verify.py` 和 `python3 -B -m unittest discover -s scripts/ci/c02`。分开校验原包和源码复测，两组的来源、运行批次、二进制须分别相同。校验通过仅表示保留了这些结果。
- 按[一次性作业](https://github.com/tuxbuddy/deploy/blob/2af777ab67d66b7b75523618a309e0aa4384dc61/.github/workflows/c02-trial.yml)准备两台可销毁的 Linux ARM64 运行机。每台准备两个只读 service 检出目录，分别位于上面两次提交。沿用[首轮的隔离和清理条件](../README.md)，仅用本地 Docker。另一台将 `local` 改为 `shared`。

```sh
umask 077
out="$(mktemp -d)"
C02_DISPOSABLE=yes python3 -Bu scripts/ci/c02/trial.py local "$out/c02.json" --source c02-base c02-fix
python3 -B scripts/ci/c02/verify.py "$out/c02.json"
```

不传 `--source` 时仍复跑原发行包。不要将试验镜像或备份移入分发目录。
