ARG FLINK_BASE_IMAGE
ARG HADOOP_IMAGE
FROM ${HADOOP_IMAGE} AS hadoop-base
FROM ${FLINK_BASE_IMAGE}
USER root
COPY --chown=flink:flink --from=hadoop-base /opt/hadoop /opt/hadoop
ENV HADOOP_CLASSPATH=/opt/hadoop/etc/hadoop:/opt/hadoop/share/hadoop/common/lib/*:/opt/hadoop/share/hadoop/common/*:/opt/hadoop/share/hadoop/hdfs:/opt/hadoop/share/hadoop/hdfs/lib/*:/opt/hadoop/share/hadoop/hdfs/*:/opt/hadoop/share/hadoop/yarn:/opt/hadoop/share/hadoop/yarn/lib/*:/opt/hadoop/share/hadoop/yarn/*:/opt/hadoop/share/hadoop/mapreduce/* \
    HADOOP_CONF_DIR=/opt/hadoop/etc/hadoop \
    HADOOP_USER_NAME=dp
USER flink
