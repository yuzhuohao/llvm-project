# gfrun TADD 数值冒烟

## main：标准模型执行

`gfrun-main` 默认执行，直接下载当前 run 的 `bench-evidence-main`，核对 LLVM、构建仓、Bench、工具链和 ELF 的来源及校验和。执行 Bench 任务生成的原版 `tadd_fp32_16x16.elf`（`res_check=on`），不重编算子或修改模型。使用锁定的 SSM 候选版本构建 `gfrun`，单 PE 执行；要求退出码为 `0`、标准完成行报告 `R2=0`，且日志无非法指令、断言失败或死锁。`gfrun-evidence-main` 保留模型构建日志、执行日志、退出码、配套版本和校验和。

`main-gate-result` 汇总 pre-check、工具链构建、Bench 编译和 `gfrun-main` 的结果。完成正负向 PR 验收后，在主仓 `dev-llvm15_56` 的规则中要求该汇总检查通过；如果已经要求了 `llvm-lit` 或 `asl-model-joint-gate`，试运行期需要从必过列表移出这两项。

`LinxISA/SuperScalarModel` 是私有仓。main 仓内 PR 的自有 Runner 从 `/home/llvm-gate/ci/models/SuperScalarModel` 读取模型仓。该仓须有独立的 `.git` 目录、对 Runner 用户可读，并包含 `versions.json` 中锁定的提交。每轮在独立临时目录中检出该提交并构建，源仓不需要写权限。

个人 fork 的托管 Runner 无法直接读取私仓。部门若提供获准且 Runner 可读的 GitHub 镜像，可在 Actions Variables 中设置 `GFRUN_MODEL_REPO` 为不带凭证的 HTTPS 仓库地址；镜像仍须包含锁定的提交。没有可访问的来源时模型检查会明确报错，不会把跳过算作通过。

- lit 是独立的观察任务：PR 默认开启，设 `MAIN_RUN_LIT=false` 可关闭；手动运行用 `run_lit` 选择。报告仍记录失败，失败或跳过不影响主链路。后续与部门成员修复历史问题后，再决定何时恢复必过。
- ASL 是补充验证：main 默认不跑，可用仓库变量 `ENABLE_MAIN_ASL=true` 开启，不影响汇总。

### 待部门核实的 main 基线

| 项目 | 当前 CI 使用 | 待确认 |
| --- | --- | --- |
| 构建仓与组件 | 构建仓跟随 `main`；组件随 `init-src`，预期为 musl `linx`、TileOP `linx`、jemalloc `linx`、Linux `main`；每轮记录实际 SHA，不自动使用 PR 同名分支。 | 给出 `linx-toolchain-build`、musl、TileOP、jemalloc、Linux 的一套已联调提交 SHA，用于填入 `tracks.main.toolchain_build` 和 `tracks.main.components`。 |
| SuperNPUBench | 沿用 `ops-20261030` / `92ecf231270dcfdbca975580d9644c7e68eb0ed6`。编译覆盖 TADD、MatMul、FA、ReduceMax、Top-K；模型执行先覆盖 TADD。 | 确认该提交是否为正式基线，以及是否要增补模型执行用例。 |
| SuperScalarModel | `0.58.7` / `923b5b27447c9603d3f4bb545c9da56ae81f4e3d`；有历史 TADD 通过记录，仍需在当前工具链与云端 Runner 上验证。 | 确认部门推荐的正式 SSM 提交及配套 Bench 版本。 |

## 0.59：实验性模型执行

原 `gfrun-gate` 保留给 `0.59`，通过 `ENABLE_GFRUN=true` 启用。试运行期间不将它设为必过检查。

该任务下载同一 workflow run 的 `linx-toolchain-<track>`，校验工具链包 SHA-256 及 LLVM、TCB 源码 SHA，再用当前构建线固定的 SuperNPUBench 源码，以 `res_check=on` 编译 `tadd_fp32_16x16`。测试专用 `_end` 不修改各线原有的 `_start` 前缀。

模型从 `LinxISA/SuperScalarModel` 拉取 `versions.json` 中的 `common.superscalar_model.commit`，应用同目录的 `gfrun-model-finisher.patch` 后现场构建；如需使用 Runner 可访问的 Git 镜像，设置 `GFRUN_MODEL_REPO`，提交 SHA 仍固定。补丁仅允许显式启用 test finisher 时的单次 32 位 MMIO store 到达 finisher 处理函数。该测试验证数值自检和模型 test finisher，日志记录 `formal_kernel_end=not_invoked`。

| 用例 | 通过条件 |
| --- | --- |
| 正常参考值 | 单 PE、退出码 `0`、`a0`（`R2`）为 `0`，run-state 确认 finisher 触发及模型完成，无执行错误、PC 停点或 block limit |
| 参考值改为 `a+b+1` | 诊断运行在失败分支读到 `R2=1`；另一次无停点运行超时退出 `124`，未触发 finisher、无执行错误 |
| 关闭 finisher | 正例运行退出 `1`，在 finisher MMIO 地址报未映射 |

`gfrun-evidence-<track>` 保留版本信息、补丁、ELF 和反汇编、构建日志及模型的日志、退出码和可用的 run-state JSON。若源码、工具链或模型行为不匹配，任务失败并上传已生成的诊断产物。
