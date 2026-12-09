#!/usr/bin/env bash
# 执行环境：阿里云 ECS 的 /opt/dataplatform；由一次性 JDK 8 Maven 容器执行编译。
# 调用命令：bash deploy/scripts/dp-build.sh <Maven 模块目录>，例如 dp-warehouse-realtime。
# 前置条件：Docker Compose 可用，deploy/.env 含 MAVEN_IMAGE；deploy/conf/maven/settings.xml 可访问阿里云 Maven 公共仓库。
# 期望产出：模块通过 mvn -B package，作业 JAR 复制到 deploy/artifacts/；dp_m2 命名卷保留 Maven 缓存。
# 常见失败兜底：参数无效或构建/复制失败时非零退出；保留容器输出并检查镜像、Maven 日志及网络。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

if (( $# != 1 )) || [[ ! -f "$1/pom.xml" ]]; then
  echo '用法：bash deploy/scripts/dp-build.sh <Maven 模块目录>' >&2
  exit 2
fi
module=$1
if [[ ! -f deploy/.env ]]; then
  echo '请先按 deploy/README.md 配置 deploy/.env。' >&2
  exit 1
fi

docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile build run --rm --no-deps \
  maven-build -B -s /workspace/deploy/conf/maven/settings.xml -f /workspace/pom.xml \
  -pl "$module" -am package

mapfile -t jars < <(find "$module/target" -maxdepth 1 -type f -name '*.jar' \
  ! -name 'original-*.jar' ! -name '*-sources.jar' ! -name '*-tests.jar' ! -name '*-javadoc.jar' -print)
if (( ${#jars[@]} != 1 )); then
  echo "预期在 $module/target 中找到一个作业 JAR，实际找到 ${#jars[@]} 个。" >&2
  exit 1
fi
mkdir -p deploy/artifacts
cp "${jars[0]}" deploy/artifacts/
echo "作业包已生成：deploy/artifacts/$(basename "${jars[0]}")"
