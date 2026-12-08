#!/usr/bin/env bash
# 执行环境：阿里云 ECS，工作目录 /opt/dataplatform；Kafka 和 Flink 命令经 gateway 或 kafka 容器执行。
# 调用命令：bash deploy/scripts/smoke-realtime.sh，无参数。
# 前置条件：core 与 realtime 分组健康；deploy/artifacts 中存在 dp-warehouse-realtime 作业包；CLICKHOUSE_PASSWORD 已配置。
# 期望产出：重建固定测试主题和表，写入并查询 1、2、3，记录本作业的 COMPLETED 检查点及 HDFS 路径后取消作业，退出 0。
# 常见失败兜底：任何失败非零退出并立即取消已提交作业；作业失败时输出 REST 异常根因。60 秒无合格检查点时先输出检查点统计与完整 JobManager 日志，再清理作业。
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

compose=(docker compose --env-file deploy/.env -f deploy/docker-compose.yml)
gateway=("${compose[@]}" exec -T gateway)
kafka=("${compose[@]}" exec -T kafka)
clickhouse=("${compose[@]}" exec -T clickhouse)
job_id=
job_cancelled=false

rest() {
  "${gateway[@]}" curl -fsS "http://flink-jobmanager:8081$1"
}

get_running_smoke_jobs() {
  rest /jobs/overview | python3 -c 'import json,sys
for job in json.load(sys.stdin).get("jobs", []):
    if job.get("name") == "dp-smoke-realtime" and job.get("state") in ("CREATED", "SCHEDULED", "INITIALIZING", "RUNNING", "RESTARTING", "CANCELLING"):
        print(job["jid"])'
}

wait_completed_checkpoint() {
  local elapsed stats result checkpoint_id checkpoint_path state
  for ((elapsed = 0; elapsed < 60; elapsed += 2)); do
    state=$(rest "/jobs/${job_id}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state", ""))')
    if [[ "$state" == FAILED ]]; then
      echo "冒烟测试作业进入终态：$state" >&2
      print_job_root_cause
      return 1
    fi
    if [[ "$state" == CANCELED || "$state" == FINISHED ]]; then
      echo "冒烟测试作业进入终态：$state" >&2
      return 1
    fi
    stats=$(rest "/jobs/${job_id}/checkpoints" 2>/dev/null) || stats=
    result=$(python3 -c 'import json,sys
try:
    data=json.load(sys.stdin)
    latest=data.get("latest", {}).get("completed") or {}
    if int(data.get("counts", {}).get("completed", 0)) > 0 and latest.get("id") is not None and latest.get("external_path"):
        print(str(latest["id"]) + "\t" + latest["external_path"])
except Exception:
    pass' <<<"$stats")
    if [[ -n "$result" ]]; then
      IFS=$'\t' read -r checkpoint_id checkpoint_path <<<"$result"
      if "${gateway[@]}" hdfs dfs -test -e "$checkpoint_path"; then
        echo "作业编号: $job_id"
        echo "已完成检查点编号: $checkpoint_id"
        echo "HDFS 路径: $checkpoint_path"
        echo "检查点路径存在: 是"
        return 0
      fi
    fi
    sleep 2
  done
  echo "作业编号: $job_id"
  echo '60 秒内没有找到路径存在的 COMPLETED 检查点。'
  echo 'Flink REST 检查点统计原始响应：'
  printf '%s\n' "$stats"
  echo 'JobManager 完整日志：'
  "${compose[@]}" --profile core --profile realtime logs flink-jobmanager
  return 1
}

print_job_root_cause() {
  local exceptions
  echo 'Flink REST 异常接口的根因：' >&2
  exceptions=$(rest "/jobs/${job_id}/exceptions" 2>&1) || {
    printf '%s\n' "$exceptions" >&2
    return 1
  }
  printf '%s\n' "$exceptions" | python3 -c 'import json,sys
raw=sys.stdin.read()
try:
    data=json.loads(raw)
    root=data.get("root-exception") or data.get("rootException")
    if not root:
        errors=data.get("all-exceptions", data.get("allExceptions", []))
        root=errors[0].get("exception") if errors else None
    print(root or json.dumps(data, ensure_ascii=False))
except Exception:
    print(raw)'
}

cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$job_id" && "$job_cancelled" == false ]]; then
    if [[ "$status" -ne 0 ]]; then
      echo '失败清理：立即取消本次冒烟测试作业。' >&2
    fi
    "${gateway[@]}" flink cancel "$job_id" || true
    job_cancelled=true
  fi
  exit "$status"
}
trap cleanup EXIT

for previous_job in $(get_running_smoke_jobs); do
  echo "取消上一次仍在运行的冒烟测试作业：$previous_job"
  "${gateway[@]}" flink cancel "$previous_job"
done

topic_exists() {
  "${kafka[@]}" /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list | grep -Fx dp_smoke_rt >/dev/null
}

