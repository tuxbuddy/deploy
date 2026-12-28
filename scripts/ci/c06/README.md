# C06 · 五仓对账

[部署 #52](https://github.com/tuxbuddy/deploy/issues/52) · [组织 #35](https://github.com/tuxbuddy/TuxBuddy/issues/35) · [档位与退出](../../../docs/security-events.md)

[固定记录](evidence.json) 只含公开样例。四方提交与部署基线见 `pins`。正式插件标签缺少 security-sensor，检测引擎和规则未锁版，已归档的两个容器状态仅含关闭和缺依赖时驻留。原生上报和正式入账未接通。

在本仓根执行。首两条用 Python 3.11+ 和已提交的数据独立复算。第三条需父目录下有五个同名仓库、固定提交与插件 v0.2.0 对象，用 `git show` 只读比对原始配置、同批样例、宿主帧、服务可见记录和浏览器结果。没有网络读取或启动检测。重建材料需在复核输入后增加 `--write`。

```sh
python3 -B scripts/ci/c06/verify.py
python3 -B -m unittest discover -s scripts/ci/c06
python3 -B scripts/ci/c06/verify.py --workspace ..
```

交付物配置严格解析由插件仓的 `go test ./internal/config ./cmd/sensor` 执行。宿主另验调度。脚本只核对相同内容，不用字符串检索替代解析。若将来调整线格式、保留或入账策略，应先补齐评审和真实证据，不能只刷新测试摘要。
