# ДЗ#2. Контейнерная схема, контракты и расчёт нагрузки

## 1. Допущения, изменения и расчёт нагрузки относительно ДЗ#1

### 1.1. Сценарии и RPS

| Сценарий | Роль | Что происходит | p99 | Доступность | RPS средний | RPS пиковый |
|---|---|---|---|---|---|---|
| S1. Ввод и подсказки | Посетитель | GET /suggest, ответ 200 с топ-10; при промахе кэша — запрос в Typeahead и Suggestion Index | 100 мс | 99.99% | 115 740 | 347 000 |
| S2. Клик по подсказке | Посетитель | POST /click, ответ 202; асинхронная запись в ClickHouse | 300 мс | 99.99% | 11 574 | 34 700 |
| S3. Модерация | Модератор | DELETE /v1/suggest/{id}, ответ 200; удаление из индекса и кэша | 1000 мс | 99.9% | 0.0116 | 0.0347 |
| Фон. Пересборка индекса | Администратор | readAggregates → BulkReindex; RTO ≤ 15 мин | — | — | 0.000278 | 0.000278 |

**Откуда коэффициент пика:** ×3 (вечернее время), из ДЗ#1.
**Доля попаданий в кэш:** h = 0.9; промахи 1 − h = 0.1.
**Объёмы хранилищ:** Suggestion Index ~100 ГБ; Analytics Store ~4.5 ТБ (3 месяца, ClickHouse); Edge Cache ~10 ГБ (TTL 300 с).

### 1.2. Размеры сообщений

| Сценарий | Запрос | Ответ |
|---|---|---|
| S1 (префикс → топ-10) | 0.2 КБ | 2.0 КБ |
| S2 (клик) | 0.5 КБ | 0.1 КБ |
| S3 (модерация) | 0.3 КБ | 0.1 КБ |
| ClickEvent | 0.5 КБ | — |

### 1.3. Архитектурные решения

1. Клики (S2) идут через тот же CDN, что и S1.
2. Пересборка индекса — фоновый **Reindex Worker**: связь 14 — Reindex Worker → Analytics Store (`readAggregates`), связь 15 — Reindex Worker → Suggestion Index (`BulkReindex`).
3. Модерация (S3) не использует Kafka; обновление синхронное в индекс и кэш.
4. Click Logger и Click Consumer разделены.
5. Связи 3 и 6 — gRPC.
6. Связь 13 — Admin UI → Auth Provider (`authenticate`); связь 16 — Admin Service → Auth Provider (`validateToken`); связь 1c — Admin UI → CDN (`POST /admin/delete`, S3). Нумерация уникальна: 1a, 1b, 1c, 2–16.

## 2. Схема С4 уровня 2 (Container)

Сплошная линия — синхронный вызов, результата которого ожидает вызывающая сторона; пунктир — взаимодействие вне пути ответа пользователю (после ответа, асинхронно, фон); число у линии — номер связи.

