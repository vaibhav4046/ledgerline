package dev.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.apache.kafka.clients.admin.AdminClient;
import org.apache.kafka.clients.admin.NewTopic;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.kafka.core.DefaultKafkaProducerFactory;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.redpanda.RedpandaContainer;

/** Outbox with sink=kafka against a real Redpanda broker (Kafka API). */
class KafkaOutboxTest extends IntegrationTest {
    static final String TOPIC = "ledger.events";
    static final RedpandaContainer BROKER = new RedpandaContainer("docker.redpanda.com/redpandadata/redpanda:v24.2.7");

    static {
        BROKER.start();
        try (AdminClient admin = AdminClient.create(Map.of("bootstrap.servers", BROKER.getBootstrapServers()))) {
            admin.createTopics(List.of(new NewTopic(TOPIC, 3, (short) 1))).all().get();
        } catch (Exception e) {
            throw new IllegalStateException("could not create topic", e);
        }
    }

    @DynamicPropertySource
    static void kafka(DynamicPropertyRegistry registry) {
        registry.add("ledgerline.outbox.sink", () -> "kafka");
        registry.add("ledgerline.outbox.topic", () -> TOPIC);
        registry.add("spring.kafka.bootstrap-servers", BROKER::getBootstrapServers);
    }

    @Autowired
    OutboxPublisher publisher;
    @Autowired
    TransactionTemplate tx;

    @Test
    void transferEventIsDeliveredKeyedByTransferIdAndMarkedPublished() {
        UUID a = fundedAccount(1_000);
        UUID b = createAccount("USD");
        String transferId = (String) transfer("kafka-1", a, b, 10).getBody().get("id");

        assertThat(publisher.publishBatch()).isEqualTo(2); // deposit + transfer
        assertThat(unpublished()).isZero();

        ConsumerRecord<String, String> event = consume(transferId);
        assertThat(event.value())
                .contains("\"transferId\": \"" + transferId + "\"")
                .contains("\"amount\": 10")
                .contains("\"fromAccountId\": \"" + a + "\"");
        assertThat(header(event, "event-type")).isEqualTo("transfer.posted");
        Long outboxId = jdbc.queryForObject("SELECT id FROM outbox_events WHERE aggregate_id = ?", Long.class, transferId);
        assertThat(header(event, "event-id")).isEqualTo(String.valueOf(outboxId));
    }

    @Test
    void rowsStayUnpublishedWhenBrokerIsUnreachable() {
        var factory = new DefaultKafkaProducerFactory<String, String>(Map.of(
                ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, "127.0.0.1:1",
                ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class,
                ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class,
                ProducerConfig.MAX_BLOCK_MS_CONFIG, 1000,
                ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, 1000,
                ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, 2000));
        try {
            var down = new OutboxPublisher(jdbc, tx, false, new KafkaTemplate<>(factory), TOPIC);
            fundedAccount(1_000);

            assertThat(down.publishBatch()).isZero();
            assertThat(unpublished()).isEqualTo(1);

            // Broker reachable again: the same row goes out on the next poll.
            assertThat(publisher.publishBatch()).isEqualTo(1);
            assertThat(unpublished()).isZero();
        } finally {
            factory.destroy();
        }
    }

    private long unpublished() {
        return jdbc.queryForObject("SELECT count(*) FROM outbox_events WHERE published_at IS NULL", Long.class);
    }

    private static String header(ConsumerRecord<String, String> record, String name) {
        return new String(record.headers().lastHeader(name).value(), StandardCharsets.UTF_8);
    }

    private static ConsumerRecord<String, String> consume(String key) {
        try (var consumer = new KafkaConsumer<String, String>(Map.of(
                ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, BROKER.getBootstrapServers(),
                ConsumerConfig.GROUP_ID_CONFIG, "test-" + UUID.randomUUID(),
                ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest",
                ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class,
                ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class))) {
            consumer.subscribe(List.of(TOPIC));
            long deadline = System.currentTimeMillis() + 30_000;
            while (System.currentTimeMillis() < deadline) {
                for (var record : consumer.poll(Duration.ofMillis(500))) {
                    if (key.equals(record.key())) {
                        return record;
                    }
                }
            }
        }
        throw new AssertionError("no event with key " + key + " on " + TOPIC);
    }
}
