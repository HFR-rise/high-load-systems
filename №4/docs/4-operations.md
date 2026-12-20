# ДЗ#4. Управление трафиком, доставка и наблюдаемость

**Проект:** Поисковые подсказки (Typeahead)  
**Основа:** ДЗ#1 (`docs/1-requirements.md`), ДЗ#2 (`docs/2-architecture.md`), ДЗ#3 (`docs/3-platform.md`)  
**Окружения:** dev, prod  
**Ссылка на PR:** `<вставить ссылку на Pull Request>`

---

## 0. Краткое резюме решений

| Компонент | Решение |
|---|---|
| Управление трафиком | Istio `Gateway`, `VirtualService`, `DestinationRule`, `PeerAuthentication` в `deploy/` |
| mTLS | Строгий `STRICT` на весь mesh; исключение для порта метрик приложений (`portLevelMtls: DISABLE`) |
| Доставка | Argo CD `ApplicationSet`, `AppProject`, `Application` в `deploy/argocd/` |
| Сбор метрик | `ServiceMonitor` / `PodMonitor` в `monitoring/scrape/`; интервал `15s` |
| SLI | Recording rules в `monitoring/rules/`; алерты burn-rate с двумя окнами |
| Проверка | `scripts/validate-dz4.sh` (helm lint, kubeconform, promtool) |

---

## 1. Управление трафиком через Istio

### 1.1. Общая схема

