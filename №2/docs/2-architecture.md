# ДЗ#2. Контейнерная схема, контракты и расчёт нагрузки

## 1. Допущения, изменения и расчёт нагрузки относительно ДЗ#1

В ДЗ#1 был рассчитан только главный сценарий S1. Для ДЗ#2 добавлены расчёты S2, S3, доли кэша и размеров сообщений.

### 1.1. Сценарий S1 (из ДЗ#1)

- 100M DAU × 10 сессий × 10 символов = 10 млрд запросов/сутки.
- Средний RPS: \(10\,000\,000\,000 / 86\,400 \approx 115\,740\).
- Пиковый RPS: \(115\,740 \times 3 \approx 347\,000\).
- Месячный объём: \(115\,740 \times 2\,592\,000 \approx 3.0\times10^{11}\) запросов.

### 1.2. Сценарий S2 (клик по подсказке)

Допущение: 1 клик на 10 показов подсказок, т.е. **S2 = 10% от S1**.

- Средний RPS: \(115\,740 \times 0.1 = 11\,574\).
- Пиковый RPS: \(347\,000 \times 0.1 = 34\,700\).
- Месячный объём: \(11\,574 \times 2\,592\,000 \approx 3.0\times10^{10}\) кликов.

### 1.3. Сценарий S3 (модерация)

Допущение: 1000 операций модерации в сутки, коэффициент пика ×3.

- Средний RPS: \(1000 / 86\,400 \approx 0.0116\).
- Пиковый RPS: \(0.0116 \times 3 \approx 0.0347\).
- Месячный объём: \(1000 \times 30 = 30\,000\) операций.

### 1.4. Доля попаданий в Edge Cache

- \(h = 0.9\) (90% запросов S1 обслуживаются из кэша).
- Промахи: \(1 - h = 0.1\) (10% идут в Typeahead Service и Suggestion Index).
- Запись в кэш (связь 4) выполняется **только при промахе**, т.е. на 10% запросов S1.
- Чтение кэша (связь 2) выполняется на 100% запросов S1.

### 1.5. Размеры сообщений

| Сценарий | Запрос | Ответ |
|---|---|---|
| S1 (префикс → топ-10) | 0.2 КБ | 2.0 КБ |
| S2 (клик) | 0.5 КБ | 0.1 КБ |
| S3 (модерация) | 0.3 КБ | 0.1 КБ |
| Событие ClickEvent | 0.5 КБ | — |

### 1.6. Объёмы хранилищ

- Suggestion Index: ~100 ГБ.
- Analytics Store: ~4.5 ТБ (3 месяца кликов со сжатием ClickHouse).
- Edge Cache: ~10 ГБ (топ-10 по префиксам и регионам, TTL 300 с).

### 1.7. Архитектурные решения

