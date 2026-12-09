ARG DOLPHINSCHEDULER_BASE_IMAGE
ARG HADOOP_IMAGE
ARG GATEWAY_IMAGE
FROM ${HADOOP_IMAGE} AS hadoop-client
FROM ${GATEWAY_IMAGE} AS gateway-client
FROM ${DOLPHINSCHEDULER_BASE_IMAGE}

USER root
# 复用已构建的客户端与 MySQL 驱动，不另行下载。Reuse the built clients and MySQL driver without downloading them.
COPY --from=hadoop-client /opt/hadoop /opt/hadoop
COPY --from=gateway-client /opt/spark /opt/spark
COPY --from=gateway-client /opt/hive/lib/mysql-connector-j-*.jar /opt/dolphinscheduler/standalone-server/libs/standalone-server/
COPY --from=gateway-client /opt/hive/lib/mysql-connector-j-*.jar /opt/dolphinscheduler/tools/libs/

ENV HADOOP_HOME=/opt/hadoop \
    HADOOP_CONF_DIR=/opt/hadoop/etc/hadoop \
    HADOOP_USER_NAME=dp \
    SPARK_HOME=/opt/spark \
    PATH="/opt/hadoop/bin:/opt/hadoop/sbin:/opt/spark/bin:${PATH}"