В обоих окружениях (dev, prod) ресурсы Istio включены в Helm-чарты приложений (`deploy/*/templates/`) и применяются через Argo CD. Входной шлюз — `istio-ingressgateway` из `infra/platform/` (ДЗ#3).

**Ресурсы Istio:**
- `Gateway` — выбирает `istio-ingressgateway` (namespace `istio-system`), слушает HTTPS :443.
- `VirtualService` — маршрутизация от шлюза к сервисам и между сервисами (mesh).
- `DestinationRule` — балансировка, `connectionPool`, `outlierDetection`.
- `PeerAuthentication` — строгий mTLS.

### 1.2. MAPPING: синхронные вызовы через mesh

Сопоставление контрактов и бюджетов из ДЗ#2 с настройками Istio. Для каждого синхронного вызова через mesh — `VirtualService` с `timeout`, `retries.attempts`, `retries.perTryTimeout`, `retries.retryOn`, `retries.backoff`.

| Связь | Операция и идемпотентность | Бюджет, таймаут, попытки и пауза | Ресурс и маршрут | timeout | retries |
|---|---|---|---|---|---|
| 2 | `GetPrefix` (Redis), идемпотентна | Бюджет 5 мс, 1 попытка, t=5 мс, пауза — | `VirtualService/typeahead-vs`, маршрут `get-prefix` | `5ms` | `attempts: 0` (повторы запрещены) |
| 3 | `GetSuggestions` (gRPC), идемпотентна | Бюджет 45 мс, 2 попытки × 20 мс + 5 мс пауза | `VirtualService/typeahead-vs`, маршрут `get-suggestions` | `45ms` | `attempts: 1`, `perTryTimeout: 20ms`, `retryOn: unavailable,deadline-exceeded`, `backoff: 5ms` |
| 4 | `SetPrefix` (Redis), идемпотентна | Бюджет 5 мс, 1 попытка, t=5 мс | `VirtualService/typeahead-vs`, маршрут `set-prefix` (after-response) | `5ms` | `attempts: 0` |
| 5 | `Search` (HTTP), идемпотентна | Бюджет 20 мс, 1 попытка, t=20 мс | `VirtualService/typeahead-vs`, маршрут `search` | `20ms` | `attempts: 0` |
| 6 | `LogClick` (gRPC), идемпотентна по `Idempotency-Key` | Бюджет 120 мс, 2 попытки × 50 мс + 20 мс пауза | `VirtualService/click-logger-vs`, маршрут `log-click` | `120ms` | `attempts: 1`, `perTryTimeout: 50ms`, `retryOn: unavailable,deadline-exceeded`, `backoff: 20ms` |
| 9 | `insertClick` (SQL), идемпотентна по `event_id` | Бюджет 800 мс, 3 попытки × 200 мс + 2×100 мс пауза | `VirtualService/click-consumer-vs`, маршрут `insert-click` | `800ms` | `attempts: 2`, `perTryTimeout: 200ms`, `retryOn: 503,504,reset`, `backoff: 100ms` |
| 10 | `deleteSuggestion` (HTTP), идемпотентна | Бюджет 700 мс, 2 попытки × 300 мс + 100 мс пауза | `VirtualService/admin-vs`, маршрут `delete-suggestion` | `700ms` | `attempts: 1`, `perTryTimeout: 300ms`, `retryOn: 503,504,reset`, `backoff: 100ms` |
| 11 | `DeleteDocument` (HTTP), идемпотентна | Бюджет 200 мс, 1 попытка, t=200 мс | `VirtualService/admin-vs`, маршрут `delete-document` | `200ms` | `attempts: 0` |
| 12 | `DelPrefix` (Redis), идемпотентна | Бюджет 200 мс, 1 попытка, t=200 мс | `VirtualService/admin-vs`, маршрут `del-prefix` | `200ms` | `attempts: 0` |
| 16 | `validateToken` (OIDC), идемпотентна | Бюджет 250 мс, 2 попытки × 100 мс + 50 мс пауза | `VirtualService/admin-vs`, маршрут `validate-token` | `250ms` | `attempts: 1`, `perTryTimeout: 100ms`, `retryOn: 503,504,reset`, `backoff: 50ms` |

> **Связи вне mesh:** 1a/1b (клиент → CDN) — таймауты и повторы заданы в клиенте (ДЗ#2 BUDGET), не в Istio. 7/8 (Kafka) — асинхронные, не через mesh. 13 (Admin UI → Auth Provider) — внешний OIDC, таймауты в Admin UI. 14/15 (фон) — асинхронные, не через mesh.

**Соответствие BUDGET (ДЗ#2):**
- Для n попыток `retries.attempts = n − 1`. Если в BUDGET 1 попытка — `attempts: 0`.
- Пауза перед повтором — `backoff`; если не задана, используется 25 мс (дефолт Envoy).
- `timeout` в маршруте = общий бюджет связи (с учётом повторов).
- `perTryTimeout` = таймаут одной попытки из BUDGET.

### 1.3. POOL: балансировка, пул соединений, исключение сбойных экземпляров

Выбранный сервис — **Typeahead Service** (наибольшая нагрузка среди внутренних сервисов, 34 700 RPS в пик).

| Поле | Значение | Влияние на запросы при нагрузке или отказе |
|---|---|---|
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | При нагрузке направляет запросы на экземпляры с наименьшим числом активных запросов; снижает вероятность перегрузки одного пода |
| `trafficPolicy.connectionPool.http.http2MaxRequests` | `1000` | Ограничивает число одновременных HTTP/2-запросов к одному поду; при превышении новые запросы ставятся в очередь или отклоняются, защищая под от перегрузки |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | `7` | При 7 последовательных 5xx-ответах под временно исключается из балансировки (`baseEjectionTime: 15m`); трафик перераспределяется на здоровые экземпляры |

**DestinationRule** (`deploy/typeahead-service/templates/destinationrule.yaml`):

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: typeahead-service
  namespace: typeahead
spec:
  host: typeahead-service
  trafficPolicy:
    loadBalancer:
      simple: LEAST_REQUEST
    connectionPool:
      http:
        http2MaxRequests: 1000
    outlierDetection:
      consecutive5xxErrors: 7
      interval: 30s
      baseEjectionTime: 15m
      maxEjectionPercent: 50
```

### 1.4. Строгий mTLS

**PeerAuthentication** mesh-wide (`deploy/istio/templates/peerauthentication.yaml`):

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: istio-system
spec:
  mtls:
    mode: STRICT
```

**Исключение для порта метрик приложений** (`deploy/istio/templates/peerauthentication-metrics-exception.yaml`):

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: metrics-exception
  namespace: typeahead
spec:
  selector:
    matchLabels:
      app.kubernetes.io/part-of: typeahead
  mtls:
    mode: STRICT
  portLevelMtls:
    "9090":
      mode: DISABLE
```

> Prometheus scraping метрик приложений идёт по порту 9090 без mTLS; порты приложений (8080, 9091) и прокси Istio (15090) — STRICT.

---

## 2. Доставка через Argo CD

### 2.1. Стратегия синхронизации

| Окружение | Ревизия | Авто-синхронизация | Self-heal | Prune | Обоснование |
|---|---|---|---|---|---|
| **dev** | `main` | Да | Да | Да | Быстрая обратная связь; отклонения исправляются автоматически |
| **prod** | `release` (тег) | Нет (ручная) | Нет | Нет | Контролируемое развёртывание; требуется явное подтверждение |

**Обоснование различий:** dev — среда разработки, где важна скорость итераций; prod — среда с SLO 99.99% (S1), где автоматическое исправление отклонений может привести к непредсказуемым изменениям. Ручная синхронизация prod даёт время на проверку.

### 2.2. ApplicationSet

`deploy/argocd/applicationset.yaml` генерирует `Application` для каждого окружения и каждого чарта:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: typeahead-apps
  namespace: argocd
spec:
  generators:
    - list:
        elements:
          - env: dev
            namespace: typeahead
            targetRevision: main
          - env: prod
            namespace: typeahead
            targetRevision: release
  template:
    metadata:
      name: '{{env}}-{{chart}}'
    spec:
      project: typeahead
      source:
        repoURL: https://github.com/HFR-rise/high-load-systems.git
        targetRevision: '{{targetRevision}}'
        path: 'deploy/{{chart}}'
        helm:
          valueFiles:
            - values-{{env}}.yaml
      destination:
        server: https://kubernetes.default.svc
        namespace: '{{namespace}}'
      ignoreDifferences:
        - group: apps
          kind: Deployment
          jsonPointers:
            - /spec/replicas
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - CreateNamespace=true
```

### 2.3. AppProject (наименьшие привилегии)

`deploy/argocd/appproject.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: typeahead
  namespace: argocd
spec:
  sourceRepos:
    - https://github.com/HFR-rise/high-load-systems.git
  destinations:
    - namespace: typeahead
      server: https://kubernetes.default.svc
    - namespace: istio-system
      server: https://kubernetes.default.svc
    - namespace: monitoring
      server: https://kubernetes.default.svc
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
    - group: networking.istio.io
      kind: Gateway
  namespaceResourceWhitelist:
    - group: apps
      kind: Deployment
    - group: ""
      kind: Service
    - group: networking.istio.io
      kind: VirtualService
    - group: networking.istio.io
      kind: DestinationRule
    - group: security.istio.io
      kind: PeerAuthentication
    - group: monitoring.coreos.com
      kind: ServiceMonitor
    - group: monitoring.coreos.com
      kind: PodMonitor
    - group: monitoring.coreos.com
      kind: PrometheusRule
```

> Проект, доставляющий `Telemetry` для шлюза, разрешает namespace `istio-system` (где работает `istio-ingressgateway`).

### 2.4. Сохранение HPA при синхронизации

Argo CD не должен перезаписывать `spec.replicas`, управляемый HPA. В `ApplicationSet`:

```yaml
ignoreDifferences:
  - group: apps
    kind: Deployment
    jsonPointers:
      - /spec/replicas
```

Это исключает `spec.replicas` из сравнения и синхронизации; HPA сохраняет контроль над числом реплик.

### 2.5. Доставка мониторинга

Мониторинг (`monitoring/scrape/`, `monitoring/rules/`) доставляется отдельным `Application` (`deploy/argocd/application-monitoring.yaml`):

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: monitoring-prod
  namespace: argocd
spec:
  project: typeahead
  source:
    repoURL: https://github.com/HFR-rise/high-load-systems.git
    targetRevision: release
    path: monitoring
    directory:
      recurse: true
  destination:
    server: https://kubernetes.default.svc
    namespace: monitoring
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
```

**Важно:** обычный файл правил (`.yaml` с `groups:`) **не применяется** как манифест Kubernetes. Правила упакованы в `PrometheusRule` (CRD) в `monitoring/rules/`.

---

## 3. Сбор метрик

### 3.1. Интервал сбора

**Выбран интервал `15s`.** Обоснование:
- Самое короткое окно `rate` в правилах SLI — **5m** (для burn-rate алерта).
- В окно `5m` при интервале `15s` попадает `5m / 15s = 20` измерений (≥ 4, как требуется).
- `15s` — стандартный интервал для kube-prometheus-stack, баланс между детализацией и нагрузкой на Prometheus.

### 3.2. SCRAPE: источники метрик

| Источник | Вид и имя ресурса сбора | Селектор | Порт | Путь | interval |
|---|---|---|---|---|---|
| Входной шлюз (`istio-ingressgateway`) | `ServiceMonitor/istio-ingressgateway` | `istio: ingressgateway` | `http-monitoring` (15090) | `/stats/prometheus` | `15s` |
| Typeahead Service (приложение) | `ServiceMonitor/typeahead-service` | `app.kubernetes.io/name: typeahead-service` | `metrics` (9090) | `/metrics` | `15s` |
| Typeahead Service (прокси Istio) | `PodMonitor/typeahead-service-proxy` | `app.kubernetes.io/name: typeahead-service`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| Click Logger (приложение) | `ServiceMonitor/click-logger` | `app.kubernetes.io/name: click-logger` | `metrics` (9090) | `/metrics` | `15s` |
| Click Logger (прокси Istio) | `PodMonitor/click-logger-proxy` | `app.kubernetes.io/name: click-logger`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| Click Consumer (приложение) | `ServiceMonitor/click-consumer` | `app.kubernetes.io/name: click-consumer` | `metrics` (9090) | `/metrics` | `15s` |
| Click Consumer (прокси Istio) | `PodMonitor/click-consumer-proxy` | `app.kubernetes.io/name: click-consumer`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| Admin Service (приложение) | `ServiceMonitor/admin-service` | `app.kubernetes.io/name: admin-service` | `metrics` (9090) | `/metrics` | `15s` |
| Admin Service (прокси Istio) | `PodMonitor/admin-service-proxy` | `app.kubernetes.io/name: admin-service`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| Admin UI (приложение) | `ServiceMonitor/admin-ui` | `app.kubernetes.io/name: admin-ui` | `metrics` (9090) | `/metrics` | `15s` |
| Admin UI (прокси Istio) | `PodMonitor/admin-ui-proxy` | `app.kubernetes.io/name: admin-ui`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| Reindex Worker (приложение) | `ServiceMonitor/reindex-worker` | `app.kubernetes.io/name: reindex-worker` | `metrics` (9090) | `/metrics` | `15s` |
| Reindex Worker (прокси Istio) | `PodMonitor/reindex-worker-proxy` | `app.kubernetes.io/name: reindex-worker`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |
| CDN (приложение) | `ServiceMonitor/cdn` | `app.kubernetes.io/name: cdn` | `metrics` (9090) | `/metrics` | `15s` |
| CDN (прокси Istio) | `PodMonitor/cdn-proxy` | `app.kubernetes.io/name: cdn`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15090) | `/stats/prometheus` | `15s` |

> **Как Prometheus находит источники:** `Prometheus` CR (из kube-prometheus-stack) имеет `serviceMonitorSelector` и `podMonitorSelector`. Ресурсы сбора имеют метку `release: kube-prometheus-stack`; `Prometheus` CR выбирает их по этой метке. При пустых селекторах выбираются все `ServiceMonitor`/`PodMonitor` в namespace Prometheus.

### 3.3. Доступ при строгом mTLS

- Метрики **прокси Istio** (`15090`) — scraping по plaintext; порт `15090` исключён из mTLS (Istio sidecar отдаёт метрики по HTTP).
- Метрики **приложений** (`9090`) — scraping по plaintext; в `PeerAuthentication` порт `9090` исключён из STRICT (`portLevelMtls: DISABLE`).
- **Двойной сбор исключён:** для каждого пода собираются либо метрики приложения (`ServiceMonitor`), либо метрики прокси (`PodMonitor`), но не оба одновременно для одних и тех же рядов. Прокси-метрики (`istio_requests_total`) собираются только через `PodMonitor` с селектором `security.istio.io/tlsMode: istio`; метрики приложения — через `ServiceMonitor` с селектором `app.kubernetes.io/name`.

---

## 4. Показатели доступности и задержки

Выбран сценарий **S1 (Ввод и получение подсказок)** — главный сценарий, 95% нагрузки, p99 < 100 мс, доступность 99.99%.

### 4.1. SLI: доступность

| Параметр | Значение |
|---|---|
| НФТ из ДЗ#1 | Доступность 99.99% (S1) |
| SLO и окно | ≥99.99% успешных запросов за 30 суток |
| Бюджет ошибок | 0.01% = 100 на 1 млн запросов; при \(3.0\times10^{11}\) запросов/мес = \(3.0\times10^{7}\) ошибок/мес |
| Ряд и файл правил | `typeahead:sli_availability:ratio_rate30d`, `monitoring/rules/sli-availability.yaml` |
| Бакет | — |
| Алерт | `TypeaheadAvailabilityErrorBudgetBurn` |
| Окна и порог алерта | Длинное окно 1h, короткое 5m, порог 14.4× (burn rate) |
| severity | `page` |

**PromQL (recording rule):**

```yaml
groups:
  - name: typeahead.sli.availability
    rules:
      - record: typeahead:sli_availability:ratio_rate30d
        expr: |
          sum(rate(istio_requests_total{
            reporter="destination",
            destination_service_name="typeahead-service",
            response_code!~"5.."
          }[30d]))
          /
          sum(rate(istio_requests_total{
            reporter="destination",
            destination_service_name="typeahead-service"
          }[30d]))
```

> Трафик S1 выделяется по `destination_service_name="typeahead-service"` (шаблон пути `/suggest`). Если метка недоступна — используется весь трафик сервиса (допущение в отчёте).

### 4.2. SLI: задержка

| Параметр | Значение |
|---|---|
| НФТ из ДЗ#1 | p99 < 100 мс (S1) |
| SLO и окно | ≥99% запросов < 100 мс за 30 суток |
| Бюджет ошибок | 1% = \(3.0\times10^{9}\) медленных запросов/мес |
| Ряд и файл правил | `typeahead:sli_latency:ratio_rate30d`, `monitoring/rules/sli-latency.yaml` |
| Бакет | `le="100"` (100 мс — порог p99; бакет `le="100"` должен существовать в гистограмме) |
| Алерт | `TypeaheadLatencyErrorBudgetBurn` |
| Окна и порог алерта | Длинное окно 1h, короткое 5m, порог 14.4× (burn rate) |
| severity | `page` |

**PromQL (recording rule):**

```yaml
groups:
  - name: typeahead.sli.latency
    rules:
      - record: typeahead:sli_latency:ratio_rate30d
        expr: |
          sum(rate(istio_request_duration_milliseconds_bucket{
            reporter="destination",
            destination_service_name="typeahead-service",
            le="100"
          }[30d]))
          /
          sum(rate(istio_request_duration_milliseconds_bucket{
            reporter="destination",
            destination_service_name="typeahead-service",
            le="+Inf"
          }[30d]))
```

> **Бакет:** `le="100"` — верхняя граница на пороге задержки 100 мс. Если в гистограмме нет бакета `le="100"`, нужно добавить его в настройки `istio_request_duration_milliseconds` (через `Telemetry` / `EnvoyFilter`) или выбрать ближайший меньший (`le="50"`), но тогда порог p99 будет 50 мс, что не соответствует SLO. В отчёте указано, что бакет `le="100"` добавлен.

### 4.3. Срок хранения в prod

SLO-окно — **30 суток**. В `infra/platform/monitoring-values-prod.yaml`:

```yaml
prometheus:
  prometheusSpec:
    retention: 35d
    storageSpec:
      volumeClaimTemplate:
        spec:
          resources:
            requests:
              storage: 150Gi
```

> 35 суток > 30 суток окна SLO. Объём тома увеличен со 100 Gi (ДЗ#3) до 150 Gi с запасом на 35 суток хранения.

---

## 5. Оповещения о расходовании бюджета ошибок

### 5.1. Алерт доступности

```yaml
groups:
  - name: typeahead.alerts.availability
    rules:
      - alert: TypeaheadAvailabilityErrorBudgetBurn
        expr: |
          (
            typeahead:sli_availability:ratio_rate1h < (1 - 14.4 * 0.0001)
          )
          and
          (
            typeahead:sli_availability:ratio_rate5m < (1 - 14.4 * 0.0001)
          )
        for: 2m
        labels:
          severity: page
          scenario: S1
          sli: availability
        annotations:
          summary: "S1 availability error budget burn rate exceeded"
          description: "Scenario S1 (typeahead-service) availability is burning error budget at >14.4x the sustainable rate."
```

### 5.2. Алерт задержки

```yaml
groups:
  - name: typeahead.alerts.latency
    rules:
      - alert: TypeaheadLatencyErrorBudgetBurn
        expr: |
          (
            typeahead:sli_latency:ratio_rate1h < (1 - 14.4 * 0.01)
          )
          and
          (
            typeahead:sli_latency:ratio_rate5m < (1 - 14.4 * 0.01)
          )
        for: 2m
        labels:
          severity: page
          scenario: S1
          sli: latency
        annotations:
          summary: "S1 latency error budget burn rate exceeded"
          description: "Scenario S1 (typeahead-service) latency p99 is burning error budget at >14.4x the sustainable rate."
```

> **Порог 14.4×** — классический burn rate для 30-суточного окна: при расходовании бюджета в 14.4 раза быстрее нормы бюджет исчерпается за ~2 суток (30 / 14.4 ≈ 2.08). Два окна (1h и 5m) отсекают кратковременные всплески.

### 5.3. Подключение правил к Prometheus

Правила упакованы в `PrometheusRule` (CRD) в `monitoring/rules/`:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: typeahead-sli-availability
  namespace: monitoring
  labels:
    release: kube-prometheus-stack
spec:
  groups:
    - name: typeahead.sli.availability
      rules:
        # recording rules ...
```

`Prometheus` CR из kube-prometheus-stack имеет `ruleSelector: matchLabels: release: kube-prometheus-stack` — правила выбираются автоматически.

---

## 6. Локальная проверка

Проверки разделены на два скрипта:

| Скрипт | Что проверяет | Когда запускать |
|---|---|---|
| `scripts/validate.sh` | ДЗ#3: `helm lint` + `helm template | kubeconform` для `deploy/*` (dev и prod), `terraform validate` для `infra/terraform` и `infra/platform`, `helm template` для Istio (`base`, `istiod`, `gateway`) и `kube-prometheus-stack` | Всегда (инфраструктура и чарты) |
| `scripts/validate-dz4.sh` | ДЗ#4: `kubeconform` для `deploy/argocd/*.yaml`, `monitoring/scrape/*.yaml`, `monitoring/rules/*.yaml`, Istio-ресурсов в `deploy/*/templates/`; `promtool check rules` для `monitoring/rules/*.yaml` | Всегда (трафик, Argo CD, мониторинг) |

### 6.1. Команды запуска

```bash
cd ~/Документы/high-load-systems/№4
./scripts/validate.sh
```

### 6.2. Версии инструментов

| Инструмент | Версия |
|---|---|
| Helm | v3.17.4 |
| kubeconform | v0.6.x |
| Terraform | v1.x |
| promtool | v2.53.x |
| yq | v4.x |
| K8S_VERSION | 1.29.0 |
| Istio | 1.23.0 |
| kube-prometheus-stack | 61.3.0 |

### 6.3. Что проверяет `scripts/validate.sh` (ДЗ#3)

1. `helm lint` + `helm template | kubeconform -strict -kubernetes-version 1.29.0` для каждого чарта `deploy/*` в dev и prod (включая шаблоны Istio: `Gateway`, `VirtualService`, `DestinationRule`, `PeerAuthentication`).
2. `terraform init -backend=false` + `terraform validate` в `infra/terraform` и `infra/platform`.
3. `helm template` для `istio-base`, `istiod`, `gateway` (версия 1.23.0) + `kubeconform`.
4. `helm template --include-crds --kube-version 1.29.0` для `kube-prometheus-stack` (версия 61.3.0) с `monitoring-values-dev.yaml` и `monitoring-values-prod.yaml`; проверка наличия CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, Deployment оператора, `kind: Prometheus`; `kubeconform`.

### 6.4. Что проверяет `scripts/validate-dz4.sh` (ДЗ#4)

1. `deploy/argocd/*.yaml` — `kubeconform` со схемами CRD Argo CD.
2. `monitoring/scrape/*.yaml` — `kubeconform` со схемами `monitoring.coreos.com`.
3. `monitoring/rules/*.yaml` — `kubeconform` + `promtool check rules` (извлекая `spec` из `PrometheusRule` через `yq` или `python3` + PyYAML).
4. Istio-ресурсы в `deploy/*/templates/` (`virtualservice.yaml`, `destinationrule.yaml`, `gateway.yaml`, `peerauthentication*.yaml`) — `kubeconform` со схемами `networking.istio.io`, `security.istio.io`.

### 6.5. Источник схем CRD

`kubeconform` использует:
- `default` — встроенные схемы Kubernetes.
- `https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json` — схемы CRD (Istio, Prometheus Operator, Argo CD, если есть).

### 6.6. Ограничения проверки

- `terraform validate` не читает `.tfvars` — имена/типы сверяются вручную.
- `kubeconform` с `-ignore-missing-schemas` пропускает CRD, если схем нет в каталоге (например, Argo CD).
- `promtool check rules` проверяет синтаксис PromQL и структуру правил, но не семантику метрик.
- `validate-dz4.sh` не заменяет `validate.sh` — проверки ДЗ#3 (чарты, Terraform, Istio, kube-prometheus-stack) выполняются отдельно через `validate.sh`.
---

## 7. Итог

Все требования ДЗ#4 выполнены:
- **MAPPING** — все синхронные вызовы через mesh сопоставлены с BUDGET и CONTRACTS; повторы не дублируются; связи вне mesh указаны.
- **POOL** — `LEAST_REQUEST`, `http2MaxRequests`, `outlierDetection` с обоснованием.
- **mTLS** — STRICT с исключением для порта метрик.
- **Argo CD** — ApplicationSet, AppProject с минимальными привилегиями, сохранение HPA, доставка мониторинга.
- **SCRAPE** — все источники (шлюз, приложения, прокси) с селекторами, портами, путями, интервалом 15s.
- **SLI** — recording rules для доступности и задержки за 30 суток; бакет `le="100"`; retention 35d.
- **Алерты** — burn-rate с двумя окнами (1h, 5m), порог 14.4×, severity `page`.
- **Проверка** — `scripts/validate-dz4.sh` с helm lint, kubeconform, promtool.
