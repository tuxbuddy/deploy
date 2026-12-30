# C07 · 双集群样本与浏览器回程

[部署验收 #34](https://github.com/tuxbuddy/deploy/issues/34) · [浏览器 #120](https://github.com/tuxbuddy/kubuddy-frontend/issues/120) · [L2 #47](https://github.com/tuxbuddy/TuxBuddy/issues/47)

**此处只复核既有记录，线上联动仍关闭。** [B08](../b08/README.md) 在 KuBuddy 0.6.2 和 Go SDK v0.10.1 下采集两套临时 kind 集群的真值。C04 的[来源](https://github.com/tuxbuddy/kubuddy-service/pull/159)与[历史匹配](https://github.com/tuxbuddy/manage-service/pull/173)在本地建模。C07 在控制台 0.6.3 的[独立目录](https://github.com/tuxbuddy/kubuddy-frontend/tree/77c0803d58a379dd7a5ae1536199faa5d71b809a/tools/c07)用 Chromium 159 回放。三次实验没有串联成现场链路。

## 从集群核对主机

按编号在 [B08 原件](../b08/sample.json) 和 [浏览器记录](report.json) 中查询 case。两站均为 Kubernetes 1.31.0、containerd 1.7.18、Linux amd64。核对器从采样原件重建三层 UID 与起点、事件、终点的 UTC 纳秒文本，另用节点代号对应的主机、完整容器 ID、节流周期增量复算摘要。同时对比浏览器显示的原记录和返回结果。不依赖列表顺序或同名对象。

| 集群 | 记录 | case | 预期节流增量 | 打开 / 返回（ms） |
| --- | --- | --- | ---: | ---: |
| A | E02 | pulse | 41 | 122 / 415 |
| A | E04 | rebuilt | 0 | 57 / 47 |
| A | E05 | rescheduled | 0 | 65 / 77 |
| A | E09 | re-enabled | 0 | 49 / 33 |
| B | E01 | control | 0 | 83 / 91 |
| B | E03 | control-after | 0 | 122 / 119 |
| B | E06 | short | 0 | 66 / 29 |
| B | E07 | new-root | 0 | 60 / 29 |
| B | E08 | still-authorized | 0 | 97 / 69 |

- **底层采样**　应命中 9，实际命中 9，漏采与错绑均为 0。两次拒绝无对象输出。授权观察者共读 166 次，写 0 次。关闭 CRI 的 18 次独立对照全部缺失身份，不能计入有效命中。B08 记录的是节点 `cpu.stat`，没有加载 BPF。真实主机授权和映射仍待证。
- **页面回放**　9 次到达和返回均正确。E06 晚到 17.57 秒，没有串到 E07。13 个拒绝场景均无目标详情。再改动 12 个单字段或增加重复回执，13 次均拒绝。2 次延迟失效、2 次回程拒绝。浏览器无外部请求，驱动时间不含真实网络或人工操作。
- **未覆盖**　跨站历史授权、单次兑换、撤权传播、现场定位耗时和至少十集群的核对仍待独立验证。多义、无权或停用时只保留原站点获准操作。若错绑、泄露、错误回程或授权无法核实，立即停试并隔离该批记录，禁止退回到按名称或当前归属查询。

## 复跑与清理

在本仓根执行。前两条仅使用 Python 标准库。第三条优先读取父目录下的 `kubuddy-frontend`，也兼容原目录 `ku-frontend`，额外只读比对已固定的 Git 对象。重新生成时按[浏览器步骤](https://github.com/tuxbuddy/kubuddy-frontend/blob/77c0803d58a379dd7a5ae1536199faa5d71b809a/tools/c07/REVIEW.md)复跑，保留新的耗时分布，复核归属后再更新浏览器版本与摘要。

```sh
python3 -B scripts/ci/c07/verify.py
python3 -B -m unittest discover -s scripts/ci/c07
python3 -B scripts/ci/c07/verify.py --workspace ..
```

本目录不创建集群、凭据、后台服务或临时数据库。关闭静态页后可删除自行指定的截图输出目录。现场试验准备与清理由 [B08](../b08/README.md#重建试验) 单列。