```text
                      Посетитель                    Модератор                 Администратор
                      (браузер)                     (Admin UI)                (веб-кабинет)
                          |                             |                             |
                          | 1a (S1)                     | 1c (S3)                     | запуск фона
                          v                             v                             v
+-----------------------------------+       +-----------------------------+       +-----------------------------+
| CDN / Edge Gateway (*)            |       | Admin UI (*)                |       | Reindex Worker (*)          |
| Envoy / Nginx                     |<------| React                       |       | Go                          |
| TLS, JWT, маршрутизация, rate     |  1c   | Веб-интерфейс модератора    |       | Фоновая пересборка индекса  |
| limit                             |       +-----------------------------+       +-----------------------------+
+-----------------------------------+                     |                                 |            |
   |        |          |          |                       | 13 (S3)                         | 14 (фон)   | 15 (фон)
   | 2      | 3        | 6        | 10                    v                                 v            v
   v        v          v          v                  +-----------------------------+   +-------------------+ +-------------------+
+-------+ +--------+ +--------+ +----------------+  | Auth Provider (*)           |   | Analytics Store (*)| | Suggestion Index (*)|
| Edge  | |Typeahead| |Click   | | Admin Service  |  | OIDC (внешняя система)      |   | ClickHouse        | | Elasticsearch     |
| Cache | |Service | |Logger  | | Go, HTTP       |  | Keycloak                    |   | clicks,           | | префиксное дерево |
| Redis | |Go, gRPC| |Go, gRPC| | модерация      |  +-----------------------------+   | ReplacingMergeTree| | поиск топ-10      |
| TTL   | |+ HTTP  | |+ HTTP  | |                |          ^                         +-------------------+ +-------------------+
| 300 с | +--------+ +--------+ +----------------+          | 16 (S3)                         ^                   ^
+-------+     |          |              |                  |                                 |                   |
   ^          | 5        | 7            | 11               |                                 |                   |
   |          v          v              v                  |                                 |                   |
   |     +-------------------+   +-------------+   +----------------+                         |                   |
   |     | Suggestion Index  |   | Kafka (*)   |   | Edge Cache     |                         |                   |
   |     | Elasticsearch     |   | click-events|   | Redis (*)      |                         |                   |
   |     | поиск топ-10      |   | at-least-   |   | DEL prefix     |                         |                   |
   |     +-------------------+   | once        |   +----------------+                         |                   |
   |              ^              +-------------+          ^                                   |                   |
   |              | 4 (после ответа)     | 8            | 12 (S3)                           |                   |
   |              |                      v              |                                   |                   |
   |         +----------------+   +----------------+     |                                   |                   |
   +---------| Edge Cache     |   | Click Consumer |-----+ 9 (после ответа)                 |                   |
             | SET prefix     |   | Go (*)         |     |                                   |                   |
             +----------------+   +----------------+     +-----------------------------------+-------------------+
```
**Контейнеры и технологии:** CDN / Edge Gateway (Envoy/Nginx, TLS, JWT, rate limit); Edge Cache (Redis, TTL 300 с); Typeahead Service (Go, gRPC + HTTP); Suggestion Index (Elasticsearch); Click Logger (Go, gRPC + HTTP); Kafka (топик `click-events`); Click Consumer (Go); Analytics Store (ClickHouse, `ReplacingMergeTree`); Admin Service (Go, HTTP); Admin UI (React); Auth Provider (OIDC, внешняя система); Reindex Worker (Go). Точки измерения метрик отмечены на схеме: Prometheus, cAdvisor, экспортеры Redis/Elastic/Kafka/ClickHouse, RUM, API провайдера.

**Пронумерованные связи:**

| № | Откуда | Куда | Протокол | Тип | Операция |
|---|---|---|---|---|---|
| 1a | Клиент | CDN | HTTPS | синхр. | `getSuggestions` (S1) |
| 1b | Клиент | CDN | HTTPS | синхр. | `logClick` (S2) |
| 1c | Admin UI | CDN | HTTPS | синхр. | `POST /admin/delete` (S3) |
| 2 | CDN | Edge Cache | Redis | синхр. | `GetPrefix` (S1) |
| 3 | CDN | Typeahead Service | gRPC | синхр. | `GetSuggestions` (S1, промах) |
| 4 | Typeahead Service | Edge Cache | Redis | синхр. | `SetPrefix` (S1, после ответа) |
| 5 | Typeahead Service | Suggestion Index | HTTP | синхр. | `Search` (S1, промах) |
| 6 | CDN | Click Logger | gRPC | синхр. | `LogClick` (S2) |
| 7 | Click Logger | Kafka | Kafka | асинхр. | `publishClickEvent` (S2, после ответа) |
| 8 | Kafka | Click Consumer | Kafka | асинхр. | `consumeClickEvent` (S2, после ответа) |
| 9 | Click Consumer | Analytics Store | SQL | синхр. | `insertClick` (S2, после ответа) |
| 10 | CDN | Admin Service | HTTP | синхр. | `deleteSuggestion` (S3) |
| 11 | Admin Service | Suggestion Index | HTTP | синхр. | `DeleteDocument` (S3) |
| 12 | Admin Service | Edge Cache | Redis | синхр. | `DelPrefix` (S3) |
| 13 | Admin UI | Auth Provider | OIDC/HTTPS | синхр. | `authenticate` (S3) |
| 14 | Reindex Worker | Analytics Store | SQL (ClickHouse) | синхр. (фон) | `readAggregates` |
| 15 | Reindex Worker | Suggestion Index | HTTP | асинхр. (фон) | `BulkReindex` |
| 16 | Admin Service | Auth Provider | OIDC/HTTPS | синхр. | `validateToken` (S3) |

