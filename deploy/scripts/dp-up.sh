#!/usr/bin/env bash
# 执行环境：阿里云服务器，工作目录 /opt/dataplatform。Environment: ECS repository root.
# 调用命令：bash deploy/scripts/dp-up.sh <分组名> [分组名...]；支持 core、realtime、scheduler 与 governance。
# 前置条件：Docker Compose 可用，deploy/.env 已配置；realtime 和 scheduler 依赖 core，governance 依赖 core 与 realtime。
# 期望产出：指定分组的服务健康后退出 0。Expected: requested groups become healthy.
# 常见失败兜底：参数错误退出 2，启动或检查失败非零退出；使用 compose logs 检查具体服务。
set -euo pipefail
if (( $# == 0 )); then echo '用法：dp-up.sh <core|realtime|scheduler|governance> [分组名...]' >&2; exit 2; fi
for group in "$@"; do
  if [[ "$group" != core && "$group" != realtime && "$group" != scheduler && "$group" != governance ]]; then echo "不支持的分组：$group" >&2; exit 2; fi
done
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
if [[ ! -f deploy/.env ]]; then echo '请先按 deploy/README.md 准备 deploy/.env。' >&2; exit 1; fi
# 规范启动依赖顺序，并在单独启动 realtime 时验证 core 的深度健康状态。
# Normalize dependency order and deeply check core when realtime is requested alone.
requested_core=false
requested_realtime=false
requested_scheduler=false
requested_governance=false
for group in "$@"; do
  if [[ "$group" == core ]]; then requested_core=true; fi
  if [[ "$group" == realtime ]]; then requested_realtime=true; fi
  if [[ "$group" == scheduler ]]; then requested_scheduler=true; fi
  if [[ "$group" == governance ]]; then requested_governance=true; fi
done
if [[ ( "$requested_realtime" == true || "$requested_scheduler" == true || "$requested_governance" == true ) && "$requested_core" == false ]]; then
  if ! bash deploy/scripts/dp-health.sh core; then
    echo '启动 realtime、scheduler 或 governance 前必须通过 core 健康检查。' >&2
    exit 1
  fi
fi
if [[ "$requested_governance" == true && "$requested_realtime" == false ]]; then
  if ! bash deploy/scripts/dp-health.sh realtime; then
    echo '启动 governance 前必须通过 realtime 健康检查。' >&2
    exit 1
  fi
fi
if [[ "$requested_governance" == true && ! -f deploy/conf/datahub/user.props ]]; then
  echo '缺少 deploy/conf/datahub/user.props；请按 deploy/README.md 从 user.props.example 创建该文件后再启动治理组。' >&2
  exit 1
fi
groups=()
if [[ "$requested_core" == true ]]; then groups+=(core); fi
if [[ "$requested_realtime" == true ]]; then groups+=(realtime); fi
if [[ "$requested_scheduler" == true ]]; then groups+=(scheduler); fi
if [[ "$requested_governance" == true ]]; then groups+=(governance); fi
for group in "${groups[@]}"; do
  if [[ "$group" == realtime ]]; then
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime up -d --wait --wait-timeout 900
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime exec -T clickhouse bash -ec \
      'clickhouse-client --user dp --password "$CLICKHOUSE_PASSWORD" --query "CREATE DATABASE IF NOT EXISTS dp"'
  elif [[ "$group" == scheduler ]]; then
    scheduler_compose=(docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile scheduler)
    if ! scheduler_tables=$("${scheduler_compose[@]}" exec -T mysql bash -ec \
      'MYSQL_PWD="$SCHEDULER_DB_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -u dolphinscheduler dolphinscheduler -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()"'); then
      echo '无法查询 DolphinScheduler 元数据表数量；未启动调度服务。' >&2
      exit 1
    fi
    if [[ ! "$scheduler_tables" =~ ^[0-9]+$ ]]; then
      echo '无法查询 DolphinScheduler 元数据表数量。' >&2
      exit 1
    fi
    # 只对空库执行 schema 工具，已有元数据时跳过。Initialize only an empty schema.
    if ((scheduler_tables == 0)); then
      echo 'DolphinScheduler 元数据表尚未初始化，开始初始化。'
      if ! "${scheduler_compose[@]}" run --rm --no-deps --entrypoint /bin/bash dolphinscheduler -lc 'bash tools/bin/upgrade-schema.sh'; then
        echo 'DolphinScheduler 元数据初始化失败；保留现有表，未启动调度服务。' >&2
        exit 1
      fi
    else
      if ! scheduler_version_table_count=$("${scheduler_compose[@]}" exec -T mysql bash -ec \
        'MYSQL_PWD="$SCHEDULER_DB_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -u dolphinscheduler dolphinscheduler -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = '\''t_ds_version'\''"'); then
        echo '无法检查 DolphinScheduler 版本表 t_ds_version；未启动调度服务。' >&2
        exit 1
      fi
      if [[ ! "$scheduler_version_table_count" =~ ^[0-9]+$ ]] || ((scheduler_version_table_count == 0)); then
        echo 'DolphinScheduler 元数据表已存在，但版本表 t_ds_version 不存在；未启动调度服务。' >&2
        exit 1
      fi
      if ! scheduler_version_record_count=$("${scheduler_compose[@]}" exec -T mysql bash -ec \
        'MYSQL_PWD="$SCHEDULER_DB_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -u dolphinscheduler dolphinscheduler -N -B -e "SELECT COUNT(*) FROM t_ds_version"'); then
        echo '无法查询 DolphinScheduler 版本表 t_ds_version；未启动调度服务。' >&2
        exit 1
      fi
      if [[ ! "$scheduler_version_record_count" =~ ^[0-9]+$ ]] || ((scheduler_version_record_count == 0)); then
        echo 'DolphinScheduler 版本表 t_ds_version 没有记录；未启动调度服务。' >&2
        exit 1
      fi
      echo "DolphinScheduler 元数据表数量为 $scheduler_tables，跳过初始化。"
    fi
    "${scheduler_compose[@]}" up -d --wait --wait-timeout 900
  elif [[ "$group" == governance ]]; then
    governance_compose=(docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime --profile governance)
    "${governance_compose[@]}" up -d --wait --wait-timeout 900 opensearch
    if ! "${governance_compose[@]}" run --rm --no-deps datahub-upgrade; then
      echo 'DataHub SystemUpdate 初始化失败；未启动元数据服务、前端或动作服务。' >&2
      exit 1
    fi
    "${governance_compose[@]}" up -d --wait --wait-timeout 900 datahub-gms datahub-frontend datahub-actions
  else
    docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core up -d --wait --wait-timeout 900
  fi
  bash deploy/scripts/dp-health.sh "$group"
done
