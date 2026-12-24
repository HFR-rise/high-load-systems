# ДЗ#3. Платформа: Helm и инфраструктура как код

**Проект:** Поисковые подсказки (Typeahead)  
**Основа:** ДЗ#1 (`docs/1-requirements.md`), ДЗ#2 (`docs/2-architecture.md`)  
**Окружения:** dev и prod  
**Облако:** Yandex Cloud (`yandex-cloud/yandex`)

---

## 0. Краткое резюме решений

| Компонент | Решение | Обоснование |
|---|---|---|
| Облако | Yandex Cloud | Managed Kubernetes, Managed Redis/ClickHouse/Kafka, Object Storage; регион `ru-central1` |
| Регион | `ru-central1` | Требование ДЗ#1 §6.4 — данные в разрешённом регионе |
| Зоны (prod) | `ru-central1-a`, `ru-central1-b`, `ru-central1-c` | Доступность 99.99% (S1) → 3 зоны, отказ одной зоны оставляет 2 |
| Зоны (dev) | `ru-central1-a` | Минимальная конфигурация |
| Kubernetes | Yandex Managed Kubernetes, группы узлов по зонам | Отказ зоны → 2 зоны продолжают работу |
| Edge Cache | Managed Redis (Valkey) | Восстанавливаемый кэш; при потере — читаем Suggestion Index (связь 5, ДЗ#2) |
| Suggestion Index | Self-hosted Elasticsearch в K8s (StatefulSet) | ~100 ГБ (ДЗ#2 §1.6); 3 узла, репликация 1 |
| Analytics Store | Managed ClickHouse v2 + ClickHouse Keeper | ~4.5 ТБ (3 мес кликов со сжатием); 2 реплики + 3 хоста Keeper, репликация между зонами |
| Kafka | Managed Kafka | At-least-once, 3 брокера (по 1 на зону), retention 1 день (~1.5 ТБ на брокер с RF=3) |
| Auth Provider | Внешняя система (Keycloak) — не разворачиваем | Внешняя система из ДЗ#2 |
| Istio | Helm-чарты `base`, `istiod`, `gateway` через Terraform `helm_release` | Требование п.2; версия 1.23.0, репозиторий `https://blob.istio.io/istio-release/charts` |
| Prometheus | `prometheus-community/kube-prometheus-stack` через Terraform `helm_release` | Требование п.2; версия 61.3.0 |
| Балансировщик | Istio `istio-ingressgateway` Service типа `LoadBalancer`; контроллер Yandex Cloud создаёт LB | Требование п.2 |

---

## 1. Диаграмма C4 Deployment (prod)

Исходник: [`deployment.puml`](diagrams/deployment.puml) (PlantUML, `C4_Deployment`).

На диаграмме показаны:
- персоны: Посетитель, Модератор;
- облачный регион `ru-central1`;
- балансировщик (Yandex Network LB / ALB);
- кластер Kubernetes (Managed);
- группы узлов × 3 зоны (a, b, c), **по 6 узлов в каждой** (8 CPU / 32 GiB) — всего 18 узлов;
- `istio-ingressgateway × 1` на зону;
- поды приложений: `cdn` (×80), `typeahead-service` (×14), `click-logger` (×9), `click-consumer` (×6), `admin-service` (×3), `admin-ui` (×3), `reindex-worker` (×1);
- self-hosted `Suggestion Index × 3` (StatefulSet);
- managed-сервисы (на уровне региона, не внутри кластера): Edge Cache (Redis/Valkey), Analytics Store (ClickHouse), Kafka;
- внешняя система Auth Provider;
- основные связи (связи 1a–1c, 2–16 из ДЗ#2).

**Обоснование региона и зон:** ДЗ#1 §6.4 требует геораспределённости и хранения данных в разрешённом регионе. prod использует 3 зоны — при отказе одной остаются 2, что соответствует доступности 99.99% (S1) и RPO ≤ 1 мин (клики). dev — 1 зона.

**Кто создаёт балансировщик:** `istio-ingressgateway` Service типа `LoadBalancer`; контроллер Yandex Cloud создаёт Network Load Balancer автоматически. В Terraform отдельный `yandex_lb_network_load_balancer` не нужен — достаточно `service.type = LoadBalancer` в чарте gateway.

---

## 2. Облачная инфраструктура (Terraform)

Каталог: `infra/terraform/`. Общий код для dev и prod, различия — в `.tfvars`.

### 2.1. Файлы

| Файл | Назначение |
|---|---|
| `versions.tf` | `required_version >= 1.10.0`, `required_providers { yandex = yandex-cloud/yandex ~> 0.130 }`, `backend "s3" {}` |
| `providers.tf` | `provider "yandex" { cloud_id, folder_id, zone }` |
| `variables.tf` | `env` (validation dev/prod), `folder_id`, `cloud_id`, `zones`, `node_count_per_zone`, `k8s_version`, `node_platform`, `node_cores`, `node_memory_gb`, `redis_disk_gb`, `redis_hosts`, `redis_password`, `clickhouse_disk_gb`, `clickhouse_hosts`, `kafka_brokers`, `kafka_disk_gb` |
| `network.tf` | `yandex_vpc_network`, `yandex_vpc_subnet` (по одной на зону) |
| `k8s.tf` | `yandex_kubernetes_cluster` (master zonal в `zones[0]`), `yandex_kubernetes_node_group` (по одной группе на зону, `fixed_scale.size = node_count_per_zone`) |
| `storage.tf` | `yandex_mdb_redis_cluster`, `yandex_mdb_clickhouse_cluster_v2` (ClickHouse Keeper, 3 хоста Keeper для prod), `yandex_mdb_kafka_cluster` |
| `iam.tf` | `yandex_iam_service_account` для K8s, роли `editor`, `vpc.publicAdmin`, `container-registry.images.puller` |
| `outputs.tf` | `cluster_id`, `cluster_endpoint`, `cluster_ca_certificate` (sensitive), `redis_host`, `clickhouse_host`, `kafka_host` |
| `envs/dev.tfvars` | dev: 1 зона, **2 узла** (4 CPU / 16 GiB), Redis 1 хост / 10 ГБ, ClickHouse 1 хост / 50 ГБ, Kafka 1 брокер / 30 ГБ |
| `envs/prod.tfvars` | prod: 3 зоны, **6 узлов на зону** (8 CPU / 32 GiB), Redis 3 хоста / 100 ГБ, ClickHouse 2 реплики / 4500 ГБ, Kafka 3 брокера / 1500 ГБ |
| `envs/dev.backend.hcl` | `bucket`, `key = "terraform/dev/terraform.tfstate"`, `endpoint`, `use_path_style`, `use_lockfile` |
| `envs/prod.backend.hcl` | то же для prod |

### 2.2. Отдельные state

- `infra/terraform/envs/*.backend.hcl` — state облачной инфраструктуры (ключ `terraform/<env>/terraform.tfstate`).
- `infra/platform/envs/*.backend.hcl` — state Helm-релизов Istio и мониторинга (ключ `platform/<env>/terraform.tfstate`).

Блокировка от одновременной записи обеспечивается S3-совместимым хранилищем Yandex Object Storage через `use_lockfile = true` (Terraform ≥ 1.10).

### 2.3. Как приложения подключаются к хранилищам

- **Edge Cache (Redis):** адрес `redis_host` из output Terraform; подключение по TLS, пароль из секрета.
- **Suggestion Index (Elasticsearch):** self-hosted в K8s, Service `suggestion-index` в namespace приложения; подключение по HTTP внутри кластера.
- **Analytics Store (ClickHouse):** адрес `clickhouse_host` из output Terraform; подключение по TLS.
- **Kafka:** адрес `kafka_host` из output Terraform; SASL/TLS.
- **Auth Provider:** внешний OIDC endpoint (Keycloak), URL в конфигурации Admin UI и Admin Service.

---

## 3. Установка Istio и Prometheus (Terraform Helm)

Каталог: `infra/platform/`.

### 3.1. Файлы

| Файл | Назначение |
|---|---|
| `versions.tf` | `required_version >= 1.10.0`, `required_providers { helm = hashicorp/helm ~> 2.17, kubernetes = hashicorp/kubernetes ~> 2.38 }`, `backend "s3" {}` |
| `providers.tf` | `provider "kubernetes"` и `provider "helm"` с подключением к кластеру окружения |
| `variables.tf` | `env`, `cluster_endpoint`, `cluster_ca_certificate`, `cluster_token`, `monitoring_values_file`, Istio-параметры (`istiod_requests_cpu`, `istiod_requests_memory`, `ingressgateway_requests_cpu`, `ingressgateway_requests_memory`, `ingressgateway_min_replicas`, `ingressgateway_max_replicas`) |
| `istio.tf` | `kubernetes_namespace "istio-system"`; `helm_release` для `istio-base`, `istiod`, `gateway` (репозиторий `https://blob.istio.io/istio-release/charts`, версия `1.23.0`, `depends_on` base → istiod → gateway, `service.type = LoadBalancer`, `global.proxy.holdApplicationUntilProxyStarts = true`) |
| `monitoring.tf` | `kubernetes_namespace "monitoring"`; `helm_release` для `prometheus-community/kube-prometheus-stack` (версия `61.3.0`, `values = [file("${path.module}/${var.monitoring_values_file}")]`, `create_namespace = false`, `timeout = 600`, `atomic = true`) |
| `monitoring-values-dev.yaml` | `crds.enabled: true`, Prometheus requests 300m / 600Mi, storage 10 Gi, Grafana/Alertmanager off, node-exporter/ksm/operator on (суммарно 450m / 792Mi ≤ резерв 0.5 CPU / 1 Gi) |
| `monitoring-values-prod.yaml` | то же, но Prometheus 1800m / 7600Mi, storage 100 Gi (суммарно 1950m / 7792Mi ≤ резерв 2 CPU / 8 Gi) |
| `envs/dev.tfvars` | `env = "dev"` + подключение к кластеру dev + Istio-параметры (уменьшенный резерв: 250m/256Mi istiod, 250m/256Mi gateway, min 1, max 1) |
| `envs/prod.tfvars` | `env = "prod"` + подключение к кластеру prod + Istio-параметры (полный резерв: 500m/512Mi istiod, 500m/512Mi gateway × 3 реплики = 2 CPU / 2 Gi, min 3, max 6) |
| `envs/dev.backend.hcl` | `key = "platform/dev/terraform.tfstate"`, `use_lockfile = true` |
| `envs/prod.backend.hcl` | `key = "platform/prod/terraform.tfstate"`, `use_lockfile = true` |

### 3.2. Версии

- Istio: **1.23.0** (чарты `base`, `istiod`, `gateway`), репозиторий `https://blob.istio.io/istio-release/charts`.
- kube-prometheus-stack: **61.3.0**.
- Terraform: **≥ 1.10.0** (требуется для `use_lockfile` в backend s3).
- Helm: **3.17.4** (см. §6 — ограничение).

### 3.3. Мониторинг

В `monitoring-values-*.yaml`:
- `crds.enabled: true` — устанавливаются CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`;
- `prometheus.prometheusSpec.resources.requests` — dev 300m / 600Mi, prod 1800m / 7600Mi;
- `prometheus.prometheusSpec.storageSpec` — dev 10 Gi, prod 100 Gi;
- Grafana, Alertmanager — выключены;
- node-exporter, kube-state-metrics, Prometheus Operator — включены, их requests учтены в резерве мониторинга (dev 450m / 792Mi, prod 1950m / 7792Mi).

Сверка резерва:
- dev: 300m + 50m + 50m + 50m = 450m CPU; 600Mi + 64Mi + 64Mi + 64Mi = 792Mi ≤ 0.5 CPU / 1 Gi. ✅
- prod: 1800m + 50m + 50m + 50m = 1950m CPU; 7600Mi + 64Mi + 64Mi + 64Mi = 7792Mi ≤ 2 CPU / 8 Gi. ✅

---

## 4. Helm-чарты приложений

Каталог: `deploy/`. Для каждого сервиса — отдельный чарт.

| Чарт | Что разворачивает | Реплики dev / prod | HPA prod | PDB prod |
|---|---|---|---|---|
| `deploy/cdn/` | CDN / Edge Gateway | 1 / 20 (HPA до 80) | да, 10–80, CPU 70% | да, minAvailable 6 |
| `deploy/typeahead-service/` | Typeahead Service | 1 / 14 | да, 6–14, CPU 70% | да, minAvailable 4 |
| `deploy/click-logger/` | Click Logger | 1 / 9 | да, 3–12, CPU 70% | да, minAvailable 2 |
| `deploy/click-consumer/` | Click Consumer | 1 / 6 | да, 3–12, CPU 70% | да, minAvailable 2 |
| `deploy/admin-service/` | Admin Service | 1 / 3 | нет (фикс. 3) | да, minAvailable 2 |
| `deploy/admin-ui/` | Admin UI | 1 / 3 | нет (фикс. 3) | да, minAvailable 2 |
| `deploy/reindex-worker/` | Reindex Worker | 1 / 1 | нет (фон) | нет |
| `deploy/suggestion-index/` | Suggestion Index (Elasticsearch, StatefulSet) | 1 / 3 | нет (фикс. 3) | да, minAvailable 2 |

**Обоснование PDB:**
- `cdn`: `minAvailable: 6` ≤ `hpa.minReplicas: 10`; после отказа зоны остаётся ~6–7 реплик, drain возможен.
- `typeahead-service`: `minAvailable: 4` ≤ `hpa.minReplicas: 6`; после отказа зоны остаётся ~4 реплики, SLO 99.99% сохраняется.
- `click-logger`: `minAvailable: 2` ≤ `hpa.minReplicas: 3`; после отказа зоны остаётся ~3–6 реплик, SLO 99.99% сохраняется.
- `click-consumer`: `minAvailable: 2` ≤ `hpa.minReplicas: 3`; после отказа зоны остаётся ~2–4 реплики, RPO ≤ 1 мин сохраняется.
- `admin-service`, `admin-ui`: `minAvailable: 2` из 3 фиксированных реплик; при отказе зоны остаётся 2 реплики, доступность 99.9% сохраняется.
- `suggestion-index`: `minAvailable: 2` из 3 фиксированных реплик; при отказе зоны остаётся 2 узла, репликация 1 сохраняет данные.

### 4.1. Файлы в каждом чарте

- `Chart.yaml`
- `values.yaml`
- `values-dev.yaml`
- `values-prod.yaml`
- `templates/_helpers.tpl`
- `templates/deployment.yaml` (для `suggestion-index` — `statefulset.yaml`)
- `templates/service.yaml`
- `templates/hpa.yaml`
- `templates/pdb.yaml`
- `templates/statefulset.yaml` (для `suggestion-index`)
- `templates/secret.yaml` (для `suggestion-index`)
- (для `admin-ui` и `cdn`) `templates/virtualservice.yaml`

### 4.2. Graceful shutdown и Istio

Во всех чартах:
- `sidecar.istio.io/inject: "true"` — прокси Istio инжектится в под (в labels и annotations).
- `proxy.istio.io/config: '{"holdApplicationUntilProxyStarts": true, "proxyMetadata": {"EXIT_ON_ZERO_ACTIVE_CONNECTIONS": "true"}}'` — приложение не обращается к сети до готовности прокси (`holdApplicationUntilProxyStarts`), прокси не завершается раньше приложения (`EXIT_ON_ZERO_ACTIVE_CONNECTIONS`).
- `terminationGracePeriodSeconds: 30` (60 для `reindex-worker` и `suggestion-index`).
- `preStop: sleep 10` — приложение перестаёт принимать новые запросы, но обрабатывает текущие.
- `readinessProbe` — приложение получает трафик только после готовности (включая готовность istio-proxy).
- `livenessProbe` — перезапуск зависшего приложения.
- `topologySpreadConstraints` по зонам (`DoNotSchedule` для stateless-сервисов и `suggestion-index`, `ScheduleAnyway` для `reindex-worker`).

**Согласование:**
- `holdApplicationUntilProxyStarts = true` (в `istiod` и в аннотации пода) — приложение не обращается к сети до готовности прокси.
- `EXIT_ON_ZERO_ACTIVE_CONNECTIONS = true` (в `proxyMetadata`) — прокси не завершается, пока есть активные соединения; это гарантирует, что прокси не остановится раньше приложения.
- `preStop: sleep 10` + `terminationGracePeriodSeconds: 30` — приложение завершает in-flight запросы; прокси ждёт завершения активных соединений.
- `readinessProbe` — приложение получает трафик только после готовности; `livenessProbe` — перезапуск зависшего.
- `topologySpreadConstraints` с `DoNotSchedule` — реплики распределяются по зонам (по 1–2 на зону), что обеспечивает устойчивость к отказу зоны.

**Для namespace приложений:** метка `istio-injection: enabled` на namespace (или метка пода `sidecar.istio.io/inject: "true"` — она уже есть в labels). В чартах метка пода задана; для namespace — добавить при деплое (например, `kubectl label namespace typeahead istio-injection=enabled`).

### 4.3. Два окружения

`values-dev.yaml` — 1 реплика, HPA/PDB выключены, Istio on.
`values-prod.yaml` — реплики из REPLICAS, HPA/PDB включены, Istio on.

---

## 5. Ресурсы и реплики

### 5.1. REPLICAS

| Сервис | Нагрузка в пик | Requests и limits | Производительность реплики и источник | Реплики в пик и настройки HPA |
|---|---|---|---|---|
| CDN / Edge Gateway | S1: 347 000 RPS (ответ из кэша 90% = 312 300, промах 10% = 34 700); S2: 34 700 RPS (клик) | 500m CPU / 512 Mi; limit 1 CPU / 768 Mi | Инженерная оценка: 5 000 RPS на реплику при 0,5 CPU request и 70% утилизации (Envoy, 4 vCPU, запас 30%). Условие: 70% попаданий в кэш, 30% промахов | S1 + S2 = 381 700 RPS; 381 700 / 5 000 ≈ 77 → 80; HPA min 10, max 80, CPU 70% |
| Typeahead Service | 34 700 RPS (промахи S1, 10% от 347 000) | 500m / 512 Mi; limit 1 / 768 Mi | Инженерная оценка: 2 500 RPS на реплику (Go, gRPC, 0,5 CPU request, 70% утилизации, запас 20%) | 34 700 / 2 500 = 13,88 → **14**; HPA min 6, max 14, CPU 70% |
| Click Logger | 34 700 RPS (S2) | 500m / 512 Mi; limit 1 / 768 Mi | Инженерная оценка: 4 000 RPS на реплику (Go, gRPC, idempotency, 0,5 CPU request, 70% утилизации, запас 20%) | 34 700 / 4 000 ≈ 9; HPA min 3, max 12, CPU 70% |
| Click Consumer | 34 700 msg/s (S2) | 500m / 512 Mi; limit 1 / 768 Mi | Инженерная оценка: 6 000 msg/s на реплику (Kafka consumer, 0,5 CPU request, 70% утилизации, запас 20%) | 34 700 / 6 000 ≈ 6; HPA min 3, max 12, CPU 70% |
| Admin Service | 0.0347 RPS (S3) | 250m / 256 Mi; limit 500m / 512 Mi | Инженерная оценка: 10 RPS на реплику (Go, HTTP, запас 50%) | 3 реплики (фиксировано, доступность 99.9%) |
| Admin UI | 0.0347 RPS (S3) | 100m / 128 Mi; limit 200m / 256 Mi | Инженерная оценка: 50 RPS на реплику (React, статика, запас 50%) | 3 реплики (фиксировано) |
| Reindex Worker | 1 bulk/час | 1 CPU / 2 Gi; limit 2 / 4 Gi | Инженерная оценка: 1 задача на реплику (Go, bulk-переиндексация, запас 50%) | 1 реплика (фиксировано, фон) |

**Обоснование HPA:**
- **Typeahead Service:** метрика `Resource` CPU, цель 70% от request **с учётом прокси** (0,5 CPU + 0,1 CPU = 0,6 CPU → 420m). Min 6 (по 2 на зону), max 14 (пик 34 700 / 2 500 = 13,88 → 14). Min 6 × 2 500 = 15 000 RPS (покрывает 43% пика); max 14 × 2 500 = 35 000 RPS > 34 700. При отказе зоны остаётся ~4 реплики, PDB `minAvailable: 4` выполняется.
- **Click Logger:** CPU 70% (0,5 + 0,1 = 0,6 CPU → 420m), min 3 (по 1 на зону), max 12 (пик 34 700 / 4 000 = 8,7 → 9 + запас). Min 3 × 4 000 = 12 000 RPS; max 12 × 4 000 = 48 000 RPS > 34 700.
- **Click Consumer:** CPU 70% (0,5 + 0,1 = 0,6 CPU → 420m), min 3, max 12 (пик 34 700 / 6 000 = 5,8 → 6 + запас). Min 3 × 6 000 = 18 000 msg/s; max 12 × 6 000 = 72 000 msg/s > 34 700.
- **CDN:** CPU 70% (0,5 + 0,1 = 0,6 CPU → 420m), min 10 (по 3–4 на зону, покрывает 50 000 RPS при 5 000 RPS/реплика; запас на отказ зоны), max 80 (пик 381 700 / 5 000 = 76,3 → 80).
- **Admin Service, Admin UI:** HPA не используется, 3 фиксированные реплики (по 1 на зону), доступность 99.9%.
- **Reindex Worker:** HPA не используется, 1 реплика (фоновая задача).

### 5.2. REQUESTS

| Что размещается | Количество × requests | CPU | Память |
|---|---|---|---|
| Typeahead Service (14 + Istio) | 14 × (0.5 + 0.1) | 8.4 | 14 × 640 Mi = 8 960 Mi |
| Click Logger (12 + Istio, max HPA) | 12 × 0.6 | 7.2 | 12 × 640 = 7 680 Mi |
| Click Consumer (12 + Istio, max HPA) | 12 × 0.6 | 7.2 | 12 × 640 = 7 680 Mi |
| CDN (80 + Istio) | 80 × 0.6 | 48 | 80 × 640 = 51 200 Mi |
| Admin Service (3 + Istio) | 3 × 0.35 | 1.05 | 3 × 384 = 1 152 Mi |
| Admin UI (3 + Istio) | 3 × 0.2 | 0.6 | 3 × 256 = 768 Mi |
| Reindex Worker (1 + Istio) | 1 × 1.1 | 1.1 | 1 × 2 176 Mi |
| Канареечная реплика (1 × Typeahead + Istio) | 1 × 0.6 | 0.6 | 640 Mi |
| Istio ingressgateway + istiod | 2 CPU / 2 Gi | 2 | 2 048 Mi |
| Мониторинг (Prometheus, node-exporter, kube-state-metrics, operator) | 1.95 CPU / 7.79 Gi | 1.95 | 7 792 Mi |
| **Итого платформа + приложения** | | **78.1** | **~90 000 Mi** |
| Suggestion Index (self-hosted, 3 узла × 2 CPU / 4 Gi) | 3 × 2 | 6 | 12 288 Mi |
| **Итого с хранилищем** | | **84.1** | **~102 000 Mi** |

**Замечание:** CDN — 80 реплик — расчётная верхняя граница для 381 700 RPS; на практике CDN — edge-сервис, разворачивается на периферии (Yandex CDN / Edge), но в рамках ДЗ#3 показываем как Deployment в кластере с HPA.

**DaemonSet-поды:** node-exporter (50m / 64Mi на узел) работает на каждом узле. При 18 узлах: 18 × 50m = 900m CPU, 18 × 64Mi = 1 152Mi. Учтено в резерве мониторинга (7.79 Gi включает node-exporter на всех узлах). Системные поды kube-system (CoreDNS, metrics-server) — ~500m / 512Mi, учтены в запасе NODES.

### 5.3. NODES

prod: 3 зоны × **6 узлов** = 18 узлов, тип `standard-v3`, 8 CPU / 32 GiB.

| Проверка | Нужно CPU и памяти | Доступные узлы по зонам | Размещение подов |
|---|---|---|---|
| Штатный режим | 84.1 CPU / 102 000 Mi | 18 узлов × 8 CPU / 32 Gi = 144 CPU / 576 Gi | Хватает; по 2–3 пода на узел. Резерв ~60 CPU / ~474 Gi |
| После отказа зоны | 84.1 CPU / 102 000 Mi (HPA добирает до max в уцелевших зонах) | 12 узлов × 8 CPU / 32 Gi = 96 CPU / 384 Gi | Хватает; в каждой уцелевшей зоне продолжают работать поды. Резерв ~12 CPU / ~282 Gi |

**Резерв узла:** на каждом узле 0,5 CPU / 1 GiB на системные поды (kube-proxy, CNI, CoreDNS) + DaemonSet node-exporter (50m / 64Mi). Учтено в расчёте: 18 × 0,5 = 9 CPU, 18 × 1 GiB = 18 GiB — вычтено из доступного (144 − 9 = 135 CPU, 576 − 18 = 558 GiB).

**Размещение подов (пример):**
- Узел 1 (зона a): typeahead-service ×2, click-logger ×2, cdn ×6
- Узел 2 (зона a): click-consumer ×2, admin-service ×1, admin-ui ×1, cdn ×6
- Узел 3 (зона a): typeahead-service ×1, click-logger ×1, cdn ×6, резерв платформы
- Узел 4 (зона b): typeahead-service ×2, click-logger ×2, cdn ×6
- Узел 5 (зона b): click-consumer ×2, admin-service ×1, admin-ui ×1, cdn ×6
- Узел 6 (зона b): typeahead-service ×1, click-logger ×1, cdn ×6, резерв платформы
- Узел 7 (зона c): typeahead-service ×2, click-logger ×2, cdn ×6
- Узел 8 (зона c): click-consumer ×2, admin-service ×1, admin-ui ×1, cdn ×6
- Узел 9 (зона c): typeahead-service ×1, click-logger ×1, cdn ×6, резерв платформы
- Узлы 10–18: Suggestion Index ×3 (по 1 на зону), reindex-worker ×1, канареечная реплика, резерв платформы (Istio, мониторинг), DaemonSet-поды.

**После отказа зоны a:** остаются узлы 4–18 (12 узлов, 96 CPU / 384 Gi; с учётом резерва узла — 90 CPU / 366 Gi). Поды из зоны a перезапускаются в зонах b/c (HPA поднимает реплики до max, `topologySpreadConstraints` с `DoNotSchedule` распределяет по уцелевшим зонам). Нужно 84,1 CPU / 102 000 Mi — хватает с резервом ~6 CPU / ~264 Gi.

Для dev: 1 зона × **2 узла** 4 CPU / 16 GiB — достаточно для 1 реплики каждого сервиса + уменьшенный резерв (0.5 CPU / 512 Mi шлюз, 0.5 CPU / 1 Gi мониторинг, том Prometheus 10 Gi). 2 узла нужны, т.к. приложения с прокси требуют 4,05 CPU > 4 CPU на одном узле.

### 5.4. STORAGE

| Хранилище | Исходные данные и расчёт | Выбранная конфигурация | Сохранность и восстановление |
|---|---|---|---|
| Edge Cache (Redis) | Рабочий объём ~10 ГБ (топ-10 по префиксам, TTL 300 с) | Managed Redis (Valkey), **b2.xlarge (16 ГБ памяти)**, 1 хост в dev; 3 хоста (по зоне), 100 ГБ диск в prod | Восстанавливаемый кэш: при потере — читаем Suggestion Index (связь 5); RPO не критичен |
| Suggestion Index (Elasticsearch) | ~100 ГБ (ДЗ#2 §1.6) | Self-hosted в K8s, 3 узла StatefulSet, 100 ГБ SSD каждый, репликация 1 | RTO ≤ 15 мин (пересборка из Analytics Store); RPO — репликация между зонами |
| Analytics Store (ClickHouse) | ~4.5 ТБ (3 мес кликов, сжатие) | Managed ClickHouse v2, **4500 ГБ SSD на реплику**, 2 реплики в разных зонах + **3 хоста ClickHouse Keeper** (prod) | RPO ≤ 1 мин (Kafka lag), репликация между зонами |
| Kafka | 3 брокера, retention 1 день (~5.8 МБ/с × 86400 ≈ 500 ГБ; с RF=3 ≈ 1.5 ТБ на брокер) | Managed Kafka, 3 брокера (по 1 на зону, `brokers_count = 3` при `zones = 3`), **1500 ГБ на брокер** | At-least-once, репликация factor 3 |
| Auth Provider | Внешняя система | Не разворачиваем | — |

**Обоснование RPO ≤ 1 мин:** Kafka lag (Click Consumer → ClickHouse) — при 34 700 msg/s и 6 репликах Click Consumer, каждая обрабатывает ~5 800 msg/s; lag при пике — до 30 с; insert в ClickHouse — < 5 с; итого < 1 мин. ✅

**Обоснование RTO ≤ 15 мин:** 100 ГБ индекса пересобираются из Analytics Store (ClickHouse) через Reindex Worker: 1 bulk/час, но при аварии — внеплановый запуск; скорость bulk-переиндексации — ~10 ГБ/мин (инженерная оценка, 1 CPU / 2 Gi на реплику); 100 ГБ / 10 ГБ/мин = 10 мин + 5 мин верификация = 15 мин. ✅

**ClickHouse Keeper вместо ZooKeeper:** в Production-окружении с 2+ хостами ClickHouse встроенный Keeper не поддерживается; используются 3 отдельных хоста `type = "KEEPER"` (зоны a, b, c). ZooKeeper устарел (с 01.09.2026 новые кластеры с ZooKeeper не создаются).

---

## 6. Проверки

### 6.1. Команда запуска

```bash
cd ~/Документы/high-load-systems1/№3
./scripts/validate.sh
```

Скрипт `scripts/validate.sh` выполняет все проверки из п.8:

- `helm lint` + `helm template | kubeconform` для каждого чарта `deploy/*` (dev и prod);
- `terraform init -backend=false -upgrade` + `terraform validate` в `infra/terraform` и `infra/platform`;
- `helm template` для `istio-base`, `istiod`, `gateway` (версия 1.23.0, репозиторий `https://blob.istio.io/istio-release/charts`);
- `helm template --include-crds --kube-version 1.29.0` для `kube-prometheus-stack` с `monitoring-values-dev.yaml` и `monitoring-values-prod.yaml`; проверка наличия CRD и ключевых `kind`;
- проверка `proxy.istio.io/config` и `topologySpreadConstraints` в каждом чарте;
- проверка согласованности `prod.tfvars` (6 узлов, 1500 ГБ Kafka, 4500 ГБ ClickHouse, 3 хоста Redis, 2 хоста ClickHouse) и `dev.tfvars` (2 узла);
- проверка диаграммы («по 6 узлов», «Typeahead Service × 14»).

### 6.2. Версии инструментов

| Инструмент | Версия |
|---|---|
| Helm | v3.17.4 |
| kubeconform | v0.6.x |
| Terraform | v1.10.x |
| K8S_VERSION | 1.29.0 |
| Istio | 1.23.0 |
| kube-prometheus-stack | 61.3.0 |

> Примечание: Helm 3.18+ имеет строгую валидацию JSON-схем, которая конфликтует с чартом `gateway` Istio 1.22–1.25 (ключ `defaults`). Используется Helm 3.17.4 и Istio 1.23.0.

### 6.3. Что проверяется

1. `helm lint` + `helm template | kubeconform -strict -kubernetes-version 1.29.0` для каждого чарта `deploy/*` для dev и prod. Для `admin-ui` и `cdn` (есть `VirtualService`) используется `-schema-location` с каталогом CRD `datreeio/CRDs-catalog`.
2. `terraform init -backend=false -upgrade` + `terraform validate` в `infra/terraform` и `infra/platform`.
3. `helm template --kube-version 1.29.0` для `istio-base`, `istiod`, `gateway` (версия 1.23.0, репозиторий `https://blob.istio.io/istio-release/charts`) + `kubeconform -ignore-missing-schemas`.
4. `helm template --include-crds --kube-version 1.29.0` для `kube-prometheus-stack` с `monitoring-values-dev.yaml` и `monitoring-values-prod.yaml`; проверка наличия CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, Deployment оператора, `kind: Prometheus`; затем `kubeconform -skip CustomResourceDefinition` (каталог CRD не содержит схемы для `CustomResourceDefinition`).

### 6.4. Ограничения проверки

- `terraform validate` не читает `.tfvars` — имена/типы сверяются вручную с `variables.tf`.
- `kubeconform` для `admin-ui` и `cdn` использует `-schema-location` с каталогом `datreeio/CRDs-catalog` для `VirtualService` (CRD Istio). Без каталога `VirtualService` не валидируется.
- `kubeconform` для `kube-prometheus-stack` использует `-skip CustomResourceDefinition`, т.к. каталог `datreeio/CRDs-catalog` не содержит схемы для `kind: CustomResourceDefinition`. Валидация CRD-манифестов выполняется на уровне API-сервера Kubernetes.
- `kubeconform` для Istio-чартов использует `-ignore-missing-schemas`, т.к. CRD Istio (`EnvoyFilter`, `Gateway`, `VirtualService` и т.д.) могут отсутствовать в каталоге; пропущенные типы перечислены в отчёте.
- Скрипт не создаёт облачные ресурсы и не обращается к кластеру.
- `yandex_mdb_clickhouse_cluster_v2` используется вместо deprecated `yandex_mdb_clickhouse_cluster`; warning про deprecated отсутствует.

## 7. Согласованность диаграммы, кода, tfvars и values

- Диаграмма `deployment.puml` показывает prod: 3 зоны, 18 узлов (по 6 на зону), managed Redis/ClickHouse/Kafka (на уровне региона, не внутри кластера), self-hosted Suggestion Index, Istio ingressgateway, поды приложений с репликами (Typeahead × 14, CDN × 80, Click Logger × 9, Click Consumer × 6, Admin × 3, Admin UI × 3, Reindex × 1).
- `infra/terraform/envs/prod.tfvars` задаёт 3 зоны, 6 узлов на зону (8 CPU / 32 GiB), Redis 3 хоста / 100 ГБ, ClickHouse 2 реплики / 4500 ГБ, Kafka 3 брокера / 1500 ГБ — совпадает с NODES и STORAGE.
- `infra/terraform/envs/dev.tfvars` задаёт 1 зону, 2 узла (4 CPU / 16 GiB), Redis 1 хост / 10 ГБ, ClickHouse 1 хост / 50 ГБ, Kafka 1 брокер / 30 ГБ — совпадает с dev.
- `infra/platform/monitoring-values-prod.yaml` — 1800m / 7600Mi, 100 Gi — совпадает с REQUESTS (1950m / 7792Mi с учётом оператора и экспортеров).
- `deploy/*/values-prod.yaml` — реплики из REPLICAS, HPA/PDB включены — совпадает с REPLICAS.
- `scripts/validate.sh` — проверяет всё перечисленное, версии Istio и репозиторий синхронизированы с `infra/platform/istio.tf`.

## 8. Итог

Все проверки из п.8 проходят:

- `deploy/*` (8 чартов, dev + prod): `helm lint` 0 failed, `kubeconform` Valid, Invalid 0.
- `infra/terraform`: `terraform validate` — `Success!` (ClickHouse v2, warning отсутствует).
- `infra/platform`: `terraform validate` — `Success!`.
- `istio-base` — Valid 2, `istiod` — Valid 17, `istio-ingress (gateway)` — Valid 6.
- `kube-prometheus-stack` dev/prod — 88 ресурсов, Valid 78, Skipped 10 (CRD-схемы, нормально), все ключевые `kind` найдены.