if topic_exists; then
  "${kafka[@]}" /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --delete --topic dp_smoke_rt
  deleted=false
  for ((attempt = 0; attempt < 30; attempt++)); do
    if ! topic_exists; then deleted=true; break; fi
    sleep 1
  done
  if [[ "$deleted" != true ]]; then
    echo 'Kafka 主题 dp_smoke_rt 删除后 30 秒仍可见，停止测试。' >&2
    exit 1
  fi
fi
"${kafka[@]}" /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --create --topic dp_smoke_rt --partitions 1 --replication-factor 1

"${clickhouse[@]}" bash -ec 'clickhouse-client --user dp --password "$CLICKHOUSE_PASSWORD" --multiquery' <<'SQL'
DROP TABLE IF EXISTS dp.smoke_rt SYNC;
CREATE TABLE dp.smoke_rt (id Int32) ENGINE = MergeTree ORDER BY id;
SQL

query_smoke_rows() {
  "${clickhouse[@]}" bash -ec 'clickhouse-client --user dp --password "$CLICKHOUSE_PASSWORD"' <<'SQL'
SELECT id FROM dp.smoke_rt ORDER BY id;
SQL
}

jar=$(find deploy/artifacts -maxdepth 1 -type f -name 'dp-warehouse-realtime-*.jar' ! -name 'original-*.jar' -print -quit)
if [[ -z "$jar" ]]; then
  echo '未找到 dp-warehouse-realtime 作业包，请先运行 dp-build.sh。' >&2
  exit 1
fi
submission_log=$(mktemp)
if ! "${gateway[@]}" flink run -d -c com.leejean.dp.realtime.smoke.RealtimeSmokeJob "/opt/dp-artifacts/$(basename "$jar")" \
  --bootstrap-server kafka:9092 --topic dp_smoke_rt \
  --jdbc-url jdbc:ch:http://clickhouse:8123/dp --table dp.smoke_rt >"$submission_log" 2>&1; then
  cat "$submission_log"
  job_id=$(grep -Eo 'JobID[[:space:]]+[0-9a-fA-F]+' "$submission_log" | tail -1 | awk '{print $2}')
  if [[ -z "$job_id" ]]; then
    job_id=$(get_running_smoke_jobs | tail -1)
  fi
  exit 1
fi
cat "$submission_log"
job_id=$(grep -Eo 'JobID[[:space:]]+[0-9a-fA-F]+' "$submission_log" | tail -1 | awk '{print $2}')
if [[ -z "$job_id" ]]; then
  job_id=$(get_running_smoke_jobs | tail -1)
fi
if [[ -z "$job_id" ]]; then
  echo '无法从 Flink 提交结果或 REST 接口取得作业编号。' >&2
  exit 1
fi
echo "作业编号: $job_id"

running=false
for ((attempt = 0; attempt < 30; attempt++)); do
  state=$(rest "/jobs/${job_id}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state", ""))')
  if [[ "$state" == RUNNING ]]; then running=true; break; fi
  if [[ "$state" == FAILED ]]; then
    echo "冒烟测试作业进入终态：$state" >&2
    print_job_root_cause
    exit 1
  fi
  if [[ "$state" == CANCELED || "$state" == FINISHED ]]; then
    echo "冒烟测试作业进入终态：$state" >&2
    exit 1
  fi
  sleep 1
done
if [[ "$running" != true ]]; then
  echo '30 秒内作业未进入 RUNNING 状态。' >&2
  exit 1
fi

write_started=$SECONDS
printf '1\n2\n3\n' | "${kafka[@]}" /opt/kafka/bin/kafka-console-producer.sh \
  --bootstrap-server kafka:9092 --topic dp_smoke_rt
rows=
for ((attempt = 0; attempt < 60; attempt++)); do
  state=$(rest "/jobs/${job_id}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state", ""))')
  if [[ "$state" == FAILED ]]; then
    echo "冒烟测试作业进入终态：$state" >&2
    print_job_root_cause
    exit 1
  fi
  if [[ "$state" == CANCELED || "$state" == FINISHED ]]; then
    echo "冒烟测试作业进入终态：$state" >&2
    exit 1
  fi
  rows=$(query_smoke_rows 2>/dev/null) || rows=
  if [[ "$rows" == $'1\n2\n3' ]]; then break; fi
  sleep 1
done
if [[ "$rows" != $'1\n2\n3' ]]; then
  echo '60 秒内未查询到恰好为 1、2、3 的三行。' >&2
  printf '%s\n' "$rows"
  echo 'Flink REST 检查点统计原始响应：' >&2
  rest "/jobs/${job_id}/checkpoints" >&2 || true
  echo 'JobManager 完整日志：' >&2
  "${compose[@]}" --profile core --profile realtime logs flink-jobmanager >&2 || true
  exit 1
fi
echo 'ClickHouse 查询结果：'
printf '%s\n' "$rows"
echo "Kafka 写入至 ClickHouse 可查询耗时: $((SECONDS - write_started)) 秒"

wait_completed_checkpoint
"${gateway[@]}" flink cancel "$job_id"
job_cancelled=true
echo '实时冒烟测试通过。'
