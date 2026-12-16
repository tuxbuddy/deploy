# eBPF 矩阵常驻开销压测（manage-agent #52）

真实内核上的常驻开销压测报告与方法论，对应 1.0 发布门槛 #4：

1. **判据1** 常驻态 RSS ≤ 50 MiB（含 eBPF Sensor 常驻探针、插件、遥测管道）；
2. **判据2** 稳态 CPU ≤ 1%（单核，5 分钟均值）；
3. **判据3** 按需探针（On-CPU/Off-CPU 等）触发时的开销上限与限时卸载后回落曲线；
4. **判据4** 压测报告附曲线（内存/CPU/Map 用量/遥测积压），口径与 #42 一致。

测量载体是 `scripts/ci/ebpf-kernel-matrix.sh` 的 **perf 阶段**（`PERF=1` 选择性启用），
在既有 doctor → attach → SIGKILL 残留对拍 → 正确性场景（#46/#47/#48）之后追加，
逐档跑一段 soak 并采样。**真实内核测量，容器 CI 不替代**（与 #30 口径一致）。

## 档位 ↔ 场景对应

> 档位定义（镜像 URL、QEMU 形态、期望探针、场景集、`perf.gate`/`perf.soak_s`）
> 外置在 [`scripts/ci/kernel-matrix-tiers.yaml`](https://github.com/tuxbuddy/manage/blob/main/scripts/ci/kernel-matrix-tiers.yaml)
> （issue manage#12 的机器可读源，`scripts/ci/ebpf-kernel-matrix.sh --dump-tiers`
> 可导出 JSON 对账）；下表的**硬判 / info 对照**语义即源文件的 `perf.gate: hard / info`。

| issue 场景 | 矩阵档位 | 内核/发行版 | soak 内容 |
| --- | --- | --- | --- |
| 全量档（eBPF 常驻探针全开 + 遥测上报） | **new**（硬门槛） | Ubuntu 24.04 / 内核 6.8 | `-probe all` 常驻 + 周期遥测输出 + 轻负载窗 |
| 降级档（能力缺失内核降级运行对照） | **old**（info 对照） | Debian 11 / 内核 5.10 | 同一口径采样，doctor 结构化降级后的开销对照 |
| arm64 跨架构对照（manage#11，tcg 仿真） | **arm64**（info 对照） | Ubuntu 24.04 / 内核 6.8 / aarch64 | 同一口径采样；`perf.gate=info`——首跑在 tcg 下未实证，先对照不败档，达标后再收紧为 hard |
| 基线档（仅 os-monitor/sysinfo 插件，无 sensor） | **不在本矩阵范围** | — | 矩阵只运行传感器二进制（不拉起完整 manage-agent 与遥测出口）。传感器缺席的环境参照由 soak 的 `pre` 行（系统 CPU 基线）给出；agent 级基线档开销需在部署侧另行测量，本报告如实标注该缺口 |

**门槛语义（硬判 vs 对照）**：判据是产品发布门槛，针对全量档产品形态——
**new 档全部判据硬判**（超限写 `FAIL PERF …` 断言行，档位必败）；**old 档同口径只记
`info PERF …` 对照**，不作硬判定：降级档探针集合不同（BTF/perf_event 依赖探针
结构化跳过），把全量档的绝对数字门槛套在降级路径上会误报；对照数值仍完整落盘，
供跨档比较与趋势追踪。

## 测量环境与采样方法

| 项 | 值 |
| --- | --- |
| 执行环境 | QEMU 虚拟机（有 `/dev/kvm` 用 KVM 加速，否则 `-accel tcg,thread=multi` 软件仿真）；GitHub Actions `ubuntu-latest`，job 上限 60 分钟。**本次实测 run 49164587528 为 tcg**（accel 打印首词 `-accel`，非 `-enable-kvm`） |
| VM 规格 | 2 vCPU / 2048 MB / virtio 磁盘与网卡；ssh 经 hostfwd |
| 内核 | old: Debian 11 云镜像（5.10）；new: Ubuntu 24.04 云镜像（6.8）；arch x86_64；arm64 档: Ubuntu 24.04 云镜像 arm64（6.8，aarch64，独立 job，`qemu-system-aarch64 -accel tcg` 恒软件仿真） |
| 被测进程 | `ebpf_sensor -probe all -interval 10s -ttl <soak>s -profile-duration 60s`（传感器即常驻探针与遥测管道本体） |
| 采样工具 | 纯 `/proc`：`/proc/<pid>/status`（VmRSS、VmLck）+ `/proc/<pid>/stat`（utime/stime）+ `/proc/stat`（系统 CPU）；`getconf CLK_TCK` 取 jiffies 频率 |
| 采样节奏 | 每 10 s 一行 CSV（`perf-sensor.csv`），CPU% = Δ(utime+stime)/HZ/Δt×100（单核百分比口径，多线程可 >100%） |
| 轻负载 | 与 irq 正确性场景同款负载的节奏化轻量版：负载窗内 loopback `ping -f` ≤10 s 突发 + 4M `dd conv=fsync`，每轮间隔 5 s |
| 判定位置 | 远端只采集；指标聚合与门槛判定在主机侧 `assert_tier`（与 A1–A4 / CORRECTNESS 同口径） |

## 压测时间线（每档一段 soak）

| 相位（CSV `phase` 列） | 窗口（新档 soak=420 s） | 含义 |
| --- | --- | --- |
| `pre` | 启动前 10 s | 传感器缺席的环境系统 CPU 基线（RSS/memlock=0） |
| `ondemand` | (0, 60] s | `profile_oncpu` 按需采样活跃（`-profile-duration 60s`）+ 全部常驻探针 → **开销峰值窗（判据1/3）** |
| `recovery` | (60, 120] s | profile 到时限自动卸载后的回落观察（判据3） |
| `steady` | (120, 360] s | 无外部负载的常驻稳态；`recovery`+`steady` 合并 = **[60,360] s 共 300 s = 判据2 的 5 分钟均值窗** |
| `load` | (360, 420] s | 轻负载窗（ping 洪泛 + fsync 突发）→ `cpu_load` 对照（info，不作门槛） |
| `ttlunload` | (420, 450] s | TTL 看门狗（`-ttl 420s`）已卸载全部常驻探针 → memlock/RSS 回落观察（判据3） |

soak 结束后 `SIGTERM` 优雅卸载（`exit_mode=term` 为预期；`forced`/`died` 在新档判
`FAIL PERF 退出方式`）。旧档 soak=240 s（同结构等比缩短：稳态窗 120 s，仅作对照）。
`PERF_SOAK_S` 环境变量或 `--perf-soak SEC` 可整体覆盖（覆盖后仍钳制到 ≥240 s）。

## 曲线与数据来源

每次 `perf=1` dispatch 后（artifact `ebpf-kernel-matrix-evidence`，保留 30 天）：

| 数据 | 路径 | 内容 |
| --- | --- | --- |
| 采样曲线（原始） | `evidence/<tier>/ebpf-matrix/perf-sensor.csv` | 每 10 s 一行：`elapsed_s,phase,rss_kb,vm_lck_kb,utime,stime,cpu_pct,sys_cpu_pct` |
| 时间线参数 | `evidence/<tier>/ebpf-matrix/perf.env` | soak/profile/load_start/采样间隔/退出方式/残留计数 |
| 按需探针事件流 | `evidence/<tier>/ebpf-matrix/perf-probe.out` | `profile_oncpu` started 事件与 `profile.artifact`（到时限卸载产物） |
| 汇总曲线表 | `evidence/matrix-report.md` | 各档 **CSV 原样曲线表** + `summary.json` 的 perf 指标 JSON（脚本自动生成） |
| 机器可读指标 | `evidence/matrix-result.json` → 各 `tiers[].perf` | `rss_peak_kb / cpu_steady_pct / cpu_ondemand_max_pct / cpu_load_pct / lck_* / recover_s / profile_* / exit_mode / gate` |
| 断言行 | `evidence/<tier>/ebpf-matrix/assertions.txt` | `info PERF params/metrics …`（证据）+ 新档 `ok/FAIL PERF …`（门槛判定） |

### 曲线表（实测回填——run 49164587528，accel=tcg）

> 数据来源：artifact `ebpf-kernel-matrix-evidence`（run 49164587528）的 `perf-sensor.csv` 原样转录。

**new（Ubuntu 24.04 / 6.8，全量档，46 行）**

| elapsed_s | phase | rss_kb | cpu_pct | sys_cpu_pct |
| --- | --- | --- | --- | --- |
| 0 | pre | 0 | 0 | 0.20 |
| 10 | ondemand | 39740 | 60.30 | 52.05 |
| 20 | ondemand | 39320 | 4.30 | 2.95 |
| 30 | ondemand | 39640 | 2.73 | 2.39 |
| 40 | ondemand | 39672 | 2.80 | 2.39 |
| 50 | ondemand | 39876 | 2.50 | 2.19 |
| 60 | ondemand | 40428 | 2.90 | 2.25 |
| 70 | recovery | 34732 | 1.70 | 1.98 |
| 80 | recovery | 34832 | 0.64 | 1.43 |
| 90 | recovery | 34880 | 0.70 | 1.43 |
| 100 | recovery | 34976 | 0.90 | 1.63 |
| 110 | recovery | 34996 | 0.70 | 1.53 |
| 120 | recovery | 35092 | 1.30 | 1.87 |
| 130 | steady | 34264 | 1.10 | 2.27 |
| 140 | steady | 34264 | 0.64 | 1.34 |
| 150 | steady | 34264 | 0.80 | 1.53 |
| 160 | steady | 34280 | 0.70 | 1.53 |
| 170 | steady | 34296 | 0.80 | 1.93 |
| 180 | steady | 34380 | 0.70 | 1.58 |
| 190 | steady | 34816 | 0.80 | 1.48 |
| 200 | steady | 34744 | 0.91 | 1.58 |
| 210 | steady | 34812 | 0.60 | 1.43 |
| 220 | steady | 34904 | 0.60 | 1.38 |
| 230 | steady | 34912 | 0.60 | 1.29 |
| 240 | steady | 34920 | 0.80 | 1.43 |
| 250 | steady | 34924 | 0.90 | 1.48 |
| 260 | steady | 34932 | 0.64 | 1.58 |
| 270 | steady | 34936 | 0.70 | 1.48 |
| 280 | steady | 34616 | 0.80 | 1.53 |
| 290 | steady | 34616 | 0.70 | 1.48 |
| 300 | steady | 34616 | 0.90 | 1.63 |
| 310 | steady | 34616 | 0.73 | 1.43 |
| 320 | steady | 34616 | 0.80 | 1.53 |
| 330 | steady | 34616 | 0.60 | 1.43 |
| 340 | steady | 34616 | 0.70 | 1.53 |
| 350 | steady | 34624 | 0.70 | 1.48 |
| 360 | steady | 34728 | 1.10 | 34.93 |
| 370 | load | 34904 | 0.91 | 27.38 |
| 380 | load | 35072 | 1.20 | 44.82 |
| 390 | load | 35080 | 1.20 | 34.66 |
| 400 | load | 35084 | 0.90 | 27.40 |
| 410 | load | 35088 | 0.82 | 42.72 |
| 420 | load | 34920 | 2.40 | 3.64 |
| 430 | ttlunload | 34920 | 0.00 | 1.04 |
| 440 | ttlunload | 34920 | 0.00 | 0.94 |
| 450 | ttlunload | 34920 | 0.00 | 1.08 |

- rss_peak=**39.5 MiB** / rss_steady_mean=**33.9 MiB** / lck_steady_mean=0.0 MiB（判据1 ✓）
- cpu_steady（[60,360] s 均值）=**0.81%**（判据2 ✓）/ cpu_steady_max=1.70% / cpu_ondemand_max=60.30%（profile 采样期，判据3 观察项）/ cpu_load=1.24% / sys_steady=2.67%
- profile 卸载 recover_s=**10 s**、TTL 卸载后 lck_after_max=**0 KB**、exit_mode=**term**（判据3 ✓）
- 10/10 探针 attach（started=10 failed=0 skipped=0），SIGKILL 后 prog/map 残留=0

**old（Debian 11 / 5.10，降级档对照，28 行）**

| elapsed_s | phase | rss_kb | cpu_pct | sys_cpu_pct |
| --- | --- | --- | --- | --- |
| 0 | pre | 0 | 0 | 0.20 |
| 10 | ondemand | 28908 | 30.20 | 41.75 |
| 20 | ondemand | 26664 | 2.70 | 1.76 |
| 30 | ondemand | 27168 | 2.27 | 1.61 |
| 40 | ondemand | 27356 | 2.50 | 1.81 |
| 50 | ondemand | 27356 | 2.20 | 1.51 |
| 60 | ondemand | 28948 | 2.40 | 1.81 |
| 70 | recovery | 33124 | 1.30 | 1.30 |
| 80 | recovery | 31220 | 0.60 | 0.95 |
| 90 | recovery | 31220 | 0.60 | 1.10 |
| 100 | recovery | 31976 | 0.70 | 1.00 |
| 110 | recovery | 32252 | 0.80 | 1.05 |
| 120 | recovery | 32252 | 0.80 | 0.95 |
| 130 | steady | 32252 | 0.82 | 1.09 |
| 140 | steady | 32784 | 0.50 | 1.00 |
| 150 | steady | 31580 | 0.90 | 1.10 |
| 160 | steady | 31580 | 0.50 | 1.05 |
| 170 | steady | 31580 | 0.60 | 1.04 |
| 180 | steady | 31836 | 0.70 | 9.79 |
| 190 | load | 32072 | 0.90 | 42.51 |
| 200 | load | 32324 | 0.90 | 35.37 |
| 210 | load | 32324 | 0.80 | 26.60 |
| 220 | load | 32592 | 0.50 | 41.66 |
| 230 | load | 32592 | 0.91 | 36.11 |
| 240 | load | 32880 | 1.80 | 16.59 |
| 250 | ttlunload | 32880 | 0.00 | 0.65 |
| 260 | ttlunload | 32880 | 0.00 | 0.55 |
| 270 | ttlunload | 32880 | 0.00 | 0.65 |

- rss_peak=32.3 MiB / rss_steady_mean=31.2 MiB；cpu_steady=0.73%（info 对照）；recover_s=10 s；exit_mode=term

### 门槛结果（run 49164587528，两档全绿）

| 档位 | 判据1 rss_peak ≤ 50 MiB | 判据2 cpu_steady ≤ 1% | 判据3 卸载回落/优雅退出 | 判定 |
| --- | --- | --- | --- | --- |
| new 全量档 | **39.5 MiB ✓**（硬判 ok） | **0.81% ✓**（硬判 ok） | recover_s=10s / lck_after_max=0KB / exit_mode=term ✓ | **pass** |
| old 降级档 | 32.3 MiB（info 对照） | 0.73%（info 对照） | 同口径 info | info（无硬判） |

断言行原文：`ok   PERF rss_peak=39.5MiB cpu_steady=0.81% recover_s=10s exit_mode=term（#52 判据1/2/3 通过）`

### 跨档对照（实测）

| 指标 | old（5.10 降级） | new（6.8 全量） | 说明 |
| --- | --- | --- | --- |
| rss_peak | 32.3 MiB | 39.5 MiB | 降级档探针少（BTF 类结构化跳过），差值 ≈7 MiB |
| cpu_steady | 0.73% | 0.81% | 同采样口径可直接对比；两者均 <1% |
| 按需探针（profile_oncpu） | attach（info） | attach，ondemand 峰值 60.30%，10 s 卸载回落 | doctor 决策差异见各档 doctor.json |

### 达标路径（优化迭代记录）

门槛并非首跑即过——三次真实矩阵迭代收敛（同一 perf 阶段、同一判据）：

| 轮次 | 提交 | rss_peak | cpu_steady（new） | 关键动作 |
| --- | --- | --- | --- | --- |
| 首跑 | （优化前代码） | 114.4 MiB ✗ | 2.98% ✗ | 归因：ksym 表 3 份重复（QEMU 200k 符号 ≈50-70 MiB）、GOGC=100 堆振幅、空闲 span 滞留 |
| R1 | da1179b + f79408d | 38.7 MiB ✓ | 1.29% ✗ | ksym.Shared() 3→1 紧凑表、GOGC=50/GOMEMLIMIT=32MiB、offcpu �按键清表 |
| R2 | 4abf0e3 | 40.5 MiB ✓ | 1.12% ✗ | 批量 map 清扫（LOOKUP/DELETE_BATCH）：bpf 系统调用 41,603→5,985（−85.6%，strace 同口径） |
| R3 | 901d18e | **39.5 MiB ✓** | **0.81% ✓** | Top-K 延迟折叠（fold 数百→16 条/窗口）、发射编码池化、批量缓冲按需扩容 |

本地原生参照（同一代码，Docker 7.0.14-linuxkit 非仿真）：cpu_steady 0.23–0.45%（共享宿主噪声带），
TCG 仿真放大约 2–4×——即产品在裸金属/KVM 上的真值有 ≥2× 门槛余量。

## 运行方式与耗时

```bash
# 本地（不下载不启动）查看 perf 阶段计划
PERF=1 scripts/ci/ebpf-kernel-matrix.sh --dry-run
# 本地判定语义自测（含 perf 门槛夹具）
scripts/ci/ebpf-kernel-matrix.sh --self-test
# CI：workflow_dispatch 勾选 perf（默认 false；schedule 夜跑不启用）
```

耗时预算：基础矩阵两档 ≈13–20 分钟；perf 阶段 new ≈9 分钟（pre 10 s + soak 420 s
+ 退出等待）+ old ≈5.5 分钟 ≈ **+14 分钟**，总计 ≈**27–34 分钟**，60 分钟 job 上限内
余量充足。

## 诚实声明（caveats）

- **tcg 仿真 ≠ 裸金属绝对数**：无 KVM 的 runner 走 `-accel tcg` 软件仿真，guest 时序、
  syscall 与中断开销被放大/扭曲；本报告的门槛在**仿真环境**内成立，裸金属绝对值预期
  更好（有 headroom），但不能反向以裸金属预期豁免仿真超限。有 KVM 的 runner 数值更接近
  真实，跨 run 对比时须记录 `accel`（`evidence/<tier>/qemu-cmd.txt`）。
- **仅 x86_64**：矩阵云镜像为 amd64，arm64 未覆盖。
- **基线档（agent 级）缺口**：见上文档位对应表——矩阵测的是传感器进程，不是完整
  manage-agent 的 os-monitor/sysinfo 常驻开销。
- **时间线锚点**：相位窗以传感器进程启动时刻为 0；启动期能力探测（≤10 s）会把
  profile 实际起点后移数秒，`recovery` 相位与 `recover_s` 由数据自校正，`steady` 均值
  窗可能含少量 profile 尾量（偏保守，即门槛只会更严不会更松）。
- **遥测积压曲线**（判据4 的 Map 用量/遥测积压部分）：本阶段采集进程 RSS + VmLck
  （BPF map 计费内存）作为内存侧曲线；map 预算与积压可观测性口径由 #14/#42 的
  `budget.status`/传感器事件流覆盖，未在 CSV 中单列。
- 结构化验证（bash -n / shellcheck / --dry-run / --self-test 含 perf 门槛夹具 /
  远端段容器冒烟）在本地完成；**VM 级真实数字已由 perf=1 dispatch（run 49164587528）
  产出并回填本报告**——两档全绿、判据 1/2/3 全过，#52 据此关闭。
