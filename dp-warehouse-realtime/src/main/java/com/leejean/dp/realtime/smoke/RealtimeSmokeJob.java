package com.leejean.dp.realtime.smoke;

import org.apache.flink.api.common.eventtime.WatermarkStrategy;
import org.apache.flink.api.common.functions.FlatMapFunction;
import org.apache.flink.api.common.restartstrategy.RestartStrategies;
import org.apache.flink.streaming.api.CheckpointingMode;
import org.apache.flink.streaming.api.datastream.DataStream;
import org.apache.flink.streaming.api.environment.StreamExecutionEnvironment;
import org.apache.flink.connector.jdbc.JdbcConnectionOptions;
import org.apache.flink.connector.jdbc.JdbcExecutionOptions;
import org.apache.flink.connector.jdbc.JdbcSink;
import org.apache.flink.connector.kafka.source.KafkaSource;
import org.apache.flink.connector.kafka.source.enumerator.initializer.OffsetsInitializer;
import org.apache.flink.api.common.serialization.SimpleStringSchema;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.HashMap;
import java.util.Map;

/**
 * 用于实时冒烟测试的 Kafka 到 ClickHouse 流作业。
 * Minimal Kafka to ClickHouse streaming job used by the realtime smoke test.
 */
public final class RealtimeSmokeJob {
    private static final Logger LOG = LoggerFactory.getLogger(RealtimeSmokeJob.class);

    private RealtimeSmokeJob() {
    }

    public static void main(String[] args) throws Exception {
        Map<String, String> options = parseOptions(args);
        // 密码由网关中的 Flink 客户端进程读取，并随作业图提交给集群。
        // The gateway's Flink client reads the password and submits it with the job graph.
        String password = System.getenv("CLICKHOUSE_PASSWORD");
        if (password == null || password.isEmpty()) {
            throw new IllegalStateException("CLICKHOUSE_PASSWORD must be set in the gateway environment.");
        }

        StreamExecutionEnvironment environment = StreamExecutionEnvironment.getExecutionEnvironment();
        environment.enableCheckpointing(10_000L);
        environment.getCheckpointConfig().setCheckpointingMode(CheckpointingMode.AT_LEAST_ONCE);
        environment.setRestartStrategy(RestartStrategies.noRestart());

        KafkaSource<String> source = KafkaSource.<String>builder()
                .setBootstrapServers(required(options, "bootstrap-server"))
                .setTopics(required(options, "topic"))
                .setGroupId("dp-smoke-realtime")
                .setStartingOffsets(OffsetsInitializer.earliest())
                .setValueOnlyDeserializer(new SimpleStringSchema())
                .build();

        DataStream<Integer> values = environment
                .fromSource(source, WatermarkStrategy.noWatermarks(), "Kafka smoke source")
                .flatMap(new MessageParser());

        // JDBC Sink 配置随作业图发送到集群，因此该测试密码会随提交传递。
        // The JDBC sink configuration is serialized into the submitted job graph.
        values.addSink(JdbcSink.sink(
                "INSERT INTO " + required(options, "table") + " (id) VALUES (?)",
                (statement, value) -> statement.setInt(1, value),
                JdbcExecutionOptions.builder().withBatchSize(1).withBatchIntervalMs(1_000L).build(),
                new JdbcConnectionOptions.JdbcConnectionOptionsBuilder()
                        .withUrl(required(options, "jdbc-url"))
                        .withDriverName("com.clickhouse.jdbc.ClickHouseDriver")
                        .withUsername("dp")
                        .withPassword(password)
                        .build()))
                .name("ClickHouse JDBC sink");

        environment.execute("dp-smoke-realtime");
    }

    static Integer parseMessage(String message) {
        if (message == null) {
            return null;
        }
        try {
            return Integer.valueOf(message.trim());
        } catch (NumberFormatException ignored) {
            return null;
        }
    }

    private static Map<String, String> parseOptions(String[] args) {
        if (args.length % 2 != 0) {
            throw new IllegalArgumentException("Options must be supplied as --name value pairs.");
        }
        Map<String, String> options = new HashMap<>();
        for (int index = 0; index < args.length; index += 2) {
            String key = args[index];
            if (!key.startsWith("--") || args[index + 1].isEmpty()) {
                throw new IllegalArgumentException("Invalid option pair at argument " + index + ".");
            }
            options.put(key.substring(2), args[index + 1]);
        }
        required(options, "bootstrap-server");
        required(options, "topic");
        required(options, "jdbc-url");
        required(options, "table");
        return options;
    }

    private static String required(Map<String, String> options, String key) {
        String value = options.get(key);
        if (value == null || value.trim().isEmpty()) {
            throw new IllegalArgumentException("Missing required option --" + key + ".");
        }
        return value;
    }

    private static final class MessageParser implements FlatMapFunction<String, Integer> {
        private static final long serialVersionUID = 1L;

        @Override
        public void flatMap(String message, org.apache.flink.util.Collector<Integer> output) {
            Integer value = parseMessage(message);
            if (value == null) {
                // 非法消息仅记录并丢弃，不让单条坏数据使流作业失败。
                // Log and drop malformed messages so one bad record cannot fail the streaming job.
                LOG.warn("Dropping non-integer Kafka message: {}", message);
                return;
            }
            output.collect(value);
        }
    }
}
