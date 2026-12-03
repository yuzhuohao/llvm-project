#!/usr/bin/env bash
# 释放 GitHub 官方 Runner 磁盘（目标可用 ~28-32GB，门禁计划 §三 风险1）。
# 安全守卫：仅 RUNNER_ENVIRONMENT == 'github-hosted' 时执行；
# 自有服务器（self-hosted）自动跳过，避免误删宿主机文件（计划 §六.3）。
set -euo pipefail

if [ "${RUNNER_ENVIRONMENT:-local}" != "github-hosted" ]; then
  echo "[free-disk] 非 github-hosted Runner（RUNNER_ENVIRONMENT=${RUNNER_ENVIRONMENT:-local}），跳过清理"
  exit 0
fi

echo "[free-disk] 清理前："
df -h /
sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/share/boost || true
echo "[free-disk] 清理后："
df -h /
