GitHub Actions workflows are stored in this directory.

### 自有服务器编译门禁试运行

在 `yuzhuohao/llvm-project` 的默认分支 `dev-llvm15_56` 合入
`self-hosted-compile-pilot.yml` 后，从 **Actions → Self-hosted compile pilot → Run workflow**
选择 `main` 或 `0.59`。`main` 验证触发时的 `dev-llvm15_56` 提交，`0.59` 验证检出时的分支头；
预检用原有格式检查脚本比较被测提交与其第一父提交。`run_lit` 控制非阻塞的 lit 检查。

任务由带 `llvm-gate` 标签的 Linux x64 Runner 以 `llvm-ci` 身份运行。
服务器预装编译依赖和 `clang-format-14`，并由管理员维护
`/home/llvm-gate/config/git-main.conf` 和 `git-0.59.conf` 中的 Git 镜像配置。
版本和 Bench 校验仍读取被测提交的 `.github/ci/versions.json`，本地镜像需同步这些版本。
工作流链接中的运行摘要记录被测 SHA、失败阶段和 lit 状态；详细日志、工具链包与 ELF
保留在 `/home/llvm-gate/ci/artifacts/` 下本轮独立的目录中。构建树与本轮 ccache
保留在 `/home/llvm-gate/ci/builds/`，试运行期间由管理员按磁盘使用情况清理。

试运行结果只覆盖预检、工具链构建和 Bench 编译；不作为现有 PR 门禁的 required check，
也不运行私有模型和 ASL。`cache-warm.yml` 的调度不依赖这个试运行入口。
仅对受信任的分支提交使用此 Runner：手动触发与工作流中的分支条件只约束此工作流，
不能限制同一公开仓库的其他工作流使用已注册的 Runner。

### 仓内 PR 自动门禁

`pr-gate.yml` 对 `yuzhuohao/llvm-project` 中目标为 `dev-llvm15_56` 的仓内 PR 使用 GitHub 托管机运行预检，
其余满足原有运行条件的任务只匹配 `self-hosted`, `linux`, `x64`, `llvm-gate`。
Runner 不可用时任务排队，不回退到托管机。Fork PR 和 `pr-gate` 的手动运行使用托管机。
`0.59` 不在本次迁移范围内，保留原有门禁。

管理员需预装构建和 gfrun 依赖，并确认 `llvm-ci` 能读取版本锁中指定的上游仓库和
GitHub Actions 产物。PR 构建和 lit 各用独立临时目录，不使用试运行的固定快照。
启用 ASL 时，Runner 还需要能运行现有 CI 镜像的 Docker 环境；不要为此给 Runner 账号
开放主机 root Docker socket。Runner 标签和仓内 PR 判定只负责调度，公开仓库还应在
独立执行环境中运行自有 Runner，隔离主机凭据及私有模型。