1. Клики (S2) идут через тот же CDN, что и S1, для геораспределённости.
2. Пересборка индекса выполняется фоновым контейнером **Reindex Worker** (требование RTO \(\le\) 15 мин из ДЗ#1): связь 14 — Analytics Store → Reindex Worker, связь 15 — Reindex Worker → Suggestion Index.
3. Модерация (S3) не использует Kafka из-за низкой нагрузки; обновление идёт синхронно в индекс и кэш.
4. Click Logger и Click Consumer разделены для независимого масштабирования и изоляции SLO.
5. Для связи 3 (CDN \(\to\) Typeahead Service) и связи 6 (CDN \(\to\) Click Logger) используется **gRPC** для снижения накладных расходов.
6. Связь 13 — Admin UI \(\to\) Auth Provider (получение токена); связь 16 — Admin Service \(\to\) Auth Provider (проверка токена). Нумерация уникальна: 1a, 1b, 2–16.

## 2. Схема С4 уровня 2

Полная схема сгенерирована в Structurizr. Скриншот схемы:

![Схема контейнеров](Containers.png)

**Основные контейнеры:** CDN / Edge Gateway (Envoy/Nginx), Edge Cache (Redis), Typeahead Service (Go, gRPC + HTTP), Suggestion Index (Elasticsearch), Click Logger (Go, gRPC + HTTP), Kafka, Click Consumer (Go), Analytics Store (ClickHouse), Admin Service (Go, HTTP), Admin UI (React), Auth Provider (OIDC, внешняя система), Reindex Worker (Go). Точки измерения метрик (Prometheus, cAdvisor, экспортеры, RUM, API провайдера) отмечены на схеме.

**Пронумерованные связи:**

| № | Откуда | Куда | Протокол | Тип | Назначение |
|---|---|---|---|---|---|
| 1a | Клиент | CDN | HTTPS | синхр. | GET /suggest (S1) |
| 1b | Клиент | CDN | HTTPS | синхр. | POST /click (S2) |
| 2 | CDN | Edge Cache | Redis | синхр. | `GetPrefix` (S1) |
| 3 | CDN | Typeahead Service | gRPC | синхр. | `GetSuggestions` (S1, промах) |
| 4 | Typeahead Service | Edge Cache | Redis | синхр. | `SetPrefix` (S1, после ответа) |
| 5 | Typeahead Service | Suggestion Index | HTTP | синхр. | `Search` (S1, промах) |
| 6 | CDN | Click Logger | gRPC | синхр. | `LogClick` (S2) |
| 7 | Click Logger | Kafka | Kafka (AsyncAPI) | асинхр. | `publishClickEvent` (S2, после ответа) |
| 8 | Kafka | Click Consumer | Kafka | асинхр. | `consumeClickEvent` (S2, после ответа) |
| 9 | Click Consumer | Analytics Store | SQL | синхр. | `insertClick` (S2, после ответа) |
| 10 | CDN | Admin Service | HTTP | синхр. | `deleteSuggestion` (S3) |
| 11 | Admin Service | Suggestion Index | HTTP | синхр. | `DeleteDocument` (S3) |
| 12 | Admin Service | Edge Cache | Redis | синхр. | `DelPrefix` (S3) |
| 13 | Admin UI | Auth Provider | OIDC/HTTPS | синхр. | `authenticate` (S3) |
| 14 | Analytics Store | Reindex Worker | SQL (ClickHouse) | асинхр. (фон) | `readAggregates` |
| 15 | Reindex Worker | Suggestion Index | HTTP | асинхр. (фон) | `BulkReindex` |
| 16 | Admin Service | Auth Provider | OIDC/HTTPS | синхр. | `validateToken` (S3) |

> Все номера уникальны. Связь 3 идёт **CDN \(\to\) Typeahead Service** (не Redis \(\to\) сервис). Связь 14 — Analytics Store \(\to\) Reindex Worker, связь 15 — Reindex Worker \(\to\) Suggestion Index. Протоколы 3 и 6 — **gRPC** и на схеме, и в отчёте.

## 3. Трассировка сценариев

### Сценарий S1 (Ввод и подсказки, промах кэша)

| Шаг | Связь | Операция | Данные |
| :--- | :--- | :--- | :--- |
| 1 | 1a | `getSuggestions` (GET /suggest, HTTPS) | Префикс отправлен |
| 2 | 2 | `GetPrefix` (`GET prefix:{region}:{prefix}`) | Кэш пуст (промах) |
| 3 | 3 | `GetSuggestions` (gRPC) | Передача префикса в Typeahead Service |
| 4 | 5 | `Search` (GET /suggest/_search) | Найдено топ-10 подсказок |
| 5 | — | Ответ 200 OK | Клиент получил подсказки |
| 6 (после ответа) | 4 | `SetPrefix` (`SET ... EX 300`) | Запись в кэш |

При попадании (доля \(h=0.9\)) шаги 3–6 пропускаются, ответ из кэша на шаге 2.

### Сценарий S2 (Клик по подсказке)

| Шаг | Связь | Операция | Данные |
| :--- | :--- | :--- | :--- |
| 1 | 1b | `logClick` (POST /click, HTTPS) | `Idempotency-Key`, `suggestion_id`, `position`, `timestamp` |
| 2 | 6 | `LogClick` (gRPC) | Передача в Click Logger (с `Idempotency-Key`) |
| 3 | — | Ответ 202 Accepted | Клиент не ждёт записи в БД |
| 4 (после ответа) | 7 | `publishClickEvent` | Асинхронно в Kafka |
| 5 (после ответа) | 8 | `consumeClickEvent` | Чтение из Kafka |
| 6 (после ответа) | 9 | `insertClick` (INSERT INTO clicks) | Запись в ClickHouse (дедуп по `event_id`) |

### Сценарий S3 (Модерация)

| Шаг | Связь | Операция | Данные |
| :--- | :--- | :--- | :--- |
| 1 | 13 | `authenticate` (OIDC) | Токен модератора получен (Admin UI) |
| 2 | 1b | `POST /admin/delete` (HTTPS) | Запрос на удаление (через CDN) |
| 3 | 16 | `validateToken` (OIDC introspection) | Токен проверен |
| 4 | 10 | `deleteSuggestion` (DELETE /v1/suggest/{id}) | Передача в Admin Service |
| 5 (параллельно) | 11 | `DeleteDocument` (DELETE /suggest/_doc/{id}) | Удаление из Suggestion Index |
| 5 (параллельно) | 12 | `DelPrefix` (`DEL prefix:{region}:{prefix}`) | Инвалидация кэша |
| 6 | — | Ответ 200 OK | Модератору |

### Фон. Пересборка индекса (RTO \(\le\) 15 мин)

| Шаг | Связь | Операция | Данные |
| :--- | :--- | :--- | :--- |
| 1 | 14 | `readAggregates` (SELECT агрегаты) | Агрегаты за сутки из ClickHouse |
| 2 | 15 | `BulkReindex` (POST /_bulk) | Bulk-запись в Suggestion Index |
| 3 | — | Верификация | Сверка count/checksum |

## 4. Контракты

Спецификации и файлы хранилищ лежат в каталогах `api/`, `events/`, `db/`:

- `typeahead-service.openapi.yaml` — HTTP API Typeahead (`getSuggestions`, `x-scenarios: [S1]`)
- `typeahead-service.proto` — gRPC API Typeahead (`GetSuggestions`, `// scenarios: S1`)
- `click-logger-service.openapi.yaml` — HTTP API Click Logger (`logClick`, `x-scenarios: [S2]`)
- `click-logger-service.proto` — gRPC API Click Logger (`LogClick`, `// scenarios: S2`)
- `admin-service.openapi.yaml` — HTTP API Admin Service (`deleteSuggestion`, `x-scenarios: [S3]`)
- `click-events.asyncapi.yaml` — топик `click-events` (`publishClickEvent`, `x-scenarios: [S2]`)
- `ClickEvent.schema.json` — JSON-схема события
- `Analytics_Store.sql` — таблица `clicks` на `ReplacingMergeTree(clicked_at) ORDER BY (event_id)`; запросы INSERT/SELECT
- `Edge_Cache.md` — `GET`/`SET`/`DEL`, формат ключей `prefix:{region}:{prefix}`
- `Suggestion_Index.md` — `Search`, `DeleteDocument`, `BulkReindex`

| Связь | Откуда и куда | Протокол и тип | Операция | Идемпотентность и чем обеспечена | Ошибки для повтора | Ошибки без повтора |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 1a | Клиент \(\to\) CDN | HTTPS, синхр. | `getSuggestions` (GET /suggest) | Да, естественная (чтение) | 503, 504, обрыв | 400, 401, 403 |
| 1b | Клиент \(\to\) CDN | HTTPS, синхр. | `logClick` (POST /click) | Да, ключ идемпотентности `Idempotency-Key`; повтор с тем же ключом \(\to\) 202 без дубля | 503, 504, обрыв | 400, 409, 401 |
| 2 | CDN \(\to\) Edge Cache | Redis, синхр. | `GetPrefix` (`GET prefix:{region}:{prefix}`) | Да, естественная (чтение) | Timeout, connection reset | — |
| 3 | CDN \(\to\) Typeahead Service | gRPC, синхр. | `GetSuggestions` | Да, естественная (чтение) | UNAVAILABLE, DEADLINE_EXCEEDED | INVALID_ARGUMENT, NOT_FOUND |
| 4 | Typeahead Service \(\to\) Edge Cache | Redis, синхр. | `SetPrefix` (`SET ... EX 300`) | Да, запись конечного состояния; повтор безопасен | Timeout | — |
| 5 | Typeahead Service \(\to\) Suggestion Index | HTTP, синхр. | `Search` (GET /suggest/_search) | Да, естественная (чтение) | 503, 429 | 400, 404 |
| 6 | CDN \(\to\) Click Logger | gRPC, синхр. | `LogClick` | Да при `Idempotency-Key`: повтор с тем же ключом \(\to\) 202, событие не дублируется; без ключа — нет | UNAVAILABLE, DEADLINE_EXCEEDED | INVALID_ARGUMENT, ALREADY_EXISTS |
| 7 | Click Logger \(\to\) Kafka | Kafka (AsyncAPI), асинхр. | `publishClickEvent` | Нет (at-least-once); идемпотентный продюсер Kafka (`enable.idempotence=true`) предотвращает дубли при ретраях продюсера | Retriable broker errors (NOT_LEADER, TIMEOUT) — ретрай продюсера | Сериализация, размер > max.message.bytes |
| 8 | Kafka \(\to\) Click Consumer | Kafka, асинхр. | `consumeClickEvent` | Нет (консьюмер читает сам; повтор не применим — offset commit) | — (ребаланс, повтор чтения) | — |
| 9 | Click Consumer \(\to\) Analytics Store | SQL, синхр. | `insertClick` (INSERT INTO clicks) | Да, дедупликация по `event_id`: `ReplacingMergeTree(clicked_at) ORDER BY (event_id)` + `FINAL` при чтении | 503, 504, timeout | 400, 401 |
| 10 | CDN \(\to\) Admin Service | HTTP, синхр. | `deleteSuggestion` (DELETE /v1/suggest/{id}) | Да, естественная (удаление); повтор \(\to\) 200/404, состояние не меняется | 503, 504 | 400, 401, 403, 404 |
| 11 | Admin Service \(\to\) Suggestion Index | HTTP, синхр. | `DeleteDocument` (DELETE /suggest/_doc/{id}) | Да, естественная (удаление); повтор \(\to\) 404, состояние не меняется | 503, 504 | 400, 404 |
| 12 | Admin Service \(\to\) Edge Cache | Redis, синхр. | `DelPrefix` (`DEL prefix:{region}:{prefix}`) | Да, естественная (удаление) | Timeout | — |
| 13 | Admin UI \(\to\) Auth Provider | OIDC/HTTPS, синхр. | `authenticate` | Да, естественная (получение токена) | 503, 504 | 401, 400 |
| 14 | Analytics Store \(\to\) Reindex Worker | SQL (ClickHouse), асинхр. (фон) | `readAggregates` (SELECT агрегаты) | Да, естественная (чтение) | 503, timeout — ретрай фонового задания | 400 |
| 15 | Reindex Worker \(\to\) Suggestion Index | HTTP, асинхр. (фон) | `BulkReindex` (POST /_bulk) | Да, запись конечного состояния (idempotent upsert по `_id`) | 503, 429, 504 | 400 |
| 16 | Admin Service \(\to\) Auth Provider | OIDC/HTTPS, синхр. | `validateToken` (introspection) | Да, естественная (чтение) | 503, 504 | 401, 403 |

## 5. Нагрузка между контейнерами

*Средний RPS S1 = 115 740, Пиковый RPS S1 = 347 000 (из ДЗ#1).*

### LOAD

| Связь | Средний RPS: расчёт | Пиковый RPS: расчёт | Что учтено |
| :--- | :--- | :--- | :--- |
| 1a | 115 740 | 347 000 | S1 (100%) |
| 1b | 11 574 | 34 700 | S2 = 10% S1 |
| 2 | 115 740 | 347 000 | S1 (100%, чтение кэша) |
| 3 | \(115\,740 \times 0.1 = 11\,574\) | \(347\,000 \times 0.1 = 34\,700\) | S1 промах кэша (10%) |
| 4 | 11 574 | 34 700 | S1 промах кэша (10%) — запись только при промахе |
| 5 | 11 574 | 34 700 | S1 промах кэша (10%) |
| 6 | 11 574 | 34 700 | S2 (100%) |
| 7 | 11 574 | 34 700 | S2 (100%, публикация) |
| 8 | 11 574 | 34 700 | S2 (100%, чтение) |
| 9 | 11 574 | 34 700 | S2 (100%, INSERT) |
| 10 | 0.0116 | 0.0347 | S3 = 1000/86400, пик ×3 |
| 11 | 0.0116 | 0.0347 | S3 (100%) |
| 12 | 0.0116 | 0.0347 | S3 (100%) |
| 13 | 0.0116 | 0.0347 | S3 (100%, логин модератора) |
| 14 | \(1/3600 \approx 0.000278\) | 0.000278 | Фон: 1 запуск/час |
| 15 | 0.000278 | 0.000278 | Фон: 1 bulk/час |
| 16 | 0.0116 | 0.0347 | S3 (100%, проверка токена) |

> **Исправление:** связь 4 — запись в кэш только при промахе, т.е. **10%** S1, а не 90%. Чтение (связь 2) — 100% S1.

### TRAFFIC

| Связь | Размер сообщения | Откуда размер | Средний, МБ/с | Пиковый, МБ/с |
| :--- | :--- | :--- | :--- | :--- |
| 1a | 0.2 + 2.0 = 2.2 КБ | Допущение | \(115\,740 \times 2.2 / 1000 = 254.6\) | \(347\,000 \times 2.2 / 1000 = 763.4\) |
| 1b | 0.5 + 0.1 = 0.6 КБ | Допущение | \(11\,574 \times 0.6 / 1000 = 6.9\) | \(34\,700 \times 0.6 / 1000 = 20.8\) |
| 2 | 0.2 КБ | Допущение | \(115\,740 \times 0.2 / 1000 = 23.1\) | \(347\,000 \times 0.2 / 1000 = 69.4\) |
| 3 | 0.2 + 2.0 = 2.2 КБ | Допущение | \(11\,574 \times 2.2 / 1000 = 25.5\) | \(34\,700 \times 2.2 / 1000 = 76.3\) |
| 4 | 2.0 КБ | Допущение | \(11\,574 \times 2.0 / 1000 = 23.1\) | \(34\,700 \times 2.0 / 1000 = 69.4\) |
| 5 | 2.2 КБ | Допущение | \(11\,574 \times 2.2 / 1000 = 25.5\) | \(34\,700 \times 2.2 / 1000 = 76.3\) |
| 6 | 0.5 + 0.1 = 0.6 КБ | Допущение | \(11\,574 \times 0.6 / 1000 = 6.9\) | \(34\,700 \times 0.6 / 1000 = 20.8\) |
| 7 | 0.5 КБ | `ClickEvent.schema.json` | \(11\,574 \times 0.5 / 1000 = 5.8\) | \(34\,700 \times 0.5 / 1000 = 17.4\) |
| 8 | 0.5 КБ | то же | 5.8 | 17.4 |
| 9 | 0.5 КБ | то же | 5.8 | 17.4 |
| 10 | 0.3 + 0.1 = 0.4 КБ | Допущение | \(0.0116 \times 0.4 / 1000 \approx 0.000005\) | \(0.0347 \times 0.4 / 1000 \approx 0.000014\) |
| 11 | 0.1 КБ | Допущение | ≈ 0.000001 | ≈ 0.000003 |
| 12 | 0.1 КБ | Допущение | ≈ 0.000001 | ≈ 0.000003 |
| 13 | 1.0 КБ | Допущение | ≈ 0.000012 | ≈ 0.000035 |
| 14 | 10 КБ | Допущение | \(0.000278 \times 10 / 1000 \approx 0.000003\) | то же |
| 15 | 100 КБ | Допущение | \(0.000278 \times 100 / 1000 \approx 0.000028\) | то же |
| 16 | 0.5 КБ | Допущение | ≈ 0.000006 | ≈ 0.000017 |

## 6. Бюджет задержки (BUDGET)

### Сценарий S1 (\(p99 < 100\) мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
| :--- | :--- | :--- | :--- |
| 1a (Клиент \(\to\) CDN) | Последовательно | 1 попытка, \(t=15\) мс | 15 мс |
| 2 (CDN \(\to\) Cache) | Последовательно | 1 попытка, \(t=5\) мс | 5 мс |
| 3 (CDN \(\to\) Typeahead) | Последовательно | 2 попытки × 20 мс + 5 мс пауза = 45 мс | 45 мс |
| 3.1 (вложенно: Typeahead \(\to\) Index, связь 5) | Последовательно | 1 попытка, \(t=20\) мс | 20 мс |
| 3.2 (вложенно: своя работа Typeahead) | Своя работа | — | 10 мс |
| 3.3 (вложенно: Typeahead \(\to\) Cache SET, связь 4, после ответа) | После ответа | 1 попытка, \(t=5\) мс | 5 мс |
| **Итого на путь ответа** | | \(15 + 5 + 45 = 65\) мс | **65 мс \(\le\) 100 мс** |

> Таймаут связи 3 (45 мс) \(\ge\) сумма вложенных (20 + 10 = 30 мс) + запас. Связь 4 — после ответа, таймаут 5 мс, без повторов (SET идемпотентен, TTL обеспечивает свежесть).

### Сценарий S2 (\(p99 < 300\) мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
| :--- | :--- | :--- | :--- |
| 1b (Клиент \(\to\) CDN) | Последовательно | 1 попытка, \(t=20\) мс | 20 мс |
| 6 (CDN \(\to\) Click Logger) | Последовательно | 2 попытки × 50 мс + 20 мс пауза = 120 мс (идемпотентна по `Idempotency-Key`) | 120 мс |
| **Итого на ответ** | | \(20 + 120 = 140\) мс | **140 мс \(\le\) 300 мс** |
| 7 (Logger \(\to\) Kafka, после ответа) | После ответа | 1 попытка продюсера, \(t=100\) мс; идемпотентный продюсер, без клиентских повторов | 100 мс (SLO RPO \(\le\) 1 мин) |
| 8+9 (Consumer \(\to\) ClickHouse, после ответа) | После ответа | 3 попытки × 200 мс + 2×100 мс пауза = 800 мс (INSERT идемпотентен по `event_id`) | 800 мс (SLO RPO \(\le\) 1 мин) |

> Связь 7: повторы на уровне продюсера Kafka (`enable.idempotence`), не клиентские. Связь 9: повтор безопасен благодаря `ReplacingMergeTree` по `event_id`.

### Сценарий S3 (\(p99 < 1000\) мс)

| Участок | Тип | Таймаут и повторы | Бюджет |
| :--- | :--- | :--- | :--- |
| 13 (Admin UI \(\to\) Auth) | Параллельно с 1b | 1 попытка, \(t=200\) мс | 200 мс |
| 1b (Клиент \(\to\) CDN) | Последовательно | 1 попытка, \(t=20\) мс | 20 мс |
| 16 (Admin Service \(\to\) Auth validate) | Последовательно | 2 попытки × 100 мс + 50 мс = 250 мс | 250 мс |
| 10 (CDN \(\to\) Admin Service) | Последовательно | 2 попытки × 300 мс + 100 мс = 700 мс | 700 мс |
| 10.1 (вложенно: 11 `DeleteDocument`) | Параллельно | 1 попытка, \(t=200\) мс | 200 мс |
| 10.2 (вложенно: 12 `DelPrefix`) | Параллельно | 1 попытка, \(t=200\) мс | 200 мс |
| 10.3 (своя работа Admin) | Своя работа | — | 100 мс |
| **Итого** | | \(20 + 250 + 700\) | **970 мс \(\le\) 1000 мс** |

> Таймаут связи 10 (700 мс) \(\ge\) сумма вложенных \(\max(200,200) + 100 = 300\) мс + запас. Связь 16 — синхронная, идемпотентна (чтение), повторы разрешены.

### Пересборка индекса (RTO \(\le\) 15 мин)

| Участок | Тип | Таймаут и повторы | Бюджет |
| :--- | :--- | :--- | :--- |
| 14 (Analytics \(\to\) Reindex Worker) | Фон | 3 попытки × 2 мин | 6 мин |
| 15 (Reindex Worker \(\to\) Index bulk) | Фон | 3 попытки × 2 мин + паузы | 6 мин |
| Верификация | Своя работа | — | 3 мин |
| **Итого** | | | **15 мин (900 000 мс)** |

## 7. SLO и бюджет ошибок

| НФТ из ДЗ#1 | Хорошее событие или состояние | SLO и окно | Бюджет ошибок |
| :--- | :--- | :--- | :--- |
| p99 < 100 мс (S1) | Запрос `getSuggestions` завершён < 100 мс; видно в CDN-логах и `http_request_duration_seconds` | \(\ge\)99% запросов < 100 мс за 30 суток | 1% от \(3.0\times10^{11}\) = **\(3.0\times10^{9}\) медленных запросов/мес** |
| Доступность 99.99% (S1) | Ответ без 5xx; `edge_http_requests_total{status=~"5.."}` | \(\ge\)99.99% успешных за 30 суток | 0.01% = 100 на 1 млн; эквивалент 4.32 мин/мес при равномерном трафике (допущение) |
| p99 < 300 мс (S2) | Ответ `logClick` < 300 мс; `click_logger_request_duration_seconds` | \(\ge\)99% < 300 мс за 30 суток | 1% от \(3.0\times10^{10}\) = **\(3.0\times10^{8}\) запросов/мес** |
| RPO \(\le\) 1 мин (клики) | Клик сохранён в ClickHouse < 1 мин; `kafka_consumergroup_lag` + `clickhouse_insert_latency` | \(\ge\)99.9% кликов доставлены < 1 мин за 30 суток | 0.1% от \(3.0\times10^{10}\) = **\(3.0\times10^{7}\) кликов/мес** |
| RTO \(\le\) 15 мин (индекс) | Индекс восстановлен после сбоя < 15 мин; тест переключения/пересборки | Условие: при отказе зоны или плановой пересборке RTO \(\le\) 15 мин; проверка ежемесячно | **0** (строгое; границы: только при отказе одной зоны или плановой пересборке) |
| Доступность 99.9% (S3) | Ответ `deleteSuggestion` без 5xx; `admin_service_http_requests_total{status=~"5.."}` | \(\ge\)99.9% за 30 суток | 0.1% от 30 000 = **30 операций/мес**; эквивалент 43.2 мин/мес |
| p99 < 1000 мс (S3) | Запрос модерации < 1000 мс; `admin_service_request_duration_seconds` | \(\ge\)99% < 1000 мс за 30 суток | 1% от 30 000 = **300 операций/мес** |
| Геораспределённость (RPO региона \(\le\) 5 мин для кэша) | Кэш региона обновлён \(\le\) 5 мин после изменения; синхронизация TTL и конфигурация региона | \(\ge\)99% времени кэш соответствует индексу в пределах 5 мин; окно 30 суток | 1% времени = **7.2 ч/мес**; проверка конфигурации региона — еженедельно |
| Уникальность/размещение данных (из ДЗ#1) | Данные только в разрешённом регионе; аудит конфигурации | 100% данных в разрешённом регионе; аудит ежемесячно | **0** (строгое; границы: все хранилища и кэши) |

## 8. Перечень метрик и источников

| Контейнер | Что измеряем и зачем | Метрика | Источник | SLO |
| :--- | :--- | :--- | :--- | :--- |
| CDN / Edge Gateway | Ошибки 5xx, задержка, RPS | `edge_http_requests_total`, `edge_request_duration_seconds` | Прокси (Envoy) | 99.99%, p99 S1 |
| Edge Cache | Попадания/промахи, latency | `redis_keyspace_hits_total`, `redis_command_duration_seconds` | Экспортер (Redis) | Диагностика (влияет на нагрузку индекса) |
| Typeahead Service | Время обработки, CPU throttling | `grpc_server_handling_seconds`, `container_cpu_cfs_throttled_seconds_total` | Приложение (Go), cAdvisor | p99 < 100 мс |
| Suggestion Index | Задержка поиска, пересборка | `elasticsearch_search_latency_seconds`, `reindex_duration_seconds` | Экспортер (Elastic) | p99 S1, RTO < 15 мин |
| Click Logger | Входящий RPS, задержка, ошибки | `click_logger_request_duration_seconds` (гистограмма), `click_logger_requests_total` | Приложение (Go) | p99 < 300 мс (S2) |
| Kafka | Лаг консьюмера, ошибки продюсера | `kafka_consumergroup_lag`, `kafka_producer_record_error_rate` | Экспортер (Kafka) | RPO \(\le\) 1 мин |
| Click Consumer | Ошибки записи, лаг | `db_insert_errors_total`, `consumer_processing_seconds` | Приложение (Go) | RPO \(\le\) 1 мин |
| Analytics Store | Задержка вставки, размер | `clickhouse_query_duration_ms`, `clickhouse_merge_tree_parts` | Экспортер (ClickHouse) | RPO \(\le\) 1 мин |
| Admin Service | Ошибки 5xx, задержка | `admin_service_http_requests_total{status="5xx"}`, `admin_service_request_duration_seconds` | Приложение (Go) | 99.9%, p99 < 1000 мс (S3) |
| Admin UI | Время загрузки страницы | `admin_ui_page_load_seconds` | Приложение (frontend RUM) | p99 S3 (косвенно) |
| Auth Provider | Доступность, задержка валидации | `oidc_token_validation_duration_seconds`, `oidc_provider_availability` | API провайдера / прокси | 99.9% (S3) |
| Reindex Worker | Длительность пересборки, ошибки | `reindex_job_duration_seconds`, `reindex_job_errors_total` | Приложение (Go) | RTO \(\le\) 15 мин |
| Prometheus / cAdvisor | Сбор метрик контейнеров | `container_memory_usage_bytes`, `container_cpu_usage_seconds_total` | Экспортер (cAdvisor) | Диагностика |

**Проверки без метрики:**

- RTO \(\le\) 15 мин: ежемесячный тест переключения/пересборки (в колонке «Метрика» — «Тест восстановления индекса», «Источник» — «ежемесячно»).
- Геораспределённость: еженедельная проверка конфигурации региона (аудит).
- Уникальность/размещение данных: ежемесячный аудит конфигурации хранилищ.
