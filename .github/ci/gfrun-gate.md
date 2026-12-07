# gfrun TADD 数值冒烟

## main：标准模型执行

`gfrun-main` 默认执行，直接下载当前 run 的 `bench-evidence-main`，核对 LLVM、构建仓、Bench、工具链和 ELF 的来源及校验和。执行 Bench 任务生成的原版 `tadd_fp32_16x16.elf`（`res_check=on`），不重编算子或修改模型。使用锁定的 SSM 候选版本构建 `gfrun`，单 PE 执行；要求退出码为 `0`、标准完成行报告 `R2=0`，且日志无非法指令、断言失败或死锁。`gfrun-evidence-main` 保留模型构建日志、执行日志、退出码、配套版本和校验和。

`main-gate-result` 汇总 pre-check、工具链构建、Bench 编译和 `gfrun-main` 的结果。完成正负向 PR 验收后，在主仓 `dev-llvm15_56` 的规则中要求该汇总检查通过；如果已经要求了 `llvm-lit` 或 `asl-model-joint-gate`，试运行期需要从必过列表移出这两项。

- lit 是独立的观察任务：PR 默认开启，设 `MAIN_RUN_LIT=false` 可关闭；手动运行用 `run_lit` 选择。报告仍记录失败，失败或跳过不影响主链路。后续与部门成员修复历史问题后，再决定何时恢复必过。
- ASL 是补充验证：main 默认不跑，可用仓库变量 `ENABLE_MAIN_ASL=true` 开启，不影响汇总。

### 待部门核实的 main 基线

| 项目 | 当前 CI 使用 | 待确认 |
| --- | --- | --- |
| 构建仓与组件 | 构建仓跟随 `main`；组件随 `init-src`，预期为 musl `linx`、TileOP `linx`、jemalloc `linx`、Linux `main`；每轮记录实际 SHA，不自动使用 PR 同名分支。 | 给出 `linx-toolchain-build`、musl、TileOP、jemalloc、Linux 的一套已联调提交 SHA，用于填入 `tracks.main.toolchain_build` 和 `tracks.main.components`。 |
| SuperNPUBench | 沿用 `ops-20261030` / `92ecf231270dcfdbca975580d9644c7e68eb0ed6`。编译覆盖 TADD、MatMul、FA、ReduceMax、Top-K；模型执行先覆盖 TADD。 | 确认该提交是否为正式基线，以及是否要增补模型执行用例。 |
| SuperScalarModel | `0.58.7` / `923b5b27447c9603d3f4bb545c9da56ae81f4e3d`；有历史 TADD 通过记录，仍需在当前工具链与云端 Runner 上验证。 | 确认部门推荐的正式 SSM 提交及配套 Bench 版本。 |

## 0.59：编译先验收，标准模型待确认

`gate-059-compile-result` 只汇总 pre-check、整链构建和 Bench 编译。lit 默认并行执行，`RUN_059_LIT=false` 可关闭，手动触发用 `run_lit`；ASL 默认关闭，可通过 `ENABLE_059_ASL=true` 启用。两者都不参与编译汇总。若 fork 已将这些观察项设置为必过，需同步调整分支规则才能做到合入不阻塞。

| 项目 | 当前配置或证据 | 待确认 |
| --- | --- | --- |
| 构建仓与配套组件 | 构建仓、musl、jemalloc、Linux 使用固定 SHA；Linx-TileOP-API 跟随 `0.59` 分支，每轮在 `source-versions.txt` 记录实际 SHA。 | 与部门确认需要复现某轮时，可将对应 TileOP SHA 临时固定；常规门禁跟随分支最新提交。 |
| SuperNPUBench | `ops-20261110` / `52182c787a236196a4bd94d3395833b04b71822f`。编译覆盖 TADD、MatMul、ReduceMax、Top-K；FA 因 intra-ABI 问题暂跳过。MatMul 和 Top-K 仅对特定 TLSU macro-form 诊断允许物理反汇编复核。 | 确认 FA 恢复条件，以及正式模型用例、PE、ABI、结束协议和数值判据。 |
| SuperScalarModel | `tracks.0.59.superscalar_model.commit=null`。历史测试中，旧模型不支持所测 0.59 ELF 的 intra-ABI 编码，更新的候选模型拒绝所测裸机程序的结束请求。 | 确认能运行本轮原版 Bench ELF 的模型 SHA。若正式用例改用 hosted 或其他完成协议，先更新执行命令和结果判据。 |

按标准单 PE TADD 协议确认模型后，填写 `tracks.0.59.superscalar_model.commit` 即可试跑 `gfrun-059`：它下载本轮 `bench-evidence-0.59`、核验来源并执行 ELF。当前该 Job 因缺少版本而跳过；编译汇总绿灯不代表模型门禁通过。`gate-059-full-result` 在模型未配置或未通过时明确失败，暂不设为 required check；试运行只要求 `gate-059-compile-result`，待模型正负向验收后再将完整汇总设为必过。

原 `gfrun-gate` 保留为诊断，通过 `ENABLE_GFRUN=true` 启用，结果不影响编译汇总，也不能替代标准执行。

该任务下载同一 workflow run 的 `linx-toolchain-<track>`，校验工具链包 SHA-256 及 LLVM、TCB 源码 SHA，再用当前构建线固定的 SuperNPUBench 源码，以 `res_check=on` 编译 `tadd_fp32_16x16`。测试专用 `_end` 不修改各线原有的 `_start` 前缀。

`0.59` 的工具链构建和缓存预热使用 [`versions.json`](versions.json) 中的配套仓版本；LLVM 使用本轮被测提交。PR 头分支的同名配套分支不会覆盖这些配置。

模型从 `LinxISA/SuperScalarModel` 拉取 `versions.json` 中的 `common.superscalar_model.commit`，应用同目录的 `gfrun-model-finisher.patch` 后现场构建；如需使用 Runner 可访问的 Git 镜像，设置 `GFRUN_MODEL_REPO`，提交 SHA 仍固定。补丁仅允许显式启用 test finisher 时的单次 32 位 MMIO store 到达 finisher 处理函数。该测试验证数值自检和模型 test finisher，日志记录 `formal_kernel_end=not_invoked`。

| 用例 | 通过条件 |
| --- | --- |
| 正常参考值 | 单 PE、退出码 `0`、`a0`（`R2`）为 `0`，run-state 确认 finisher 触发及模型完成，无执行错误、PC 停点或 block limit |
| 参考值改为 `a+b+1` | 诊断运行在失败分支读到 `R2=1`；另一次无停点运行超时退出 `124`，未触发 finisher、无执行错误 |
| 关闭 finisher | 正例运行退出 `1`，在 finisher MMIO 地址报未映射 |

`gfrun-experimental-evidence-0.59` 保留版本信息、补丁、ELF 和反汇编、构建日志及模型的日志、退出码和可用的 run-state JSON。若源码、工具链或模型行为不匹配，诊断步骤报错并上传已生成的产物。