## 3. Трассировка сценариев (TRACE)

### S1. Ввод и подсказки, промах кэша

| Шаг | Связь | Операция | Данные |
|---|---|---|---|
| 1 | 1a | `getSuggestions` (GET /suggest) | Префикс отправлен |
| 2 | 2 | `GET prefix:{region}:{prefix}` | Ключа нет (промах) |
| 3 | 3 | `GetSuggestions` (gRPC) | Префикс передан |
| 4 | 5 | `Search` (GET /suggest/_search) | Найдено топ-10 |
| 5 | — | Ответ 200 OK | Клиент получил подсказки |
| 6, после ответа | 4 | `SET prefix:{region}:{prefix} EX 300` | Запись в кэш; выполняется только при промахе (шаг 2 — ключа нет) |

При попадании (доля h) шаги 3–6 пропускаются, ответ из кэша на шаге 2.

### S2. Клик по подсказке

| Шаг | Связь | Операция | Данные |
|---|---|---|---|
| 1 | 1b | `logClick` (POST /click) | `Idempotency-Key`, `suggestion_id`, `position`, `timestamp` |
| 2 | 6 | `LogClick` (gRPC) | Передано в Click Logger |
| 3 | — | Ответ 202 Accepted | Клиент не ждёт записи |
| 4, после ответа | 7 | `publishClickEvent` | Событие в Kafka |
| 5, после ответа | 8 | `consumeClickEvent` | Чтение из Kafka |
| 6, после ответа | 9 | `INSERT INTO clicks` | Запись в ClickHouse, дедуп по `event_id` |

### S3. Модерация

| Шаг | Связь | Операция | Данные |
|---|---|---|---|
| 1, параллельно | 13 и 1c | `authenticate` (OIDC) и `POST /admin/delete` | Токен уже есть/обновляется; запрос на удаление через CDN |
| 2 | 10 | `deleteSuggestion` (DELETE /v1/suggest/{id}) | Передано в Admin Service |
| 3 | 16 | `validateToken` (introspection) | Токен проверен |
| 4, параллельно | 11 и 12 | `DeleteDocument` и `DelPrefix` | Удаление из индекса и инвалидация кэша |
| 5 | — | Ответ 200 OK | Модератору |

### Фон. Пересборка индекса (RTO ≤ 15 мин)

| Шаг | Связь | Операция | Данные |
|---|---|---|---|
| 1 | 14 | `readAggregates` (SELECT агрегаты) | Reindex Worker читает агрегаты за сутки из ClickHouse |
| 2 | 15 | `BulkReindex` (POST /_bulk) | Bulk-запись в Suggestion Index |
| 3 | — | Верификация | Сверка count/checksum |

## 4. Контракты (CONTRACTS)

Спецификации: [typeahead-service.openapi.yaml](../api/typeahead-service.openapi.yaml), [typeahead-service.proto](../api/typeahead-service.proto), [click-logger-service.openapi.yaml](../api/click-logger-service.openapi.yaml), [click-logger-service.proto](../api/click-logger-service.proto), [admin-service.openapi.yaml](../api/admin-service.openapi.yaml), [click-events.asyncapi.yaml](../api/click-events.asyncapi.yaml), [ClickEvent.schema.json](../events/ClickEvent.schema.json). Хранилища: [Analytics_Store.sql](../db/Analytics_Store.sql), [Edge_Cache.md](../db/Edge_Cache.md), [Suggestion_Index.md](../db/Suggestion_Index.md).

