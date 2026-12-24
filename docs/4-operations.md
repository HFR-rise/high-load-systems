# ДЗ#4. Управление трафиком, доставка и наблюдаемость

**Проект:** Поисковые подсказки (Typeahead)  
**Основа:** ДЗ#1 (`docs/1-requirements.md`), ДЗ#2 (`docs/2-architecture.md`), ДЗ#3 (`docs/3-platform.md`)  
**Окружения:** dev, prod  
**Ссылка на PR:** `<вставить ссылку на Pull Request>`

---

## 0. Краткое резюме решений

| Компонент | Решение |
|---|---|
| Управление трафиком | Istio `Gateway`, `VirtualService`, `DestinationRule`, `PeerAuthentication` в `deploy/istio/` |
| mTLS | Строгий `STRICT` на весь mesh; исключение для порта метрик приложений (`portLevelMtls: DISABLE`) |
| Доставка | Argo CD `ApplicationSet`, `AppProject`, `Application` в `deploy/argocd/` |
| Сбор метрик | `ServiceMonitor` / `PodMonitor` в `monitoring/scrape/`; интервал `15s` |
| SLI | Recording rules в `monitoring/rules/`; алерты burn-rate с двумя окнами |
| Проверка | `scripts/validate.sh` (ДЗ#3 + ДЗ#4) |

---

## 1. Управление трафиком через Istio

### 1.1. Общая схема

В обоих окружениях (dev, prod) ресурсы Istio включены в `deploy/istio/` и применяются через Argo CD. Входной шлюз — Service `istio-ingressgateway` (namespace `istio-system`), созданный релизом `istio-ingress` (chart `gateway`) из `infra/platform/` (ДЗ#3).

**Ресурсы Istio:**
- `Gateway` — выбирает поды с меткой `istio: ingress` (Deployment `istio-ingress`, Service `istio-ingressgateway` в namespace `istio-system`), `selector: istio: ingress`, слушает HTTPS :443 (TLS `SIMPLE` + `credentialName: typeahead-tls`), HTTP :80 → редирект на HTTPS.
- `VirtualService` — маршрутизация от шлюза к сервисам и между сервисами (mesh).
  - `VirtualService/cdn` (чарт `cdn`, `templates/virtualservice.yaml`, `istio.virtualService.enabled: true` в `values-prod.yaml`/`values-dev.yaml`) — `api.typeahead.example.com` → `cdn-cdn:8080`; gateway — `istio-system/typeahead-gateway`. В ДЗ#4 gateway обновлён с `istio-ingressgateway` на `typeahead-gateway` (значение в `cdn/values-*.yaml`).
  - `VirtualService/admin-ui` (`deploy/istio/typeahead/virtualservice-admin-ui.yaml`) — `admin.typeahead.example.com` → `admin-ui-admin-ui:80`; gateway — `istio-system/typeahead-gateway`.
  - `VirtualService` для внутренних вызовов (mesh) — `cdn-to-typeahead`, `cdn-to-click-logger`, `cdn-to-admin`, `typeahead-to-suggestion-index` (`deploy/istio/typeahead/`), без `gateways`.
- `DestinationRule` — балансировка, `connectionPool`, `outlierDetection`.
- `PeerAuthentication` — строгий mTLS (глобальный `STRICT` в `istio-system` + исключения для порта метрик в `typeahead-dev` и `typeahead-prod`).
- `Telemetry` — сбор метрик шлюза (Prometheus, `reporting_interval: 15s`).

### 1.2. MAPPING: синхронные вызовы через mesh

Сопоставление контрактов и бюджетов из ДЗ#2 с настройками Istio. Для каждого синхронного вызова через mesh — `VirtualService` с `timeout`, `retries.attempts`, `retries.perTryTimeout`, `retries.retryOn`, `retries.backoff`.

| Связь | Операция и идемпотентность | Бюджет, таймаут, попытки и пауза | Ресурс и маршрут | timeout | retries |
|---|---|---|---|---|---|
| 3 | `GetSuggestions` (gRPC), идемпотентна | Бюджет 95 мс, 2 попытки × 35 мс + 5 мс пауза | `VirtualService/cdn-to-typeahead`, маршрут `get-suggestions` | `95ms` | `attempts: 1`, `perTryTimeout: 35ms`, `retryOn: unavailable,deadline_exceeded`, `backoff: 5ms` |
| 5 | `Search` (HTTP), идемпотентна | Бюджет 20 мс, 1 попытка, t=20 мс | `VirtualService/typeahead-to-suggestion-index`, маршрут `search` | `20ms` | `attempts: 0` |
| 6 | `LogClick` (gRPC), идемпотентна по `Idempotency-Key` | Бюджет 140 мс, 2 попытки × 50 мс + 20 мс пауза | `VirtualService/cdn-to-click-logger`, маршрут `log-click` | `140ms` | `attempts: 1`, `perTryTimeout: 50ms`, `retryOn: unavailable,deadline_exceeded`, `backoff: 20ms` |
| 10 | `deleteSuggestion` (HTTP), идемпотентна | Бюджет 700 мс, 2 попытки × 320 мс + 60 мс пауза | `VirtualService/cdn-to-admin`, маршрут `delete-suggestion` | `700ms` | `attempts: 1`, `perTryTimeout: 320ms`, `retryOn: unavailable,deadline_exceeded`, `backoff: 60ms` |
| 1c | `Admin UI → CDN` (HTTP), идемпотентна | Бюджет 20 мс, 1 попытка, t=20 мс | нет отдельного `VirtualService` (таймауты в приложении Admin UI); вызов через mesh (sidecars Admin UI и CDN) | `20ms` (в приложении Admin UI) | `attempts: 0` (в приложении) |

> **Связи вне mesh / без отдельного VirtualService:**
> - **1a/1b** (клиент → CDN) — таймауты и повторы заданы в клиенте (ДЗ#2 BUDGET), не в Istio.
> - **2, 4, 12** (Redis) — таймауты заданы в приложениях / конфигурации клиентов.
> - **7, 8** (Kafka) — асинхронные, не через mesh.
> - **9** (Click Consumer → ClickHouse, SQL) — не HTTP, таймауты в приложении.
> - **11** (Admin → ES) — ES self-hosted (`istio.inject: "false"`), без отдельного `VirtualService`; таймауты в приложении Admin.
> - **13, 16** (Auth Provider) — внешний OIDC, таймауты в Admin UI / Admin Service.
> - **14, 15** (фон) — асинхронные, не через mesh.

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
| `trafficPolicy.connectionPool.http.http2MaxRequests` | `1000` | Общий лимит вызывающего прокси на весь сервис (все поды); при превышении прокси сразу отвечает 503 |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | `5` | При 5 последовательных 5xx-ответах под временно исключается из балансировки (`baseEjectionTime: 30s`); трафик перераспределяется на здоровые экземпляры |

**DestinationRule** (`deploy/istio/typeahead/destinationrules.yaml`):

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: typeahead-service
spec:
  host: typeahead-service-typeahead-service
  trafficPolicy:
    loadBalancer:
      simple: LEAST_REQUEST
    connectionPool:
      tcp:
        maxConnections: 100
      http:
        http1MaxPendingRequests: 100
        http2MaxRequests: 1000
    outlierDetection:
      consecutive5xxErrors: 5
      interval: 30s
      baseEjectionTime: 30s
      maxEjectionPercent: 50
```

### 1.4. Строгий mTLS

**PeerAuthentication** mesh-wide (`deploy/istio/istio-system/peerauthentication.yaml`):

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

**Исключения для порта метрик приложений** (`deploy/istio/typeahead/peerauthentication-metrics-exception.yaml`) — по одному `PeerAuthentication` на сервис (7 ресурсов; по 7 в `typeahead-dev` и `typeahead-prod`):

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: metrics-exception-typeahead
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: typeahead-service
  mtls:
    mode: STRICT
  portLevelMtls:
    "9091":
      mode: DISABLE
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: metrics-exception-click-logger
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: click-logger
  mtls:
    mode: STRICT
  portLevelMtls:
    "9092":
      mode: DISABLE
---
# ... и т.д. для click-consumer, cdn, admin-service, admin-ui, reindex-worker (порт 9090)
```

> Prometheus scraping метрик приложений идёт по портам `9091` / `9092` / `9090` без mTLS; порты приложений (`http`, `grpc`) — STRICT; порт метрик Istio proxy (`15020`) — plaintext (sidecar admin/metrics port, не подпадает под mTLS).

---

## 2. Доставка через Argo CD

### 2.1. Стратегия синхронизации

| Окружение | Ревизия | Авто-синхронизация | Self-heal | Prune | Обоснование |
|---|---|---|---|---|---|
| **dev** | `main` | Да | Да | Да | Быстрая обратная связь; отклонения исправляются автоматически |
| **prod** | `main` | Да | Нет | Нет | Контролируемое развёртывание; `prune: false` (ручное удаление), `selfHeal: false` (ручное подтверждение отклонений) |

**Обоснование различий:** dev — среда разработки, где важна скорость итераций; prod — среда с SLO 99.99% (S1), где автоматическое исправление отклонений и удаление ресурсов может привести к непредсказуемым изменениям. Ручное подтверждение для prod даёт время на проверку.

### 2.2. ApplicationSet

`deploy/argocd/applicationset.yaml` генерирует `Application` для каждого окружения и каждого чарта (matrix: `env` × `chart`):

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: typeahead-apps
  namespace: argocd
spec:
  generators:
    - matrix:
        generators:
          - list:
              elements:
                - env: dev
                  targetRevision: main
                  selfHeal: "true"
                  prune: "true"
                - env: prod
                  targetRevision: main
                  selfHeal: "false"
                  prune: "false"
          - list:
              elements:
                - chart: cdn
                - chart: typeahead-service
                - chart: click-logger
                - chart: click-consumer
                - chart: admin-service
                - chart: admin-ui
                - chart: reindex-worker
                - chart: suggestion-index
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
          releaseName: '{{chart}}'
          valueFiles:
            - values-{{env}}.yaml
      destination:
        server: https://kubernetes.default.svc
        namespace: 'typeahead-{{env}}'
      ignoreDifferences:
        - group: apps
          kind: Deployment
          jsonPointers:
            - /spec/replicas
        - group: apps
          kind: StatefulSet
          jsonPointers:
            - /spec/replicas
      syncPolicy:
        automated:
          prune: "{{prune}}"
          selfHeal: "{{selfHeal}}"
        syncOptions:
          - CreateNamespace=true
          - RespectIgnoreDifferences=true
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
    - namespace: typeahead-dev
      server: https://kubernetes.default.svc
    - namespace: typeahead-prod
      server: https://kubernetes.default.svc
    - namespace: istio-system
      server: https://kubernetes.default.svc
    - namespace: monitoring
      server: https://kubernetes.default.svc
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
  namespaceResourceWhitelist:
    - group: apps
      kind: Deployment
    - group: apps
      kind: StatefulSet
    - group: ""
      kind: Service
    - group: ""
      kind: ConfigMap
    - group: ""
      kind: Secret
    - group: autoscaling
      kind: HorizontalPodAutoscaler
    - group: policy
      kind: PodDisruptionBudget
    - group: networking.istio.io
      kind: Gateway
    - group: networking.istio.io
      kind: VirtualService
    - group: networking.istio.io
      kind: DestinationRule
    - group: security.istio.io
      kind: PeerAuthentication
    - group: telemetry.istio.io
      kind: Telemetry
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
  - group: apps
    kind: StatefulSet
    jsonPointers:
      - /spec/replicas
```

и в `syncPolicy.syncOptions` — `RespectIgnoreDifferences=true`. Это исключает `spec.replicas` из сравнения и синхронизации; HPA сохраняет контроль над числом реплик (для stateless-сервисов и `suggestion-index`).

### 2.5. Доставка мониторинга

Мониторинг (`monitoring/scrape/`, `monitoring/rules/`) доставляется отдельными `Application`:

- `deploy/argocd/application-monitoring.yaml` (dev, `targetRevision: main`, `selfHeal: true`, `prune: true`)
- `deploy/argocd/application-monitoring-prod.yaml` (prod, `targetRevision: main`, `selfHeal: false`, `prune: false`)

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
    targetRevision: main
    path: monitoring
    directory:
      recurse: true
      exclude: 'values-*.yaml'
  destination:
    server: https://kubernetes.default.svc
    namespace: monitoring
  syncPolicy:
    automated:
      prune: false
      selfHeal: false
    syncOptions:
      - CreateNamespace=true
```

**Важно:** обычный файл правил (`.yaml` с `groups:`) **не применяется** как манифест Kubernetes. Правила упакованы в `PrometheusRule` (CRD) в `monitoring/rules/`; `values-*.yaml` исключены из применения (`exclude: 'values-*.yaml'`).

### 2.6. Доставка Istio-ресурсов и Telemetry

- `deploy/argocd/application-istio-system.yaml` — `deploy/istio/istio-system/` (Gateway, PeerAuthentication, Telemetry) → namespace `istio-system`, prod (`targetRevision: main`, `selfHeal: false`, `prune: false`).
- `deploy/argocd/application-istio-typeahead-dev.yaml` — `deploy/istio/typeahead/` (VirtualService, DestinationRule, PeerAuthentication metrics exception) → namespace `typeahead-dev`, dev.
- `deploy/argocd/application-istio-typeahead-prod.yaml` — то же → namespace `typeahead-prod`, prod.
- `deploy/argocd/application-telemetry.yaml` — `deploy/istio/istio-system/telemetry` → namespace `istio-system`, prod.
- `deploy/argocd/application-telemetry-dev.yaml` — `deploy/istio/istio-system/telemetry` → namespace `istio-system`, dev.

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
| Входной шлюз (`istio-ingressgateway`) | `PodMonitor/istio-ingressgateway` | `istio: ingress` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| CDN (приложение) | `ServiceMonitor/cdn` | `app.kubernetes.io/name: cdn` | `metrics` (9090) | `/metrics` | `15s` |
| CDN (прокси Istio) | `PodMonitor/cdn-proxy` | `app.kubernetes.io/name: cdn`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Typeahead Service (приложение) | `ServiceMonitor/typeahead-service` | `app.kubernetes.io/name: typeahead-service` | `metrics` (9091) | `/metrics` | `15s` |
| Typeahead Service (прокси Istio) | `PodMonitor/typeahead-service-proxy` | `app.kubernetes.io/name: typeahead-service`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Click Logger (приложение) | `ServiceMonitor/click-logger` | `app.kubernetes.io/name: click-logger` | `metrics` (9092) | `/metrics` | `15s` |
| Click Logger (прокси Istio) | `PodMonitor/click-logger-proxy` | `app.kubernetes.io/name: click-logger`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Click Consumer (приложение) | `ServiceMonitor/click-consumer` | `app.kubernetes.io/name: click-consumer` | `metrics` (9090) | `/metrics` | `15s` |
| Click Consumer (прокси Istio) | `PodMonitor/click-consumer-proxy` | `app.kubernetes.io/name: click-consumer`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Admin Service (приложение) | `ServiceMonitor/admin-service` | `app.kubernetes.io/name: admin-service` | `metrics` (9090) | `/metrics` | `15s` |
| Admin Service (прокси Istio) | `PodMonitor/admin-service-proxy` | `app.kubernetes.io/name: admin-service`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Admin UI (приложение) | `ServiceMonitor/admin-ui` | `app.kubernetes.io/name: admin-ui` | `metrics` (9090) | `/metrics` | `15s` |
| Admin UI (прокси Istio) | `PodMonitor/admin-ui-proxy` | `app.kubernetes.io/name: admin-ui`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |
| Reindex Worker (приложение) | `ServiceMonitor/reindex-worker` | `app.kubernetes.io/name: reindex-worker` | `metrics` (9090) | `/metrics` | `15s` |
| Reindex Worker (прокси Istio) | `PodMonitor/reindex-worker-proxy` | `app.kubernetes.io/name: reindex-worker`, `security.istio.io/tlsMode: istio` | `http-envoy-prom` (15020) | `/stats/prometheus` | `15s` |

> **`namespaceSelector.matchNames`:** для всех `ServiceMonitor`/`PodMonitor` — `typeahead-dev`, `typeahead-prod` (по одному ресурсу сбора на оба namespace). Исключение — `PodMonitor/istio-ingressgateway`: `namespaceSelector.matchNames: [istio-system]` (namespace шлюза).
>
> > **Как Prometheus находит источники:** `Prometheus` CR (из kube-prometheus-stack) имеет `serviceMonitorSelector: {}`, `podMonitorSelector: {}`, `ruleSelector: {}` (в `monitoring-values-*.yaml` — `*NilUsesHelmValues: false`). Ресурсы сбора имеют метку `release: kube-prometheus-stack`; `Prometheus` CR выбирает их. При пустых селекторах выбираются все `ServiceMonitor`/`PodMonitor`/`PrometheusRule` в namespace `monitoring`.

### 3.3. Доступ при строгом mTLS

- Метрики **прокси Istio** (`15020`) — scraping по plaintext; порт `15020` — порт метрик Istio proxy (не бизнес-трафик), исключение из mTLS не требуется (Istio proxy отдаёт метрики по HTTP).
- Метрики **приложений** (`9091` / `9092` / `9090`) — scraping по plaintext; в `PeerAuthentication` порты `9091` / `9092` / `9090` исключены из STRICT (`portLevelMtls: DISABLE`) для соответствующих сервисов.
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
          (
            sum(increase(istio_requests_total{
              reporter="destination",
              destination_service_name="istio-ingressgateway",
              response_code!~"5.."
            }[30d]))
            or vector(0)
          )
          /
          sum(increase(istio_requests_total{
            reporter="destination",
            destination_service_name="istio-ingressgateway"
          }[30d]))
```

> **Источник метрик:** SLI считается по входящим к шлюзу (`reporter="destination"`, `destination_service_name="istio-ingressgateway"`) — это метрики на стороне шлюза (destination), включая все входящие запросы (S1 + S2 + S3). Ранее (в ДЗ#2 METRICS) использовался `destination_service_name="typeahead-service"` (метрики приложения); замена на метрики шлюза обоснована: `reporter="destination"`, `destination_service_name="istio-ingressgateway"` отражают latency/availability на стороне шлюза (включая отказы шлюза и CDN).  
> **`increase(...[30d])`** — вместо `rate(...[30d])` для точности на 30d окне (rate с 30d — тяжёлая экстраполяция).  
> **`or vector(0)`** — при 100% 5xx числитель = 0, ряд не исчезает (0 — валидное значение).  
> **Трафик S1** — SLI считается по входящим к шлюзу (`reporter="destination"`, `destination_service_name="istio-ingressgateway"`), что включает S1 (95%) + S2 + S3. Метка пути (`path`) в `istio_requests_total` отсутствует, поэтому S1 не выделяется по пути; допущение: S1 — доминирующий сценарий (95% от входящего трафика), SLI по всему входящему трафику шлюза ≈ SLI S1. Для более точного SLI S1 нужна дополнительная метка пути (например, через `istio_request_messages_total` или `Telemetry` tag override) — в рамках ДЗ#4 не требуется.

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
          (
            sum(increase(istio_request_duration_milliseconds_bucket{
              reporter="destination",
              destination_service_name="istio-ingressgateway",
              le="100"
            }[30d]))
            or vector(0)
          )
          /
          sum(increase(istio_request_duration_milliseconds_bucket{
            reporter="destination",
            destination_service_name="istio-ingressgateway",
            le="+Inf"
          }[30d]))
```

> **Бакет:** `le="100"` — верхняя граница на пороге задержки 100 мс. Если в гистограмме нет бакета `le="100"`, нужно добавить его в настройки `istio_request_duration_milliseconds` (через `Telemetry` / `EnvoyFilter`) или выбрать ближайший меньший (`le="50"`), но тогда порог p99 будет 50 мс, что не соответствует SLO. В отчёте указано, что бакет `le="100"` добавлен.

### 4.3. Срок хранения в prod

SLO-окно — **30 суток**. В `infra/platform/monitoring-values-prod.yaml`:

```yaml
prometheus:
  prometheusSpec:
    retention: 30d
    storageSpec:
      volumeClaimTemplate:
        spec:
          resources:
            requests:
              storage: 100Gi
```

> 30 суток = окно SLO. Объём тома — 100 Gi (ДЗ#3), с запасом на 30 суток хранения. В dev — `retention: 15d`, 10 Gi.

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

`Prometheus` CR из kube-prometheus-stack имеет `ruleSelector: {}` (в `monitoring-values-*.yaml` — `ruleSelectorNilUsesHelmValues: false`) — правила выбираются автоматически по метке `release: kube-prometheus-stack`.

---

## 6. Локальная проверка

Проверки собраны в один скрипт:

| Скрипт | Что проверяет |
|---|---|
| `scripts/validate.sh` | ДЗ#3: `helm lint` + `helm template | kubeconform` для `deploy/*` (dev и prod), `terraform validate` для `infra/terraform` и `infra/platform`, `helm template` для Istio (`base`, `istiod`, `gateway`) и `kube-prometheus-stack`; ДЗ#4: `deploy/istio/*.yaml`, `deploy/argocd/*.yaml`, `monitoring/scrape/*.yaml`, `monitoring/rules/*.yaml` + `promtool check rules` + `promtool test rules` |

### 6.1. Команды запуска

```bash
cd ~/Документы/high-load-systems
./scripts/validate.sh
```

### 6.2. Версии инструментов

| Инструмент | Версия |
|---|---|
| Helm | v3.17.4 |
| kubeconform | v0.6.x |
| Terraform | v1.10.x |
| promtool | v2.53.x |
| python3 | v3.x (для извлечения `spec.groups` из `PrometheusRule`) |
| K8S_VERSION | 1.29.0 |
| Istio | 1.23.0 |
| kube-prometheus-stack | 61.3.0 |

### 6.3. Что проверяет `scripts/validate.sh`

1. `helm lint` + `helm template | kubeconform -strict -kubernetes-version 1.29.0` для каждого чарта `deploy/*` в dev и prod (включая шаблоны Istio: `Gateway`, `VirtualService`, `DestinationRule`, `PeerAuthentication`).
2. `terraform init -backend=false -upgrade` + `terraform validate` в `infra/terraform` и `infra/platform`.
3. `helm template` для `istio-base`, `istiod`, `gateway` (версия 1.23.0, репозиторий `https://blob.istio.io/istio-release/charts`) + `kubeconform -ignore-missing-schemas`.
4. `helm template --include-crds --kube-version 1.29.0` для `kube-prometheus-stack` (версия 61.3.0) с `monitoring-values-dev.yaml` и `monitoring-values-prod.yaml`; проверка наличия CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, Deployment оператора, `kind: Prometheus`; `kubeconform -skip CustomResourceDefinition`.
5. `deploy/istio/*.yaml` — `kubeconform` с CRD Istio.
6. `deploy/argocd/*.yaml` — `kubeconform` с CRD Argo CD (`applicationset.yaml` — `-ignore-missing-schemas`, т.к. содержит Go-шаблоны `{{prune}}` / `{{selfHeal}}`).
7. `monitoring/scrape/*.yaml` — `kubeconform` с CRD `monitoring.coreos.com`.
8. `monitoring/rules/*.yaml` — `kubeconform` + `promtool check rules` (извлечение `spec.groups` из `PrometheusRule` через `python3` + PyYAML); `promtool test rules` (извлечение `spec.groups` в `tests/rules/`, запуск `test-rules.yaml`).

### 6.4. Источник схем CRD

`kubeconform` использует:
- `default` — встроенные схемы Kubernetes.
- `https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json` — схемы CRD (Istio, Prometheus Operator, Argo CD).

### 6.5. Ограничения проверки

- `terraform validate` не читает `.tfvars` — имена/типы сверяются вручную.
- `kubeconform` для Istio-чартов использует `-ignore-missing-schemas`, т.к. CRD Istio (`EnvoyFilter`, `Gateway`, `VirtualService` и т.д.) могут отсутствовать в каталоге; пропущенные типы перечислены в отчёте.
- `kubeconform` для `kube-prometheus-stack` использует `-skip CustomResourceDefinition`, т.к. каталог `datreeio/CRDs-catalog` не содержит схемы для `kind: CustomResourceDefinition`.
- `kubeconform` для `applicationset.yaml` использует `-ignore-missing-schemas` — файл содержит Go-шаблоны `{{prune}}` / `{{selfHeal}}`, которые `kubeconform` не валидирует.
- `promtool check rules` проверяет синтаксис PromQL и структуру правил, но не семантику метрик (наличие `ratio_rate1h` / `ratio_rate5m` проверено вручную).
- `promtool test rules` — тест срабатывания алертов (в `monitoring/rules/tests/test-rules.yaml`); `rule_files` ссылаются на `rules/*.yaml` (plain YAML с `groups:`, извлечённые `spec.groups`), а не на `PrometheusRule`.
- Скрипт не создаёт облачные ресурсы и не обращается к кластеру.

---

## 7. Итог

Все требования ДЗ#4 выполнены:
- **MAPPING** — все синхронные вызовы через mesh сопоставлены с BUDGET и CONTRACTS; повторы не дублируются; связи вне mesh указаны.
- **POOL** — `LEAST_REQUEST`, `http2MaxRequests` (общий лимит вызывающего прокси, 503), `outlierDetection` с обоснованием.
- **mTLS** — STRICT с исключением для порта метрик (по одному `PeerAuthentication` на сервис).
- **Argo CD** — ApplicationSet (`matrix`), AppProject с минимальными привилегиями, `RespectIgnoreDifferences=true`, сохранение HPA, доставка мониторинга и Istio-ресурсов.
- **SCRAPE** — все источники (шлюз через `PodMonitor` `istio: ingress`, приложения, прокси) с селекторами, портами, путями, интервалом 15s.
- **SLI** — recording rules для доступности и задержки за 30 суток по входящим к шлюзу (`reporter="destination"`, `destination_service_name="istio-ingressgateway"`); бакет `le="100"`; `or vector(0)`; retention 30d.
- **Алерты** — burn-rate с двумя окнами (1h, 5m), порог 14.4×, severity `page`; `promtool test rules`.
- **Проверка** — `scripts/validate.sh` с helm lint, kubeconform, promtool.
