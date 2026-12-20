CREATE TABLE IF NOT EXISTS clicks (
    event_id UUID,
    suggestion_id String,
    position UInt8,
    region String,
    clicked_at DateTime
) ENGINE = ReplacingMergeTree(clicked_at)
ORDER BY (event_id);

INSERT INTO clicks (event_id, suggestion_id, position, region, clicked_at)
VALUES (?, ?, ?, ?, ?);

SELECT
    suggestion_id,
    count() as click_count
FROM clicks FINAL
WHERE clicked_at >= now() - INTERVAL 1 DAY
GROUP BY suggestion_id
ORDER BY click_count DESC
LIMIT 1000;