| Связь | Откуда и куда | Протокол и тип | Операция | Идемпотентность и чем обеспечена | Ошибки для повтора | Ошибки без повтора |
|---|---|---|---|---|---|---|
| 1a | Клиент → CDN | HTTPS, синхр. | `getSuggestions` | Да, естественная (чтение) | 503, 504, обрыв | 400, 401, 403 |
| 1b | Клиент → CDN | HTTPS, синхр. | `logClick` | Да, ключ идемпотентности `Idempotency-Key`; повтор → 202 без дубля | 503, 504, обрыв | 400, 409, 401 |
| 1c | Admin UI → CDN | HTTPS, синхр. | `POST /admin/delete` (`deleteSuggestion`) | Да, естественная (удаление); повтор → 200, если уже удалено, или 404, если не найдено; состояние не меняется | 503, 504, обрыв | 400, 401, 403 |
| 2 | CDN → Edge Cache | Redis, синхр. | `GetPrefix` | Да, естественная (чтение) | Timeout, connection reset | — |
| 3 | CDN → Typeahead Service | gRPC, синхр. | `GetSuggestions` | Да, естественная (чтение) | UNAVAILABLE, DEADLINE_EXCEEDED | INVALID_ARGUMENT, NOT_FOUND |
| 4 | Typeahead Service → Edge Cache | Redis, синхр. | `SetPrefix` | Да, запись конечного состояния; повтор безопасен | Timeout | — |
| 5 | Typeahead Service → Suggestion Index | HTTP, синхр. | `Search` | Да, естественная (чтение) | 503, 429 | 400, 404 |
| 6 | CDN → Click Logger | gRPC, синхр. | `LogClick` | Да при `Idempotency-Key`: повтор → 202, событие не дублируется; без ключа — нет | UNAVAILABLE, DEADLINE_EXCEEDED | INVALID_ARGUMENT, ALREADY_EXISTS |
| 7 | Click Logger → Kafka | Kafka, асинхр. | `publishClickEvent` | Нет (at-least-once); идемпотентный продюсер Kafka предотвращает дубли при ретраях продюсера | NOT_LEADER, TIMEOUT | Сериализация, размер > max.message.bytes |
| 8 | Kafka → Click Consumer | Kafka, асинхр. | `consumeClickEvent` | Нет (консьюмер читает сам; повтор не применим — offset commit) | — | — |
| 9 | Click Consumer → Analytics Store | SQL, синхр. | `insertClick` | Да, дедупликация по `event_id`: `ReplacingMergeTree(clicked_at) ORDER BY (event_id)` + `FINAL` | 503, 504, timeout | 400, 401 |
| 10 | CDN → Admin Service | HTTP, синхр. | `deleteSuggestion` | Да, естественная (удаление); повтор → 200/404 | 503, 504 | 400, 401, 403, 404 |
| 11 | Admin Service → Suggestion Index | HTTP, синхр. | `DeleteDocument` | Да, естественная (удаление); повтор → 404, состояние не меняется | 503, 504 | 400, 404 |
| 12 | Admin Service → Edge Cache | Redis, синхр. | `DelPrefix` | Да, естественная (удаление) | Timeout | — |
| 13 | Admin UI → Auth Provider | OIDC/HTTPS, синхр. | `authenticate` | Да, естественная (получение токена) | 503, 504 | 401, 400 |
| 14 | Reindex Worker → Analytics Store | SQL (ClickHouse), синхр. (фон) | `readAggregates` | Да, естественная (чтение) | 503, timeout | 400 |
| 15 | Reindex Worker → Suggestion Index | HTTP, асинхр. (фон) | `BulkReindex` | Да, upsert по `_id` | 503, 429, 504 | 400 |
| 16 | Admin Service → Auth Provider | OIDC/HTTPS, синхр. | `validateToken` | Да, естественная (чтение) | 503, 504 | 401, 403 |

