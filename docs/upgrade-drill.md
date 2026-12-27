# 真实版本升级演练（deploy#32）

**固定版本演练**　0.4.2 重建版到 0.9.0 的服务端迁移、控制台、Agent、双插件、告警复测和两条恢复路径见[单机面板实测](panel-recovery.md)。本页保留此前的 0.6.0 路径。

> 与 `fullchain-e2e.sh` 的**快速重建验证**互补：重建档只证明「新镜像能起来」；
> 本档（**真实升级验证**）证明「从上一个支持的版本组合升到候选」的数据保留、
> 旧 agent 过渡与回滚路径。首次真实演练于 2026-12-25 在本机一次性隔离
> Compose + SQLite 环境完成，脚本与结论如下。

## 一、可复跑命令

```bash
# 两镜像必须真实存在（远端镜像或本地构建均可，来源与摘要见下表）
BASELINE_IMAGE=<registry>/manage-service:0.6.0 \
BASELINE_VERSION=0.6.0 \
CANDIDATE_IMAGE=<registry>/manage-service:<candidate-tag> \
CANDIDATE_VERSION=<候选自报版本> \
AGENT_IMAGE=<registry>/manage-agent:0.6.0 \
bash scripts/ci/upgrade-drill.sh
```

脚本六步全自动：基线起栈（版本自报核验）→ 种子数据 → 旧 agent 注册 +
历史任务 → 升级前快照 → 升级 + 全面核验 → 候选启动失败演练 + 快照回滚。
任一步不满足即非零退出；EXIT trap 清理一次性栈，不污染宿主环境。

## 二、版本配对表（2026-12-25 首次演练实测）

| 角色 | 版本（自报） | 来源 commit | 镜像摘要（不可变） |
| --- | --- | --- | --- |
| 基线 | 0.6.0 | `deca7b50780e`（tag v0.6.0） | `sha256:96d713278641be3dba6…` |
| 候选 | 0.7.0-drill | `b199e1253e7f`（origin/main） | `sha256:6baadec5c7445287c8d0…` |
| 旧 agent | 0.6.0 | manage-agent tag v0.6.0 | `sha256:26e46db6c71b45a71f57…` |

正式发版时把候选列换成候选 release 镜像（固定 tag + digest）重跑即可；
摘要用 `docker image inspect <image> --format '{{.Id}}'` 记录。

## 三、实测结论（2026-12-25）

| 环节 | 结果 | 实测 |
| --- | --- | --- |
| 升级前快照 | ✅ | <1s（app.db + WAL tar；停服窗口内做） |
| 升级（同卷换镜像） | ✅ | 候选 3s 起服务健康；`/version` 自报 0.7.0-drill @ b199e1253e7f |
| 登录与数据保留 | ✅ | 同凭据登录成功；项目/告警规则/agent/历史任务全部可读 |
| 新任务写入 | ✅ | 升级后创建 ops 任务成功（迁移后写路径正常） |
| 旧 agent 过渡 | ✅ | v0.6.0 agent 身份不变（id=1），心跳跨升级连续，agent 日志无错误——HTTP 控制面协议向后兼容 |
| 候选启动失败模拟 | ✅ | 显式 `CONFIG_PATH` 缺挂载 → ms#133 fail-fast 拒载 crashloop（按设计拒绝，非静默错配） |
| 回滚（基线+快照） | ✅ | 25s 全程（停服 → 删卷 → 快照还原 → 基线起栈 → 登录/数据核验） |
| 丢失窗口 | ✅ | = 快照之后的写入（演练中升级后新建的任务被回滚掉）；**≤ 一个备份周期**（备份越频繁窗口越小） |

### 升级前置条件（本次实测发现，操作手册口径）

1. **`CONFIG_PATH` 指向的配置文件必须真实存在**（ms#133 起显式指定即要求
   存在）：Compose 部署必须保留 `../configs/manage-service.yaml:/etc/manage/config.yaml`
   挂载；缺挂载会在候选版启动即拒绝（fail-fast，不会再静默用默认值起）。
2. 配置键面受严格解码约束（ms#127 起）：旧部署配置里的已下线键（如
   `ai.*` / `agent_tcp.*` 死段）需在升级前清理，否则候选拒载。
3. agent 侧无前置条件：v0.6.0 agent 对 v0.7.x 控制面协议兼容（本轮实证）。

## 四、回退步骤（生产口径）

1. 停新版本服务（`docker compose stop manage-service`）。
2. 恢复最近一次备份到数据卷（SQLite：停服窗口内整卷替换 `app.db*`；
   `scripts/backup.sh` 产物即备份周期单位）。
3. 镜像回退到上一支持版本（`BASE_IMAGE=<旧版>` 后 `up -d`）。
4. 核验：登录、资产/agent 身份、历史任务可读、新任务可建。
5. 记录恢复耗时与丢失窗口（= 最后备份之后的写入），超一个备份周期视为
   演练失败。

## 五、与重建验证的分工

| | 快速重建验证（fullchain-e2e.sh，CI 每次跑） | 真实升级验证（upgrade-drill.sh，发版前/手动） |
| --- | --- | --- |
| 证明 | 新组合全新安装可用 | 旧组合 → 新组合的就地升级路径 |
| 数据 | 空库起 | 预置项目/规则/agent/历史任务，升级后核对 |
| 回滚 | 无 | 候选启动失败 → 快照回滚 → 再核验 |
| 触发 | CI 每次 push | 发版前手动，或候选镜像出 tag 时 |
