# 核心组、Spark 接入与实时组环境（M0-01、M0-02、M0-03）

本目录实现 MySQL、NameNode、DataNode、ResourceManager、NodeManager、Hive Metastore、HiveServer2 和作业提交网关共八个服务。网关提供 Hadoop、Hive 和 Spark 3.5.7（Scala 2.12）客户端。正式设计见 `docs/01-环境与部署设计.md`。

实时组包含 Kafka、Flink 独立集群与 ClickHouse。M0-03 只部署环境；实时作业构建和冒烟测试属于 M0-03B。

## 1. 准备服务器

以下操作由项目负责人在阿里云 Ubuntu 22.04、x86、8 核、32 GB 内存、200 GB 云盘的服务器执行。服务器安全组只开放 SSH，容器端口均绑定到服务器的 `127.0.0.1`。

安装命令在服务器任意目录执行，需要 sudo 权限和外网连接，预期安装 Docker Engine 与 Compose 插件。失败时检查软件源、网络及是否存在冲突的旧版 Docker 软件包；命令以非零状态退出时不要继续部署。

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl git
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu jammy stable' | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
sudo docker version
sudo docker compose version
```

后续命令要求当前账号已经具有 Docker 权限。可由管理员配置 docker 用户组后重新登录，或者以具备 Docker 权限的管理员账号操作。Compose 需要支持 `up --wait`，推荐使用当前 Docker 官方软件源提供的版本。

## 2. 克隆仓库与配置变量

在服务器任意目录执行以下命令，需要 GitHub 读取权限及 `/opt` 写入权限，预期检出已合并的 main 分支。克隆失败时检查仓库权限与网络；已经存在仓库时在原仓库检出对应分支，不要覆盖已有目录。

```bash
sudo git clone --branch main https://github.com/leejean79/dataplatform.git /opt/dataplatform
sudo chown -R "$(id -u):$(id -g)" /opt/dataplatform
cd /opt/dataplatform
git rev-parse HEAD
```

合并前验收时，先从待审 PR 取得编号与完整提交 SHA，在准备环境文件之前执行以下命令。命令会检出该 PR 的提交。若 SHA 校验失败，请停止验收并核对审查版本。合并后的长期部署第 7 项逐一核对五个端口均存在且只监听回环地址。第 8 项在最后一次显式深度检查结束、服务稳定后单独采样。在同一验收记录中注明深度检查结束时间、采样时间、两者间隔以及当时的负载，再附上八个容器的完整输出。

```bash
date --iso-8601=seconds
docker stats --no-stream
```

直接使用上面的 main 分支。

```bash
PR_NUMBER=输入待审编号
EXPECTED_SHA=输入待审提交的完整SHA
git fetch origin "refs/pull/${PR_NUMBER}/head" &&
  test "$(git rev-parse FETCH_HEAD)" = "$EXPECTED_SHA" &&
  git switch --detach "$EXPECTED_SHA"
```

在验收记录中附上实际提交 SHA，再准备环境文件。

```bash
git rev-parse HEAD
cp -n deploy/.env.example deploy/.env
chmod 600 deploy/.env
```

编辑 `deploy/.env`，替换全部示例密码。模板中的密码仅用于示例，文件已被 Git 忽略。含 `$`、`#` 或空格的值应按 Compose 的环境文件语法使用单引号，值中的单引号使用 `\'` 转义。不要使用 `source deploy/.env`，因为它不是 Shell 脚本。

镜像选择为 Temurin `8u512-b09-jdk-jammy`、MySQL `8.0.46`、Hadoop `3.3.6`、Hive `3.1.3` 和 MySQL Connector/J `8.0.33`。自建镜像名称、基础镜像和发行包下载地址均可在 `.env` 中替换。MySQL 8.0.46 是官方 8.0 发布说明列出的最终版本，仍遵守本项目的 8.0 基线，不在本任务内调整版本线。