## 5. Нагрузка между контейнерами (LOAD и TRAFFIC)

### LOAD

| Связь | Средний RPS: расчёт | Пиковый RPS: расчёт | Что учтено |
|---|---|---|---|
| 1a | 115 740 | 347 000 | S1 (100%) |
| 1b | 11 574 | 34 700 | S2 = 10% S1 |
| 1c | 0.0116 | 0.0347 | S3 = 1000/86400, пик ×3 |
| 2 | 115 740 | 347 000 | S1 (100%, чтение кэша) |
| 3 | 115 740 × 0.1 = 11 574 | 347 000 × 0.1 = 34 700 | S1 промах кэша (10%) |
| 4 | 11 574 | 34 700 | S1 промах кэша (10%), запись после ответа |
| 5 | 11 574 | 34 700 | S1 промах кэша (10%) |
| 6 | 11 574 | 34 700 | S2 (100%) |
| 7 | 11 574 | 34 700 | S2 (100%) |
| 8 | 11 574 | 34 700 | S2 (100%) |
| 9 | 11 574 | 34 700 | S2 (100%) |
| 10 | 0.0116 | 0.0347 | S3 (100%) |
| 11 | 0.0116 | 0.0347 | S3 (100%) |
| 12 | 0.0116 | 0.0347 | S3 (100%) |
| 13 | 0.0116 | 0.0347 | S3 (100%, логин) |
| 14 | 1/3600 ≈ 0.000278 | 0.000278 | Фон: 1 запуск/час |
| 15 | 0.000278 | 0.000278 | Фон: 1 bulk/час |
| 16 | 0.0116 | 0.0347 | S3 (100%, проверка токена) |

**Проверка сходимости:** сумма входных RPS = R(1a) + R(1b) + R(1c) + R(13) = 115 740 + 11 574 + 0.0116 + 0.0116 = 127 314,012. Вызовы за шлюзом: 2 (кэш, 100% S1) = 115 740; 6 (S2) = 11 574; 10 (S3) = 0.0116. Связь 3 — вложенная внутри S1 (промах): 11 574; связь 4 — запись после ответа, 10% S1; связь 5 — вложенная в 3. Сумма 2 + 6 + 10 = 115 740 + 11 574 + 0.0116 = 127 314,0116, что равно сумме входных RPS с точностью до округления. Связь 13 — отдельный вход от Admin UI, не через CDN, поэтому входит в сумму входных RPS, но не в сумму вызовов за шлюзом. Допущение: 1 входной запрос сценария = 1 вызов по связи 1a/1b/1c; за шлюзом — 1 вызов на запрос (2, 6, 10) плюс вложенные (3, 4, 5).

### TRAFFIC

