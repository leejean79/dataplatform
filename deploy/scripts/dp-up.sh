#!/usr/bin/env bash
# 执行环境：阿里云服务器，工作目录 /opt/dataplatform。Environment: ECS repository root.
# 调用命令：bash deploy/scripts/dp-up.sh <分组名> [分组名...]；支持 core 与 realtime。
# 前置条件：Docker Compose 可用，deploy/.env 已配置；realtime 依赖 core。
# 期望产出：指定分组的服务健康后退出 0。Expected: requested groups become healthy.
# 常见失败兜底：参数错误退出 2，启动或检查失败非零退出；使用 compose logs 检查具体服务。
set -euo pipefail
if (( $# == 0 )); then echo '用法：dp-up.sh <core|realtime> [分组名...]' >&2; exit 2; fi
for group in "$@"; do
  if [[ "$group" != core && "$group" != realtime ]]; then echo "不支持的分组：$group" >&2; exit 2; fi
done
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
if [[ ! -f deploy/.env ]]; then echo '请先按 deploy/README.md 准备 deploy/.env。' >&2; exit 1; fi
# 等待真实健康检查，不以容器正在运行为成功。Wait for health, not merely process state.
if [[ " $* " == *" realtime "* ]]; then
  docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core ps --status running --services | grep -qx gateway || {
    echo '启动 realtime 前必须先启动 core。' >&2; exit 1;
  }
fi
for group in "$@"; do
  if [[ "$group" == realtime ]]; then
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime up -d --wait --wait-timeout 900
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime exec -T clickhouse bash -ec \
      'clickhouse-client --user dp --password "$CLICKHOUSE_PASSWORD" --query "CREATE DATABASE IF NOT EXISTS dp"'
  else
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core up -d --wait --wait-timeout 900
  fi
  bash deploy/scripts/dp-health.sh "$group"
done
