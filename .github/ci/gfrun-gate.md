# gfrun TADD 数值冒烟

`pr-gate` 中的 `gfrun-gate` 适用于 `dev-llvm15_56`（`main`）和 `0.59`。在 GitHub 仓库的 Actions Variables 中设置 `ENABLE_GFRUN=true` 即可启用，试运行期间不将它设为 required status check。默认在 Ubuntu 24.04 Runner 上运行，也可沿用 `RUNNER_LIGHT` 配置。

该任务下载同一 workflow run 的 `linx-toolchain-<track>`，校验工具链包 SHA-256 及 LLVM、TCB 源码 SHA，再用当前构建线固定的 SuperNPUBench 源码，以 `res_check=on` 编译 `tadd_fp32_16x16`。测试专用 `_end` 不修改各线原有的 `_start` 前缀。

`0.59` 的工具链构建和缓存预热使用 [`toolchain-pins-0.59.txt`](toolchain-pins-0.59.txt) 中的配套仓版本；LLVM 使用本轮被测提交。PR 头分支的同名配套分支不会覆盖这些锁定版本。

模型从 `LinxISA/SuperScalarModel` 拉取 `b59d572db5cd94163a61f91db758d53c882a39ca`，应用同目录的 `gfrun-model-finisher.patch` 后现场构建；如需使用 Runner 可访问的 Git 镜像，设置 `GFRUN_MODEL_REPO`，提交 SHA 仍固定。补丁仅允许显式启用 test finisher 时的单次 32 位 MMIO store 到达 finisher 处理函数。该测试验证数值自检和模型 test finisher，日志记录 `formal_kernel_end=not_invoked`。

| 用例 | 通过条件 |
| --- | --- |
| 正常参考值 | 单 PE、退出码 `0`、`a0`（`R2`）为 `0`，run-state 确认 finisher 触发及模型完成，无执行错误、PC 停点或 block limit |
| 参考值改为 `a+b+1` | 诊断运行在失败分支读到 `R2=1`；另一次无停点运行超时退出 `124`，未触发 finisher、无执行错误 |
| 关闭 finisher | 正例运行退出 `1`，在 finisher MMIO 地址报未映射 |

`gfrun-evidence-<track>` 保留版本信息、补丁、ELF 和反汇编、构建日志及模型的日志、退出码和可用的 run-state JSON。若源码、工具链或模型行为不匹配，任务失败并上传已生成的诊断产物。