| Связь | Размер сообщения | Откуда размер | Средний, МБ/с | Пиковый, МБ/с |
|---|---|---|---|---|
| 1a | 0.2 + 2.0 = 2.2 КБ | Допущение (поля q, maxItems 10) | 115 740 × 2.2 / 1000 = 254.6 | 347 000 × 2.2 / 1000 = 763.4 |
| 1b | 0.5 + 0.1 = 0.6 КБ | Допущение (поля logClick) | 11 574 × 0.6 / 1000 = 6.9 | 34 700 × 0.6 / 1000 = 20.8 |
| 1c | 0.3 + 0.1 = 0.4 КБ | Допущение (DELETE /v1/suggest/{id}) | 0.0116 × 0.4 / 1000 ≈ 0.000005 | 0.0347 × 0.4 / 1000 ≈ 0.000014 |
| 2 | 0.2 + 2.0 = 2.2 КБ | Допущение (запрос + ответ из кэша) | 115 740 × 2.2 / 1000 = 254.6 | 347 000 × 2.2 / 1000 = 763.4 |
| 3 | 2.2 КБ | Допущение (gRPC GetSuggestions) | 11 574 × 2.2 / 1000 = 25.5 | 34 700 × 2.2 / 1000 = 76.3 |
| 4 | 2.0 КБ | Допущение (SET значения) | 11 574 × 2.0 / 1000 = 23.1 | 34 700 × 2.0 / 1000 = 69.4 |
| 5 | 2.2 КБ | Допущение (Search запрос + ответ) | 11 574 × 2.2 / 1000 = 25.5 | 34 700 × 2.2 / 1000 = 76.3 |
| 6 | 0.6 КБ | Допущение (gRPC LogClick) | 11 574 × 0.6 / 1000 = 6.9 | 34 700 × 0.6 / 1000 = 20.8 |
| 7 | 0.5 КБ | ClickEvent.schema.json | 11 574 × 0.5 / 1000 = 5.8 | 34 700 × 0.5 / 1000 = 17.4 |
| 8 | 0.5 КБ | то же | 5.8 | 17.4 |
| 9 | 0.5 КБ | то же | 5.8 | 17.4 |
| 10 | 0.4 КБ | Допущение (DELETE + ответ) | ≈ 0.000005 | ≈ 0.000014 |
| 11 | 0.1 КБ | Допущение (DELETE) | ≈ 0.000001 | ≈ 0.000003 |
| 12 | 0.1 КБ | Допущение (DEL) | ≈ 0.000001 | ≈ 0.000003 |
| 13 | 1.0 КБ | Допущение (OIDC token) | ≈ 0.000012 | ≈ 0.000035 |
| 14 | 10 КБ | Допущение (SELECT агрегаты) | 0.000278 × 10 / 1000 ≈ 0.000003 | то же |
| 15 | 100 КБ | Допущение (bulk) | 0.000278 × 100 / 1000 ≈ 0.000028 | то же |
| 16 | 0.5 КБ | Допущение (introspection) | ≈ 0.000006 | ≈ 0.000017 |

## 6. Бюджет задержки (BUDGET)

### S1 (p99 < 100 мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
|---|---|---|---|
| 1a (Клиент → CDN) | Последовательно | 1 попытка, t = 15 мс | 15 мс |
| 2 (CDN → Cache) | Последовательно | 1 попытка, t = 5 мс | 5 мс |
| 3 (CDN → Typeahead) | Последовательно | 2 попытки × 35 мс + 5 мс пауза = 75 мс | 75 мс |
| 3.1 (вложенно: 5 Typeahead → Index) | Последовательно | 1 попытка, t = 20 мс | 20 мс |
| 3.2 (вложенно: своя работа Typeahead) | Своя работа | — | 10 мс |
| 3.3 (вложенно: 4 SET, после ответа) | После ответа | 1 попытка, t = 5 мс | 5 мс |
| **Итого** | | 15 + 5 + 75 = 95 мс | **95 мс ≤ 100 мс** |

> Таймаут попытки связи 3 (35 мс) ≥ вложенные 20 + 10 = 30 мс + запас. Время с повторами 2 × 35 + 5 = 75 мс ≤ бюджета связи 3. Связь 4 — после ответа, без повторов.

### S2 (p99 < 300 мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
|---|---|---|---|
| 1b (Клиент → CDN) | Последовательно | 1 попытка, t = 20 мс | 20 мс |
| 6 (CDN → Click Logger) | Последовательно | 2 попытки × 50 мс + 20 мс = 120 мс; связь идемпотентна по `Idempotency-Key`, повторы разрешены | 120 мс |
| **Итого на ответ** | | 20 + 120 = 140 мс | **140 мс ≤ 300 мс** |
| 7 (Logger → Kafka, после ответа) | После ответа | 1 попытка продюсера, t = 100 мс; клиентских повторов нет, повторы на уровне продюсера Kafka (`enable.idempotence=true`) | 100 мс (RPO ≤ 1 мин) |
| 8+9 (Consumer → ClickHouse, после ответа) | После ответа | 3 попытки × 200 мс + 2×100 мс = 800 мс; INSERT идемпотентен по `event_id` | 800 мс (RPO ≤ 1 мин) |

