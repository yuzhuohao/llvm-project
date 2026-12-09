# 门禁版本配置

在 [`versions.json`](versions.json) 中修改版本。`main`（`dev-llvm15_56`）和 `0.59` 使用相同的配置文件，变更后应同步到两条线。

| 修改内容 | JSON 字段 |
| --- | --- |
| SuperNPUBench | `tracks.<track>.supernpubench`：同时更新 ref 和 commit |
| 工具链配套仓 | `tracks.<track>.toolchain_build`、`tracks.<track>.components` |
| SuperScalarModel | `tracks.main.superscalar_model.commit`（main 标准候选）；`common.superscalar_model`（仓库地址与旧实验路径的版本） |
| ASL 模型、规范和解释器 | `common.asl`：与 ASL 模型的锁文件及 bootstrap 版本一起更新 |
| 镜像名称、标签、基础镜像及 OCaml 依赖 | `common.ci_environment` |

`main` 的构建仓 `commit: null` 表示跟随 `main` 分支；musl 单独固定到配置的兼容提交。其余组件由 `init-src` 获取（TileOP API 取 `linx` 分支），不使用 PR 同名分支。待核实的版本见 [gfrun-gate.md](gfrun-gate.md)。`0.59` 的构建仓、musl、jemalloc、Linux 使用固定提交；TileOP API 的 `commit: null` 表示跟随配置的 `0.59` 分支。`pins` 以 `-` 表示该组件跟随分支。构建产物记录每轮实际 SHA；需要复现时可为 `0.59` 的 TileOP API 填回该 SHA。LLVM 使用本轮被测提交。

`ci-image` 读取同一份配置生成 Docker 构建参数。共享镜像由 `dev-llvm15_56` 发布；发布成功后，ASL 门禁按配置的标签拉取。仓库变量 `CI_IMAGE` 可覆盖拉取地址。GitHub Actions 的 `uses:` 与 Runner 标签仍在工作流中配置。

可在仓库根目录用以下命令查看解析结果；配置格式不正确时会退出并报告错误：

```sh
python3 .github/ci/resolve_versions.py track main
python3 .github/ci/resolve_versions.py pins 0.59
python3 .github/ci/resolve_versions.py image
```

每轮工具链产物保留 `versions.json` 和 `source-versions.txt`，分别记录配置与最终检出的源码提交。
