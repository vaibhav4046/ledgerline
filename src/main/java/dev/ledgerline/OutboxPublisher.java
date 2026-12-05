package dev.ledgerline;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Transactional outbox relay. SKIP LOCKED lets several instances poll without double-publishing a row.
 * Sink is {@code ledgerline.outbox.sink}: {@code log} (default, no broker) or {@code kafka}.
 * Kafka delivery is at-least-once: a row is marked published only after the broker acks it, so a crash
 * between ack and commit re-sends it. Consumers dedupe by the {@code event-id} header (outbox row id).
 * ponytail: the DB transaction (and row locks) stays open while waiting for acks; fine at one batch/s.
 */
@Component
public class OutboxPublisher {
    private static final Logger log = LoggerFactory.getLogger(OutboxPublisher.class);
    private static final int BATCH_SIZE = 100;
    private static final long ACK_TIMEOUT_SECONDS = 15;

    private final JdbcTemplate jdbc;
    private final TransactionTemplate tx;
    private final boolean enabled;
    private final KafkaTemplate<String, String> kafka; // null when sink=log
    private final String topic;

    @Autowired
    OutboxPublisher(JdbcTemplate jdbc, TransactionTemplate tx,
                    @Value("${ledgerline.outbox.enabled:true}") boolean enabled,
                    @Value("${ledgerline.outbox.sink:log}") String sink,
                    @Value("${ledgerline.outbox.topic:ledger.events}") String topic,
                    ObjectProvider<KafkaTemplate<String, String>> kafka) {
        this(jdbc, tx, enabled, kafkaFor(sink, kafka), topic);
    }

    OutboxPublisher(JdbcTemplate jdbc, TransactionTemplate tx, boolean enabled,
                    KafkaTemplate<String, String> kafka, String topic) {
        this.jdbc = jdbc;
        this.tx = tx;
        this.enabled = enabled;
        this.kafka = kafka;
        this.topic = topic;
    }

    private static KafkaTemplate<String, String> kafkaFor(String sink, ObjectProvider<KafkaTemplate<String, String>> kafka) {
        return switch (sink) {
            case "log" -> null;
            case "kafka" -> kafka.getObject();
            default -> throw new IllegalArgumentException("ledgerline.outbox.sink must be log or kafka, got " + sink);
        };
    }

    @Scheduled(fixedDelayString = "${ledgerline.outbox.poll-ms:1000}")
    public void poll() {
        if (enabled) {
            publishBatch();
        }
    }

    /**
     * Publishes up to one batch and marks the delivered rows published, in one transaction.
     * Stops at the first failed row so later events for the same key are not delivered ahead of it;
     * unpublished rows are retried on the next poll. Returns the number published.
     */
    public int publishBatch() {
        Integer count = tx.execute(status -> {
            List<Map<String, Object>> rows = jdbc.queryForList("""
                    SELECT id, aggregate_type, aggregate_id, event_type, payload::text AS payload
                    FROM outbox_events WHERE published_at IS NULL
                    ORDER BY id LIMIT ? FOR UPDATE SKIP LOCKED""", BATCH_SIZE);
            List<Object[]> delivered = kafka == null ? logAll(rows) : sendAll(rows);
            jdbc.batchUpdate("UPDATE outbox_events SET published_at = now() WHERE id = ?", delivered);
            return delivered.size();
        });
        return count == null ? 0 : count;
    }

    private static List<Object[]> logAll(List<Map<String, Object>> rows) {
        for (Map<String, Object> row : rows) {
            log.info("outbox.publish id={} type={} {}={} payload={}", row.get("id"), row.get("event_type"),
                    row.get("aggregate_type"), row.get("aggregate_id"), row.get("payload"));
        }
        return rows.stream().map(r -> new Object[] {r.get("id")}).toList();
    }

    /** Sends the whole batch (idempotent producer keeps per-partition order), then waits for acks in order. */
    private List<Object[]> sendAll(List<Map<String, Object>> rows) {
        List<CompletableFuture<?>> acks = new ArrayList<>();
        List<Object[]> delivered = new ArrayList<>();
        try {
            for (Map<String, Object> row : rows) {
                acks.add(kafka.send(toRecord(row)));
            }
        } catch (RuntimeException e) {
            log.warn("outbox.send failed, will retry: {}", e.toString());
        }
        for (int i = 0; i < acks.size(); i++) {
            Object id = rows.get(i).get("id");
            try {
                acks.get(i).get(ACK_TIMEOUT_SECONDS, TimeUnit.SECONDS);
                delivered.add(new Object[] {id});
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                break;
            } catch (Exception e) {
                log.warn("outbox.publish id={} not acked, will retry: {}", id, e.toString());
                break;
            }
        }
        return delivered;
    }

    private ProducerRecord<String, String> toRecord(Map<String, Object> row) {
        // Key = aggregate id, so all events for one transfer land on one partition in order.
        var record = new ProducerRecord<>(topic, (String) row.get("aggregate_id"), (String) row.get("payload"));
        record.headers()
                .add("event-id", String.valueOf(row.get("id")).getBytes(StandardCharsets.UTF_8))
                .add("event-type", ((String) row.get("event_type")).getBytes(StandardCharsets.UTF_8))
                .add("aggregate-type", ((String) row.get("aggregate_type")).getBytes(StandardCharsets.UTF_8));
        return record;
    }
}