> Связь 6 идемпотентна по `Idempotency-Key`: повтор с тем же ключом возвращает 202 без дубля события, поэтому 2 попытки разрешены. Связь 7 — at-least-once, но идемпотентный продюсер Kafka предотвращает дубли при ретраях продюсера; клиентских повторов нет, в BUDGET указана 1 попытка продюсера. Связь 9 идемпотентна по `event_id` (дедупликация `ReplacingMergeTree(clicked_at) ORDER BY (event_id)` + `FINAL`), поэтому 3 попытки разрешены.

### S3 (p99 < 1000 мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
|---|---|---|---|
| 13 (Admin UI → Auth) | Параллельно с 1c | 1 попытка, t = 200 мс | 200 мс |
| 1c (Admin UI → CDN) | Параллельно с 13 | 1 попытка, t = 20 мс | 20 мс |
| 10 (CDN → Admin Service) | Последовательно | 2 попытки × 320 мс + 60 мс = 700 мс | 700 мс |
| 16 (Admin Service → Auth) | Последовательно | 2 попытки × 100 мс + 50 мс = 250 мс | 250 мс |
| 10.1 (вложенно: 11 DeleteDocument) | Параллельно | 1 попытка, t = 180 мс | 180 мс |
| 10.2 (вложенно: 12 DelPrefix) | Параллельно | 1 попытка, t = 180 мс | 180 мс |
| 10.3 (своя работа Admin) | Своя работа | — | 80 мс |
| **Итого** | | max(200, 20) + 250 + 700 = 950 мс | **950 мс ≤ 1000 мс** |

> Таймаут попытки связи 10 (320 мс) ≥ max(180, 180) + 80 = 260 мс + запас 60 мс; время с повторами 2 × 320 + 60 = 700 мс ≤ бюджета связи 10.

### Фон (RTO ≤ 15 мин)

| Участок | Тип | Таймаут и повторы | Бюджет |
|---|---|---|---|
| 14 (Reindex Worker → Analytics Store) | Фон | 3 попытки × 2 мин | 6 мин |
| 15 (Reindex Worker → Index) | Фон | 3 попытки × 2 мин + паузы | 6 мин |
| Верификация | Своя работа | — | 3 мин |
| **Итого** | | | **15 мин (900 000 мс)** |

## 7. SLO и бюджет ошибок

Окно — скользящие 30 суток (43 200 минут).

| НФТ из ДЗ#1 | Хорошее событие или состояние | SLO и окно | Бюджет ошибок |
|---|---|---|---|
| p99 < 100 мс (S1) | `getSuggestions` < 100 мс; видно в CDN-логах и `http_request_duration_seconds` | ≥99% < 100 мс за 30 суток | 1% от 3.0×10^11 = 3.0×10^9 медленных запросов/мес |
| Доступность 99.99% (S1) | Ответ без 5xx на точке входа | ≥99.99% за 30 суток | 0.01% = 100 на 1 млн; 43 200 × 0.0001 = 4.32 мин/мес при равномерном трафике (допущение) |
| p99 < 300 мс (S2) | `logClick` < 300 мс | ≥99% < 300 мс за 30 суток | 1% от 3.0×10^10 = 3.0×10^8 запросов/мес |
| RPO ≤ 1 мин (клики) | Клик сохранён в ClickHouse < 1 мин | ≥99.9% кликов < 1 мин за 30 суток | 0.1% от 3.0×10^10 = 3.0×10^7 кликов/мес |
| RTO ≤ 15 мин (индекс) | Индекс восстановлен < 15 мин; тест переключения/пересборки | Условие: при отказе зоны или плановой пересборке RTO ≤ 15 мин; проверка ежемесячно | 0 (строгое; границы: только при отказе одной зоны или плановой пересборке) |
| Доступность 99.9% (S3) | `deleteSuggestion` без 5xx | ≥99.9% за 30 суток | 0.1% от 30 000 = 30 операций/мес; 43 200 × 0.001 = 43.2 мин/мес |
| p99 < 1000 мс (S3) | Модерация < 1000 мс | ≥99% < 1000 мс за 30 суток | 1% от 30 000 = 300 операций/мес |
| Геораспределённость (RPO региона ≤ 5 мин для кэша) | Кэш региона обновлён ≤ 5 мин; `cache_index_lag_seconds` + еженедельный аудит | ≥99% времени за 30 суток | 1% времени = 7.2 ч/мес |
| Уникальность/размещение данных | Данные только в разрешённом регионе; аудит | 100%; аудит ежемесячно | 0 (строгое; границы: все хранилища и кэши) |

