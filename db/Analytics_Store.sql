-- Дедупликация по event_id: ReplacingMergeTree(clicked_at) ORDER BY (event_id).
-- При чтении используется FINAL, чтобы исключить дубли до мерджа.
-- Идемпотентность INSERT: повтор с тем же event_id не создаёт дубль после FINAL.

CREATE TABLE IF NOT EXISTS clicks (
    event_id UUID,
    suggestion_id String,
    position UInt8,
    region String,
    clicked_at DateTime
) ENGINE = ReplacingMergeTree(clicked_at)
ORDER BY (event_id);

-- Вставка клика; повтор с тем же event_id безопасен (дедупликация по event_id + FINAL)
INSERT INTO clicks (event_id, suggestion_id, position, region, clicked_at)
VALUES (?, ?, ?, ?, ?);

-- Чтение агрегатов с дедупликацией
SELECT
    suggestion_id,
    count() as click_count
FROM clicks FINAL
WHERE clicked_at >= now() - INTERVAL 1 DAY
GROUP BY suggestion_id
ORDER BY click_count DESC
LIMIT 1000;