版本依据：[Temurin 官方镜像清单](https://github.com/docker-library/official-images/blob/master/library/eclipse-temurin)、[MySQL 8.0 发布说明](https://dev.mysql.com/doc/relnotes/mysql/8.0/en/)。标签能否从服务器拉取仍需实际验证。

## 3. 构建镜像

以下命令均在服务器 `/opt/dataplatform` 执行，前提是 `.env` 已配置、Docker 可用且可下载镜像和安装包。预期生成三个自建镜像并拉取 MySQL。失败时检查构建日志与下载地址，替换为可访问的镜像源后重新构建；不要把安装包提交到仓库。

```bash
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core config --quiet
docker compose --env-file deploy/.env -f deploy/docker-compose.yml build namenode
docker compose --env-file deploy/.env -f deploy/docker-compose.yml build hive-metastore
docker compose --env-file deploy/.env -f deploy/docker-compose.yml build gateway
docker compose --env-file deploy/.env -f deploy/docker-compose.yml pull mysql
```

必须依次构建：Hive 基于第一步构建的 Hadoop 镜像，网关基于第二步构建的 Hive 镜像。Gateway 构建时检查 Spark SQL 的版本与 Scala 二进制版本。

Hadoop 和 Hive 的默认发行包地址是 Apache 官方归档站，MySQL 驱动来自 Maven 中央仓库。在受限网络下，应在 `.env` 中设置已同步的阿里云镜像地址及可访问的下载地址。此时构建仍需能访问基础镜像的软件源；本任务未实测阿里云网络。

## 4. 启动、健康检查与停止

以下命令均在服务器 `/opt/dataplatform` 执行，前提是上一步的镜像已经构建成功。预期八个服务通过检查，停止再启动后仍能使用原数据。参数错误退出码为 2，服务失败为非零退出码；排查方式见第 6 节。

```bash
bash deploy/scripts/dp-up.sh core
bash deploy/scripts/dp-health.sh core
bash deploy/scripts/dp-down.sh core
bash deploy/scripts/dp-up.sh core
bash deploy/scripts/dp-health.sh core
```

`dp-up.sh` 和 `dp-down.sh` 接收一个或多个分组参数，目前只接受 `core`；`dp-health.sh` 恰好接收一个 `core` 参数。启动最多等待 900 秒，按服务依赖顺序等待健康检查，不会自动构建镜像。停止脚本只停止八个服务，不删除容器、网络或命名卷。

Compose 每 20 秒使用 SQL、HTTP 或 TCP 探测就绪状态，MySQL 须同时满足七个库可见且数据卷中存在初始化完成标记。只有建库、创建账号和全部授权均成功后脚本才写入该标记，DataNode 需在 NameNode 注册。启动脚本在所有服务就绪后调用一次深度检查。也可以手动运行 `dp-health.sh core` 查看 HDFS、YARN、Hive 查询、凭据隔离和 NodeManager 系统与 JVM 时区的实际检查结果。每项容器命令限时 60 秒，失败后脚本继续检查并汇总退出状态。

M0-01 在服务器记录 NodeManager 时区检查输出、CPU、实际内存占用及容器是否发生 OOM。M0-02 再验证 YARN cluster 模式的 driver、executor 和 Spark SQL 会话时区，并用北京时间 00:30 的固定时间点核对分区日期。日期偏移属于待验证风险。

首次启动仅在空的 NameNode 卷中格式化 HDFS；非空且缺少 VERSION 的卷会拒绝启动。Hive 仅在元数据库中没有任何表时初始化模式，已有模式必须通过检查与验证，数据库连接失败不会触发初始化。初始化只创建基础设施元数据，不创建业务表。

## 5. 验收与访问

任务卡 `docs/tasks/M0-01-核心组环境.md` 中的八项验收全部在阿里云服务器 `/opt/dataplatform` 执行。本段命令需要八个服务已启动，预期能列出 HDFS、看到一个 RUNNING 节点、看到 `default` 数据库并输出容器资源信息；失败时返回非零状态或缺少预期结果，应按第 6 节排查。

```bash
docker compose -f deploy/docker-compose.yml exec gateway hdfs dfs -ls /
docker compose -f deploy/docker-compose.yml exec gateway yarn node -list
docker compose -f deploy/docker-compose.yml exec gateway beeline -u jdbc:hive2://hiveserver2:10000 -e 'show databases'
ss -ltnp | grep -E ':(3306|9870|8088|10000|10002)[[:space:]]'
```

直接使用 `-f deploy/docker-compose.yml` 时，Compose 会从编排文件目录读取 `deploy/.env`；脚本显式使用 `--env-file`。验收还必须包含停止再启动检查。端口监听地址只能为 `127.0.0.1`，不能出现 `0.0.0.0`。全部核心服务的内存上限合计为 12.5 GiB，实际占用须以服务器的 `docker stats` 为准。

在本地电脑任意目录执行以下命令，替换账号与地址，需要 SSH 权限、本地端口空闲且服务器服务健康，预期保持隧道连接；失败时检查 SSH 权限或更换冒号左侧的本地端口。

```bash
ssh -N -L 9870:127.0.0.1:9870 -L 8088:127.0.0.1:8088 -L 10002:127.0.0.1:10002 <用户名>@<服务器地址>
```

随后在浏览器访问 `http://127.0.0.1:9870`、`http://127.0.0.1:8088` 和 `http://127.0.0.1:10002`。

## 6. 排查与数据保留

在服务器 `/opt/dataplatform` 执行下列命令，需要 Docker 权限及现有容器，预期输出服务状态、最近日志与探测记录。失败时检查 Docker daemon、仓库目录和环境变量文件。

```bash
docker compose -f deploy/docker-compose.yml --profile core ps -a
docker compose -f deploy/docker-compose.yml logs --tail=100 hive-metastore hiveserver2
docker compose -f deploy/docker-compose.yml logs --tail=100 mysql namenode nodemanager
docker inspect --format '{{json .State.Health}}' "$(docker compose -f deploy/docker-compose.yml ps -q hive-metastore)"
```

- 镜像拉取失败时检查 `.env` 中的完整标签和镜像仓库地址；下载失败时检查对应 URL。
- Hive 依赖冲突目前只按设计替换 Guava。出现其他冲突时保留完整日志并反馈架构师，不自行调整版本基线。
- MySQL 首次初始化失败时，官方入口可能已留下部分数据。修改密码或初始化脚本后不会自动修复已有卷，应先备份并由负责人判断恢复方式。
- 修改 `.env` 的密码不会修改已有数据库账号密码，必须先在数据库中同步变更，再重建相关容器。
- HDFS 使用 `dp_namenode` 与 `dp_datanode`，MySQL 使用 `dp_mysql`，YARN 使用 `dp_yarn_local` 与 `dp_yarn_logs`。必须成套保留 HDFS 的两个卷，不能只重建其中一个。

本任务不提供删除数据卷的脚本。阿里云验收、Hive 兼容性、重启幂等性和实际内存占用在执行前均不能视为已通过。

旧版本初始化的 MySQL 卷没有完成标记，升级后会显示不健康。合并前验收请使用新环境。保留旧数据时，应先核验七个库、六个账号及初始化脚本列出的每项授权，再由负责人补记完成状态。

## 7. 在阿里云验证 Spark 离线链路

在服务器 `/opt/dataplatform` 执行。前提是 M0-01 核心组健康，当前检出待验收的 M0-02 提交。已有部署请把模板中的 `SPARK_VERSION`、`SPARK_DOWNLOAD_URL` 加入现有 `deploy/.env`，并更新 `GATEWAY_IMAGE` 标签，保留已有密码和镜像源。首次构建需要能够下载对应的 Hadoop 3 版 Spark 发行包。

```bash
git rev-parse HEAD
docker compose --env-file deploy/.env -f deploy/docker-compose.yml build gateway
docker compose --env-file deploy/.env -f deploy/docker-compose.yml up -d --no-deps --wait gateway
docker compose -f deploy/docker-compose.yml exec gateway spark-submit --version
docker compose -f deploy/docker-compose.yml exec gateway yarn application -list -appStates ALL
bash deploy/scripts/smoke-offline.sh && bash deploy/scripts/smoke-offline.sh
docker compose -f deploy/docker-compose.yml exec gateway yarn application -list -appStates FINISHED
docker compose -f deploy/docker-compose.yml exec gateway /opt/hive/bin/beeline --silent=true --showHeader=false --outputformat=tsv2 -n dp -u jdbc:hive2://hiveserver2:10000 -e "SELECT id FROM dp_smoke.t_offline"
docker compose -f deploy/docker-compose.yml exec gateway yarn application -list -appStates ALL
```

脚本只重建专用测试表 `dp_smoke.t_offline`，请串行执行。SQL 文件打包在 Gateway 的 Scala 提交入口中，由远程 driver 执行。Gateway 随作业分发镜像内的 Hive 客户端依赖，YARN 将其解压至应用工作目录，driver 通过 Metastore 服务名访问元数据。

每次验收应记录独立的 Application ID、最终状态、耗时、driver 与参与探测的 executor JVM 的实际时区、Spark SQL 会话时区、HiveServer2 查询行数与唯一分区。两次都应返回 0、状态 SUCCEEDED、行数 3，分区为 `dt=2026-11-25`（输入为北京时间当日 00:30，即 UTC 前一日 16:30）。

脚本在客户端统计 HiveServer2 返回的数据行。请对比两份完整应用清单，确认只新增了本轮两个 Spark 应用，并记录其编号。

驱动程序申请 512 MB，两个执行器各申请 1 GB 内存和 1 核。计入开销并取整后，三个容器分别占用 1024、1536、1536 MB，合计 4096 MB。脚本输出实际参与时区探测的执行器数量和编号。如果只观测到一个，请保留脚本退出码，并附上该应用的容器清单供审查。若提交失败，脚本保留 spark-submit 完整输出，并在取得应用 ID 后导出 YARN 日志。如果仍无法访问 Hive 3.1.3 Metastore，请在合并请求中附完整错误与应用日志，由架构师评审版本或配置变更。

## 远程运维通道

项目负责人在本机 macOS 安装阿里云命令行工具 `aliyun`，确保 Python 3 和 OpenSSH 可用，并为查询账号授予 ECS 的 DescribeInstances 只读权限。

负责人手动准备仅自己可读写（权限为 600）的 `~/.dataplatform-aliyun.conf`。该文件使用 Shell 变量赋值语法，示例如下。

```bash
ALIYUN_ACCESS_KEY_ID='<访问密钥标识>'
ALIYUN_ACCESS_KEY_SECRET='<访问密钥秘密>'
ALIYUN_REGION='<地域>'
ECS_INSTANCE_ID='<实例编号>'
```

负责人还需在 `~/.ssh/config` 中准备独立的主机段，并预先确认服务器的 SSH 主机指纹。

```sshconfig
Host dp-ecs
    HostName <公网地址>
    User <登录用户>
    IdentityFile <本机私钥路径>
    IdentitiesOnly yes
```

在本地仓库根目录执行 `bash deploy/scripts/refresh-ecs-ip.sh --dry-run`，确认实例运行状态和当前公网地址后，再执行 `bash deploy/scripts/refresh-ecs-ip.sh`。后者同步已有主机段的 HostName 并执行 `ssh dp-ecs hostname`。查询、配置校验或连接失败时脚本返回非零；请保留 SSH 错误并停止后续远程操作。提交验收输出前将公网地址替换为 `<公网地址>`。

查询失败时，脚本会在提示后保留最多三行经过筛选的 CLI 错误。若提示地域为空，请核对地域参数并确认调用未指定 `--mode AK`；若错误码表明访问被拒绝，请核对账号的 `ecs:DescribeInstances` 权限。提交排查记录时仅附脱敏后的错误行。

## 实时组环境

在服务器 `/opt/dataplatform` 执行以下命令。负责人须先将 `.env.example` 中的 `KAFKA_IMAGE`、`FLINK_IMAGE`、`FLINK_BASE_IMAGE`、`FLINK_VERSION`、`FLINK_DOWNLOAD_URL`、`CLICKHOUSE_IMAGE` 和 `CLICKHOUSE_PASSWORD` 加入 `deploy/.env`，并把 `GATEWAY_IMAGE` 更新为 `dp-gateway:spark3.5.7-flink1.20.3`；密码必须替换示例值。核心组必须已经启动并健康，Hadoop 基础镜像必须已经构建。正常执行后四个实时服务均通过健康检查。失败时查看对应容器日志，不要修改或删除现有数据卷。

```bash
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core --profile realtime build flink-jobmanager
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core build gateway
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile core up -d --no-deps --force-recreate --wait gateway
bash deploy/scripts/dp-up.sh realtime
bash deploy/scripts/dp-health.sh realtime
bash deploy/scripts/dp-down.sh realtime
```

Kafka 使用 KRaft 单节点配置，容器内客户端地址为 `kafka:9092`，服务器本机地址为 `127.0.0.1:19092`。Flink 使用 Java 8 官方镜像并复用 Hadoop 3.3.6 客户端，检查点目录为 `hdfs://namenode:8020/flink/checkpoints`。ClickHouse 使用 `dp` 数据库和 `dp` 账号，密码通过环境变量传入。`dp-up.sh realtime` 在服务健康后以该账号执行 `CREATE DATABASE IF NOT EXISTS dp`，用于补齐首次初始化已被既有持久化目录跳过的情况。Flink 的发行包及其 `lib` 目录保持原样；M0-03B 的连接器随提交的作业包提供。

## 8. 构建 Flink 作业与实时冒烟测试

以下命令在服务器 `/opt/dataplatform` 执行。前提是 `core` 与 `realtime` 分组健康，项目负责人已在 `deploy/.env` 配置 `MAVEN_IMAGE` 与 `CLICKHOUSE_PASSWORD`，Docker 可用。构建通过一次性 JDK 8 Maven 容器运行，依赖从 `deploy/conf/maven/settings.xml` 配置的阿里云 Maven 公共仓库下载，Maven 缓存保存在 `dp_m2` 命名卷；服务器不安装 JDK 或 Maven。

```bash
bash deploy/scripts/dp-build.sh dp-warehouse-realtime
ls -l deploy/artifacts/
docker compose -f deploy/docker-compose.yml exec gateway ls -l /opt/dp-artifacts/
bash deploy/scripts/smoke-realtime.sh
bash deploy/scripts/dp-health.sh core
bash deploy/scripts/dp-health.sh realtime
```

`dp-build.sh` 接收一个 Maven 模块目录，执行 `mvn -B package` 并将生成的作业包放入 `deploy/artifacts/`。网关以只读方式将该目录挂载到 `/opt/dp-artifacts`。构建镜像可由 `MAVEN_IMAGE` 替换；网络受限时可在调用命令的环境变量中临时覆盖该变量。构建失败时检查 Maven 输出、镜像地址和依赖仓库连通性，不要把作业包提交到 Git。

`smoke-realtime.sh` 只重建固定的 Kafka 主题 `dp_smoke_rt` 和 ClickHouse 表 `dp.smoke_rt`，提交并管理同名冒烟测试作业。脚本在删除主题后等待其从 Kafka 列表消失，再创建主题，以处理异步删除窗口；30 秒仍未消失时停止。脚本向 Kafka 写入 `1`、`2`、`3`，等待 ClickHouse 查询到完全相同的三行，再轮询本次作业的 Flink REST 检查点统计，确认有状态为 `COMPLETED` 的检查点且其 HDFS 路径存在后才取消作业。检查点在取消作业后可能被 Flink 删除。

构建与冒烟测试失败时命令以非零状态退出。60 秒内没有合格检查点时，脚本先输出 REST 检查点统计及完整 JobManager 日志，再取消本次已提交作业。等待 ClickHouse 数据或检查点期间若作业进入失败状态，脚本会立即输出 Flink REST 异常接口中的根因并清理本次作业。ClickHouse 密码由 gateway 容器中的 Flink 客户端进程从 `CLICKHOUSE_PASSWORD` 环境变量读取，并随作业图提交到集群；该方式只用于本测试。

## 9. 调度组环境

调度组使用 DolphinScheduler 3.4.2 官方单机镜像构建 `dp-dolphinscheduler`，镜像中的 Hadoop 3.3.6 与 Spark 3.5.7 客户端分别从 `dp-hadoop-base` 与 `dp-gateway` 复制。Hadoop 与 Spark 配置文件以只读方式挂载，调度进程以 `dp` 用户身份提交 Hadoop 命令。调度元数据保存在 core 组已有的 MySQL `dolphinscheduler` 数据库中，账号密码由 `SCHEDULER_DB_PASSWORD` 提供；本组不会创建数据库或账号。

首次执行 `bash deploy/scripts/dp-up.sh scheduler` 时，脚本先检查 core 组健康，再查询 MySQL 中 DolphinScheduler 元数据表数量。表数量为 0 时，脚本使用一次性容器运行官方 `tools/bin/upgrade-schema.sh`；表数量大于 0 时跳过初始化，然后启动单机服务。该检查使服务重启时不会重复初始化。`dp-down.sh scheduler` 只停止调度容器，不删除容器或数据卷。

调度组的容器内存上限为 2 GiB，DolphinScheduler 堆内存为 1 GiB。健康检查只探测容器内 TCP 端口，不启动额外 JVM；深度检查还会访问管理页面接口、从调度容器列出 HDFS 根目录，并确认元数据表存放在 MySQL 中。

管理页面端口只绑定服务器回环地址。先在本地运行 `ssh -N -L 12345:127.0.0.1:12345 dp-ecs` 建立隧道，再访问 `http://127.0.0.1:12345/dolphinscheduler/ui`。首次登录使用官方默认账号 `admin` 与默认密码 `dolphinscheduler123`；项目负责人应在页面右上角管理员菜单的“用户信息”中修改默认管理员密码。开发者不修改该密码，也不将其复制到环境变量或其他文件。

在服务器 `/opt/dataplatform` 执行以下启动、检查和停止命令。前提是 core 组已健康，且 `deploy/.env` 已配置调度镜像变量与 `SCHEDULER_DB_PASSWORD`。启动过程会等待 DolphinScheduler 服务就绪并执行深度检查；失败时查看 `docker compose ... logs dolphinscheduler` 与 `dp-health.sh scheduler` 输出，不要重建或删除 MySQL 数据卷。

```bash
bash deploy/scripts/dp-up.sh scheduler
bash deploy/scripts/dp-health.sh scheduler
bash deploy/scripts/dp-down.sh scheduler
```

## 10. 治理组环境

治理组使用 DataHub `v1.7.0` 的元数据服务、前端、动作服务和一次性的 `SystemUpdate` 初始化服务，并使用 OpenSearch `2.19.3`。DataHub 连接 core 组的 MySQL `datahub` 数据库与 realtime 组的 Kafka；它使用元数据服务内置的模式注册接口，不单独部署注册中心。`dp-up.sh governance` 会先检查 core 与 realtime 健康，等待 OpenSearch 就绪，执行一次 `datahub-upgrade` 并检查退出状态，成功后才启动其余三个常驻服务。

负责人首次部署前，应将 `.env.example` 中新增的 DataHub 镜像变量、`DATAHUB_VERSION`、`UI_INGESTION_DEFAULT_CLI_VERSION`、四个 DataHub 密钥变量以及现有的 `DATAHUB_DB_PASSWORD` 写入服务器 `deploy/.env`。密钥由 `openssl rand -hex 32` 生成；不得使用 `.env.example` 中的示例值。DataHub 账号只使用 `datahub`，不得改用 MySQL root 账号。

管理员凭据文件由负责人在服务器 `/opt/dataplatform` 创建。DataHub v1.7.0 的前端应用用户编号为 `100`，该编号通过在前端镜像中执行 `id -u` 确认。凭据文件只读挂载到容器内 `/datahub-frontend/conf/user.props`，覆盖镜像自带的默认凭据文件。按以下步骤复制模板、填入一行 `datahub:<负责人设置的密码>`，将属主设为应用用户编号并设置为仅属主可读；该文件已被 Git 忽略，不应提交。

```bash
mkdir -p deploy/conf/datahub
cp deploy/conf/datahub/user.props.example deploy/conf/datahub/user.props
sudo chown 100 deploy/conf/datahub/user.props
sudo chmod 400 deploy/conf/datahub/user.props
```

通过 SSH 隧道访问页面。先在本地终端执行以下命令并保持隧道运行，再在服务器终端访问 `http://127.0.0.1:9002/login`。用户名为 `datahub`，密码由负责人写入 `user.props`。

```bash
ssh -N -L 9002:127.0.0.1:9002 dp-ecs
```

修改密码时在服务器编辑 `user.props`，然后重新创建前端容器：

```bash
docker compose --env-file deploy/.env -f deploy/docker-compose.yml --profile governance --profile core --profile realtime up -d --force-recreate --wait datahub-frontend
```

DataHub v1.7.0 的前端登录接口为 `POST /logIn`，请求体是包含 `username` 与 `password` 的 JSON。元数据服务的 Rest.li 写入接口为 `POST /aspects?action=ingestProposal`，实体读取接口为 `GET /entitiesV2/<编码后的实体 URN>`，搜索接口为 `POST /entities?action=search`；容器网络内的服务地址分别使用 `http://datahub-frontend:9002` 和 `http://datahub-gms:8080`。本任务的验收通过元数据服务写入，再用搜索接口读取测试实体。

所有 DataHub 服务使用 `governance` profile，Web 端口只绑定到 `127.0.0.1:9002` 与 `127.0.0.1:8080`。OpenSearch 的 9200 端口以及元数据服务的 4319 端口不发布到宿主机。OpenSearch、GMS、前端和动作服务的轻量健康探测间隔为 20 秒；初始化服务是短时运行的作业，不配置长期健康检查。

在服务器 `/opt/dataplatform` 执行以下命令。前提是 core、realtime 与 scheduler 均已启动并健康，`.env` 中的治理组镜像和密钥已配置，且 `deploy/conf/datahub/user.props` 已由负责人创建。启动命令会在升级任务失败时保留其完整输出并以非零状态退出；这时不得使用 root 账号重试或自行修改数据库权限。数据库表排序规则不为 `utf8mb4_bin`、Kafka 内置模式注册验证失败、镜像不能拉取或容器被 OOM 终止时，应保留日志并停止。

```bash
bash deploy/scripts/dp-up.sh governance
bash deploy/scripts/dp-health.sh governance
bash deploy/scripts/dp-down.sh governance
```