> p50/p95 из ДЗ#1 — диагностические цели, не SLO; используются для раннего предупреждения.

## 8. Перечень метрик и источников (METRICS)

| Контейнер | Что измеряем и зачем | Метрика | Источник | SLO |
|---|---|---|---|---|
| Клиент | Время до ответа, ошибки сети | `web_vitals_ttfb`, `fetch_duration` | RUM | p99 S1 (косвенно) |
| CDN / Edge Gateway | 5xx, задержка, RPS | `edge_http_requests_total`, `edge_request_duration_seconds` | Прокси (Envoy) | 99.99%, p99 S1 |
| Edge Cache | Попадания/промахи, latency, лаг | `redis_keyspace_hits_total`, `redis_command_duration_seconds`, `cache_index_lag_seconds` | Экспортер (Redis) | Диагностика; геораспределённость |
| Typeahead Service | Время обработки, CPU throttling | `grpc_server_handling_seconds`, `container_cpu_cfs_throttled_seconds_total` | Приложение (Go), cAdvisor | p99 < 100 мс |
| Suggestion Index | Задержка поиска, пересборка | `elasticsearch_search_latency_seconds`, `reindex_duration_seconds` | Экспортер (Elastic) | p99 S1, RTO < 15 мин |
| Click Logger | RPS, задержка, ошибки | `click_logger_request_duration_seconds`, `click_logger_requests_total` | Приложение (Go) | p99 < 300 мс (S2) |
| Kafka | Лаг, ошибки продюсера | `kafka_consumergroup_lag`, `kafka_producer_record_error_rate` | Экспортер (Kafka) | RPO ≤ 1 мин |
| Click Consumer | Ошибки записи, лаг | `db_insert_errors_total`, `consumer_processing_seconds` | Приложение (Go) | RPO ≤ 1 мин |
| Analytics Store | Задержка вставки, размер | `clickhouse_insert_latency`, `clickhouse_query_duration_ms`, `clickhouse_merge_tree_parts` | Экспортер (ClickHouse) | RPO ≤ 1 мин |
| Admin Service | 5xx, задержка | `admin_service_http_requests_total{status="5xx"}`, `admin_service_request_duration_seconds` | Приложение (Go) | 99.9%, p99 < 1000 мс (S3) |
| Admin UI | Время загрузки | `admin_ui_page_load_seconds` | RUM | p99 S3 (косвенно) |
| Auth Provider | Доступность, задержка | `oidc_token_validation_duration_seconds`, `oidc_provider_availability` | API провайдера / прокси | 99.9% (S3) |
| Reindex Worker | Длительность, ошибки | `reindex_job_duration_seconds`, `reindex_job_errors_total` | Приложение (Go) | RTO ≤ 15 мин |
| Prometheus / cAdvisor | Метрики контейнеров | `container_memory_usage_bytes`, `container_cpu_usage_seconds_total` | Экспортер (cAdvisor) | Диагностика |
| Тест восстановления индекса | RTO ≤ 15 мин | Проверка переключения/пересборки | ежемесячно | RTO ≤ 15 мин |
| Аудит конфигурации региона | Геораспределённость | Проверка конфигурации региона | еженедельно | Геораспределённость |
| Аудит размещения данных | Уникальность/регион | Проверка конфигурации хранилищ | ежемесячно | Уникальность/размещение |
