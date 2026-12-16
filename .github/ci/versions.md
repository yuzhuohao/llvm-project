# 门禁版本配置

主线门禁的版本配置由管理员维护在服务器 `/home/llvm-gate/config/versions.json`，需确保 `llvm-ci` 可读。`build-toolchain` 在构建前创建本轮快照，后续步骤使用该快照或从中解析出的工作流输出。

| 修改内容 | JSON 字段 |
| --- | --- |
| SuperNPUBench | `tracks.main.supernpubench.commit` 为 40 位 SHA 时固定提交；为 `null` 或省略时，每轮拉取远端 `ref` 的分支头 |
| 工具链配套仓 | `tracks.main.toolchain_build`、`tracks.main.components` |
| LLVM 固定基线 | `tracks.main["llvm-project"].commit` 为完整 SHA 时启用；省略 `llvm-project` 或设为 `null` 时保持原流程 |
| SuperScalarModel | 正式门禁从服务器本地模型仓取源码。`tracks.main.superscalar_model.commit` 为 40 位 SHA 时使用该提交；为 `null` 或省略时，使用本地仓中 `branch` 的分支头。模型仓由管理员从私有远端同步 |

`tracks.main.toolchain_build.commit: null` 表示跟随该项配置的 `branch`。未固定的组件由构建仓的 `init-src` 决定来源和分支；配置了组件固定版本时，构建脚本核对分支并检出指定 SHA。门禁不会按 PR 的源分支名选择配套仓分支。

未配置 LLVM 固定基线时，PR 构建 GitHub 的测试 merge commit。配置后，门禁在固定基线上按顺序 cherry-pick PR 事件 `base.sha..head.sha` 中的提交；遇到冲突或范围内的 merge commit 时，`build-toolchain` 失败，检查摘要列出具体提交和冲突文件（如有）。手动运行使用固定基线本身。`llvm-replay.txt` 记录基线、PR 提交列表和实际构建 SHA；Bench、gfrun 和 lit 都按实际构建 SHA 校验。

可在能读取服务器配置的检出目录中用以下命令查看解析结果；配置格式不正确时会退出并报告错误：

```sh
python3 .github/ci/resolve_versions.py track main
python3 .github/ci/resolve_versions.py pins main
python3 .github/ci/resolve_versions.py model main
```

每轮工具链产物的 `source-versions.txt` 记录实际检出的源码提交。完整版本快照仅留在服务器，供同一轮 gfrun 使用。

## 示例

```json
{
  "schema_version": 1,
  "common": {
    "superscalar_model": {
      "repository": "https://github.com/LinxISA/SuperScalarModel.git"
    },
    "with_target": "linx64v5-linux-musl",
    "clang_triple": "linx64v5-unknown-linux-musl"
  },
  "tracks": {
    "main": {
      "toolchain_build": {
        "branch": "main",
        "commit": null
      },
      "components": {},
      "superscalar_model": {
        "branch": "main",
        "commit": null
      },
      "supernpubench": {
        "ref": "main",
        "commit": null
      }
    }
  }
}
```
