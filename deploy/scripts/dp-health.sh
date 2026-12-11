#!/usr/bin/env bash
# 执行环境：阿里云服务器，工作目录 /opt/dataplatform。Environment: ECS repository root.
# 调用命令：bash deploy/scripts/dp-health.sh <core|realtime|scheduler|governance>；恰好一个必需分组参数。
# 前置条件：Docker Compose 可用，deploy/.env 已配置，目标分组已启动；realtime 与 scheduler 依赖 core，governance 依赖 core 与 realtime。
# 期望产出：逐项输出服务状态，全部健康时退出 0。Expected: print service health.
# 常见失败兜底：参数错误退出 2，任何服务缺失或不健康退出 1；检查对应容器的健康日志。
set -euo pipefail
if (( $# != 1 )) || [[ "$1" != core && "$1" != realtime && "$1" != scheduler && "$1" != governance ]]; then echo '用法：dp-health.sh <core|realtime|scheduler|governance>' >&2; exit 2; fi
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
if [[ ! -f deploy/.env ]]; then echo '缺少 deploy/.env。' >&2; exit 1; fi
group=$1
compose=(docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile "$group")
if [[ "$group" == realtime || "$group" == scheduler || "$group" == governance ]]; then compose+=(--profile core); fi
if [[ "$group" == governance ]]; then compose+=(--profile realtime); fi
failed=0
# 宿主机与容器都限制执行时间。Bound the CLI call and the probe inside the container.
check() {
  local service=$1 description=$2 rc
  shift 2
  if timeout -k 5s 75s "${compose[@]}" exec -T --interactive=false "$service" timeout -k 3s 60s "$@"; then
    printf '[通过] %s：%s\n' "$service" "$description"
  else
    rc=$?
    printf '[失败] %s：%s（退出码 %d，124 表示超时）\n' "$service" "$description" "$rc" >&2
    failed=1
  fi
}
if [[ "$group" == realtime ]]; then
  check kafka 'Kafka 能够列出主题' /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list
  if timeout -k 5s 75s "${compose[@]}" exec -T --interactive=false flink-jobmanager bash -ec '
    response=$(curl -fsS http://localhost:8081/taskmanagers)
    count=$(printf "%s" "$response" | grep -o "\"id\"" | wc -l)
    slots=$(printf "%s" "$response" | grep -o "\"slotsNumber\":[0-9]*" | head -n 1 | cut -d: -f2)
    free=$(printf "%s" "$response" | grep -o "\"freeSlots\":[0-9]*" | head -n 1 | cut -d: -f2)
    echo "任务管理器数量=$count 任务槽总数=$slots 空闲任务槽数量=$free"
    test "$count" -eq 1 && test "$slots" -eq 4
  '; then printf '[通过] flink-jobmanager：已注册任务管理器与任务槽检查通过\n'; else printf '[失败] flink-jobmanager：任务管理器与任务槽检查失败\n' >&2; failed=1; fi
  check clickhouse '账号 dp 可查询且数据库 dp 存在' bash -o pipefail -c 'clickhouse-client --user dp --password "$CLICKHOUSE_PASSWORD" --query "SELECT name FROM system.databases" | grep -x dp'
  check gateway 'Flink 客户端可以连接作业管理器' flink list
  exit "$failed"
fi
if [[ "$group" == scheduler ]]; then
  check gateway 'DolphinScheduler 管理页面接口可以访问' bash -ec 'curl -fsS http://dolphinscheduler:12345/dolphinscheduler/ui >/dev/null'
  check dolphinscheduler '调度节点可以列出 HDFS 根目录' hdfs dfs -ls /
  check mysql 'DolphinScheduler 元数据表已存放于 MySQL' bash -ec \
    'MYSQL_PWD="$SCHEDULER_DB_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -u dolphinscheduler dolphinscheduler -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()" | grep -Eq "^[1-9][0-9]*$"'
  exit "$failed"
fi
if [[ "$group" == governance ]]; then
  check opensearch 'OpenSearch 集群状态为 green 或 yellow' bash -o pipefail -c \
    'curl -fsS "http://localhost:9200/_cluster/health?wait_for_status=yellow&timeout=0s" | grep -Eq "\"status\"[[:space:]]*:[[:space:]]*\"(green|yellow)\""'
  check datahub-gms '元数据服务健康接口可以访问' bash -ec \
    'curl -fsS http://localhost:8080/health >/dev/null'
  check datahub-frontend 'DataHub 前端可以访问' bash -ec \
    'curl -fsS -o /dev/null http://localhost:9002/'
  check datahub-frontend '前端应用用户可以读取管理员凭据文件' bash -ec 'test -r /datahub-frontend/conf/user.props'
  check datahub-actions '动作服务主进程仍在运行' sh -ec \
    'ps -Ao args= | grep -q "[d]atahub-actions actions"'
  check kafka 'Kafka 中存在 DataHub 元数据主题' bash -o pipefail -c \
    '/opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list | grep -Fx MetadataChangeLog_Versioned_v1'
  check mysql 'MySQL 中存在 DataHub 元数据表' bash -o pipefail -c \
    'MYSQL_PWD="$DATAHUB_DB_PASSWORD" mysql --protocol=TCP -h 127.0.0.1 -u datahub datahub -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '\''datahub'\''" | grep -Eq "^[1-9][0-9]*$"'
  exit "$failed"
fi
check mysql '初始化已完成且七个数据库均可见' bash -o pipefail -c \
  'test -f /var/lib/mysql/.dp-core-init-complete && MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -N -uroot -e "SHOW DATABASES" | grep -Exc "mes|qms|erp|hive_metastore|dolphinscheduler|datahub|dp_portal" | grep -x 7'
check namenode '名称节点可列出 HDFS 根目录' hdfs dfs -ls /
check datanode 'DataNode 已注册为存活节点' bash -o pipefail -c \
  'hdfs dfsadmin -report -live | grep -E "^Hostname: datanode$"'
check resourcemanager 'YARN 有 1 个 RUNNING 节点' bash -o pipefail -c \
  'yarn node -list -states RUNNING | grep -Ex "Total Nodes:[[:space:]]*1"'
check nodemanager '系统时区为上海，当前偏移为 +0800' bash -ec \
  'test "$(readlink -f /etc/localtime)" = /usr/share/zoneinfo/Asia/Shanghai && test "$(date +%z)" = +0800'
check nodemanager 'JVM 默认时区为 Asia/Shanghai' bash -o pipefail -c \
  'jrunscript -e "print(java.util.TimeZone.getDefault().getID())" | grep -x Asia/Shanghai'
check hive-metastore 'Hive 元数据库模式验证成功' schematool -dbType mysql -validate
for service in hiveserver2 gateway; do
  check "$service" '客户端环境和配置均无元数据库凭据' bash -ec \
    'test -z "${HIVE_DB_PASSWORD+x}" && test -s "$HIVE_CONF_DIR/hive-site.xml" && ! grep -Eq "javax.jdo.option.Connection|HIVE_DB_PASSWORD" "$HIVE_CONF_DIR/hive-site.xml"'
  check "$service" '经 HiveServer2 查询数据库返回 default' bash -o pipefail -c \
    'beeline --silent=true --showHeader=false --outputformat=tsv2 -u jdbc:hive2://hiveserver2:10000 -n dp -e "show databases" | grep -x default'
done
check gateway '网关可列出 HDFS 根目录' hdfs dfs -ls /
exit "$failed"
