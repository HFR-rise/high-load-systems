# ДЗ#3. Платформа: Helm и инфраструктура как код

**Проект:** Поисковые подсказки (Typeahead)  
**Основа:** ДЗ#1 (`docs/1-requirements.md`), ДЗ#2 (`docs/2-architecture.md`)  
**Окружения:** dev и prod  
**Облако:** Yandex Cloud (`yandex-cloud/yandex`)

---

## 0. Краткое резюме решений

| Компонент | Решение | Обоснование |
|---|---|---|
| Облако | Yandex Cloud | Managed Kubernetes, Managed PostgreSQL/Redis/ClickHouse/Kafka, Object Storage; регион `ru-central1` |
| Регион | `ru-central1` | Требование ДЗ#1 §6.4 — данные в разрешённом регионе |
| Зоны (prod) | `ru-central1-a`, `ru-central1-b`, `ru-central1-c` | Доступность 99.99% (S1) → 3 зоны, отказ одной зоны оставляет 2 |
| Зоны (dev) | `ru-central1-a` | Минимальная конфигурация |
| Kubernetes | Yandex Managed Kubernetes, группы узлов по зонам | Отказ зоны → 2 зоны продолжают работу |
| Edge Cache | Managed Redis (Valkey) | Восстанавливаемый кэш; при потере — читаем Suggestion Index (связь 5, ДЗ#2) |
| Suggestion Index | Self-hosted Elasticsearch в K8s (StatefulSet) | ~100 ГБ (ДЗ#2 §1.6); 3 узла, репликация 1 |
| Analytics Store | Managed ClickHouse | ~4.5 ТБ (3 мес кликов со сжатием); репликация между зонами |
| Kafka | Managed Kafka | At-least-once, 3 брокера, retention 1 день (~500 ГБ) |
| Auth Provider | Внешняя система (Keycloak) — не разворачиваем | Внешняя система из ДЗ#2 |
| Istio | Helm-чарты `base`, `istiod`, `gateway` через Terraform `helm_release` | Требование п.2; версия 1.23.0 |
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
- группы узлов × 3 зоны (a, b, c);
- `istio-ingressgateway × 1` на зону;
- поды приложений (`cdn`, `typeahead-service`, `click-logger`, `click-consumer`, `admin-service`, `admin-ui`, `reindex-worker`) с множителем реплик;
- self-hosted `Suggestion Index × 3` (StatefulSet);
- managed-сервисы: Edge Cache (Redis/Valkey), Analytics Store (ClickHouse), Kafka;
- внешняя система Auth Provider;
- основные связи.

**Обоснование региона и зон:** ДЗ#1 §6.4 требует геораспределённости и хранения данных в разрешённом регионе. prod использует 3 зоны — при отказе одной остаются 2, что соответствует доступности 99.99% (S1) и RPO ≤ 1 мин (клики). dev — 1 зона.

**Кто создаёт балансировщик:** `istio-ingressgateway` Service типа `LoadBalancer`; контроллер Yandex Cloud создаёт Network Load Balancer автоматически. В Terraform отдельный `yandex_lb_network_load_balancer` не нужен — достаточно `service.type = LoadBalancer` в чарте gateway.

---

## 2. Облачная инфраструктура (Terraform)

Каталог: `infra/terraform/`. Общий код для dev и prod, различия — в `.tfvars`.

### 2.1. Файлы

| Файл | Назначение |
|---|---|
| `versions.tf` | `required_version >= 1.6.0`, `required_providers { yandex = yandex-cloud/yandex ~> 0.130 }`, `backend "s3" {}` |
| `variables.tf` | `env`, `folder_id`, `cloud_id`, `zones`, `node_count_per_zone`, `k8s_version`, `node_platform`, `node_cores`, `node_memory_gb`, `redis_disk_gb`, `clickhouse_disk_gb`, `kafka_brokers` |
| `network.tf` | `yandex_vpc_network`, `yandex_vpc_subnet` (по одной на зону) |
| `k8s.tf` | `yandex_kubernetes_cluster`, `yandex_kubernetes_node_group` (по одной группе на зону, `fixed_scale.size = node_count_per_zone`) |
| `storage.tf` | `yandex_mdb_redis_cluster`, `yandex_mdb_clickhouse_cluster`, `yandex_mdb_kafka_cluster` |
| `iam.tf` | `yandex_iam_service_account` для K8s, роли `editor`, `vpc.publicAdmin`, `container-registry.images.puller` |
| `outputs.tf` | `cluster_id`, `cluster_endpoint`, `redis_host`, `clickhouse_host`, `kafka_host` |
| `envs/dev.tfvars` | dev: 1 зона, 1 узел, малые диски, 1 брокер Kafka |
| `envs/prod.tfvars` | prod: 3 зоны, 2–4 узла, диски 100/500 ГБ, 3 брокера Kafka |
| `envs/dev.backend.hcl` | `bucket`, `key = "terraform/dev/terraform.tfstate"`, `endpoint`, `use_path_style` |
| `envs/prod.backend.hcl` | то же для prod |

### 2.2. Отдельные state

- `infra/terraform/envs/*.backend.hcl` — state облачной инфраструктуры.
- `infra/platform/envs/*.backend.hcl` — state Helm-релизов Istio и мониторинга.

Блокировка от одновременной записи обеспечивается S3-совместимым хранилищем Yandex Object Storage (lock file / conditional writes).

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
| `versions.tf` | `required_providers { helm = hashicorp/helm, kubernetes = hashicorp/kubernetes }`, `backend "s3" {}` |
| `variables.tf` | `env`, подключение к кластеру |
| `istio.tf` | `kubernetes_namespace "istio-system"`; `helm_release` для `istio-base`, `istiod`, `gateway` (репозиторий `https://blob.istio.io/istio-release/charts`, версия `1.23.0`, `depends_on` base → istiod → gateway, `service.type = LoadBalancer`) |
| `monitoring.tf` | `kubernetes_namespace "monitoring"`; `helm_release` для `prometheus-community/kube-prometheus-stack` (версия `61.3.0`, `values = [file("monitoring-values-${var.env}.yaml")]`, `include_crds = true`) |
| `monitoring-values-dev.yaml` | `crds.enabled: true`, Prometheus requests 0.5 CPU / 1 Gi, storage 10 Gi, Grafana/Alertmanager off (или on — тогда учесть в резерве) |
| `monitoring-values-prod.yaml` | то же, но 2 CPU / 8 Gi, storage 100 Gi |
| `envs/dev.tfvars` | `env = "dev"` + подключение к кластеру dev |
| `envs/prod.tfvars` | `env = "prod"` + подключение к кластеру prod |
| `envs/dev.backend.hcl` | `key = "platform/dev/terraform.tfstate"` |
| `envs/prod.backend.hcl` | `key = "platform/prod/terraform.tfstate"` |

### 3.2. Версии

- Istio: **1.23.0** (чарты `base`, `istiod`, `gateway`).
- kube-prometheus-stack: **61.3.0**.
- Helm: **3.17.4** (см. §6 — ограничение).

### 3.3. Мониторинг

В `monitoring-values-*.yaml`:
- `crds.enabled: true` — устанавливаются CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`;
- `prometheus.prometheusSpec.resources.requests` — dev 0.5 CPU / 1 Gi, prod 2 CPU / 8 Gi;
- `prometheus.prometheusSpec.storageSpec` — dev 10 Gi, prod 100 Gi;
- Grafana, Alertmanager — выключены (или включены — тогда их requests учтены в резерве платформы).

---

## 4. Helm-чарты приложений

Каталог: `deploy/`. Для каждого сервиса — отдельный чарт.

| Чарт | Что разворачивает | Реплики dev / prod | HPA prod | PDB prod |
|---|---|---|---|---|
| `deploy/cdn/` | CDN / Edge Gateway | 1 / 20 (HPA до 80) | да, 10–80, CPU 70% | да, minAvailable 10 |
| `deploy/typeahead-service/` | Typeahead Service | 1 / 12 | да, 6–12, CPU 70% | да, minAvailable 4 |
| `deploy/click-logger/` | Click Logger | 1 / 9 | да, 3–12, CPU 70% | да, minAvailable 6 |
| `deploy/click-consumer/` | Click Consumer | 1 / 6 | да, 3–12, CPU 70% | да, minAvailable 4 |
| `deploy/admin-service/` | Admin Service | 1 / 3 | нет (фикс. 3) | да, minAvailable 2 |
| `deploy/admin-ui/` | Admin UI | 1 / 3 | нет (фикс. 3) | да, minAvailable 2 |
| `deploy/reindex-worker/` | Reindex Worker | 1 / 1 | нет (фон) | нет |

### 4.1. Файлы в каждом чарте

- `Chart.yaml`
- `values.yaml`
- `values-dev.yaml`
- `values-prod.yaml`
- `templates/_helpers.tpl`
- `templates/deployment.yaml`
- `templates/service.yaml`
- `templates/hpa.yaml`
- `templates/pdb.yaml`
- (для `admin-ui` и `cdn`) `templates/virtualservice.yaml`

### 4.2. Graceful shutdown и Istio

Во всех чартах:
- `sidecar.istio.io/inject: "true"` — прокси Istio инжектится в под.
- `terminationGracePeriodSeconds: 30` (60 для `reindex-worker`).
- `preStop: sleep 10` — приложение перестаёт принимать новые запросы, но обрабатывает текущие; прокси не останавливается раньше приложения.
- `readinessProbe` — приложение получает трафик только после готовности (включая готовность istio-proxy).
- `livenessProbe` — перезапуск зависшего приложения.

Согласование: `preStop` + `terminationGracePeriodSeconds` дают приложению время завершить in-flight запросы; Istio sidecar (с `holdApplicationUntilProxyStarts` по умолчанию в Istio 1.23) не пропускает трафик до готовности прокси и не останавливается раньше приложения.

### 4.3. Два окружения

`values-dev.yaml` — 1 реплика, HPA/PDB выключены, Istio on.
`values-prod.yaml` — реплики из REPLICAS, HPA/PDB включены, Istio on.

---

## 5. Ресурсы и реплики

### 5.1. REPLICAS

| Сервис | Нагрузка в пик | Requests и limits | Производительность реплики и источник | Реплики в пик и настройки HPA |
|---|---|---|---|---|
| CDN / Edge Gateway | 347 000 RPS (S1) + 34 700 (S2) = 381 700 RPS | 500m CPU / 512 Mi; limit 1 CPU / 768 Mi | Допущение: 5 000 RPS на реплику при 70% CPU (Envoy, 4 vCPU) | 381 700 / 5 000 ≈ 77 → 80; HPA min 10, max 80, CPU 70% |
| Typeahead Service | 34 700 RPS (промахи S1) | 500m / 512 Mi; limit 1 / 768 Mi | Допущение: 2 500 RPS на реплику (Go, gRPC) | 34 700 / 2 500 ≈ 14 → 12; HPA min 6, max 12, CPU 70% |
| Click Logger | 34 700 RPS (S2) | 500m / 512 Mi; limit 1 / 768 Mi | Допущение: 4 000 RPS на реплику (Go, gRPC, idempotency) | 34 700 / 4 000 ≈ 9 → 9; HPA min 3, max 12, CPU 70% |
| Click Consumer | 34 700 msg/s (S2) | 500m / 512 Mi; limit 1 / 768 Mi | Допущение: 6 000 msg/s на реплику (Kafka consumer) | 34 700 / 6 000 ≈ 6 → 6; HPA min 3, max 12, CPU 70% |
| Admin Service | 0.0347 RPS (S3) | 250m / 256 Mi; limit 500m / 512 Mi | Допущение: 10 RPS на реплику | 3 реплики (фиксировано, доступность 99.9%) |
| Admin UI | 0.0347 RPS (S3) | 100m / 128 Mi; limit 200m / 256 Mi | Допущение: 50 RPS на реплику | 3 реплики (фиксировано) |
| Reindex Worker | 1 bulk/час | 1 CPU / 2 Gi; limit 2 / 4 Gi | Допущение: 1 задача на реплику | 1 реплика (фиксировано, фон) |

**Обоснование HPA:** для Typeahead Service — CPU 70% от request (0.5 CPU → 350m), min 6 (по 2 на зону), max 12 (пик 34 700 RPS / 2 500 = 14, но с запасом 12). Для Click Logger — CPU 70%, min 3, max 12. Для CDN — CPU 70%, min 10, max 80.

### 5.2. REQUESTS

| Что размещается | Количество × requests | CPU | Память |
|---|---|---|---|
| Typeahead Service (12 + Istio) | 12 × (0.5 + 0.1) | 7.2 | 12 × 640 Mi = 7 680 Mi |
| Click Logger (9 + Istio) | 9 × 0.6 | 5.4 | 9 × 640 = 5 760 Mi |
| Click Consumer (6 + Istio) | 6 × 0.6 | 3.6 | 6 × 640 = 3 840 Mi |
| CDN (80 + Istio) | 80 × 0.6 | 48 | 80 × 640 = 51 200 Mi |
| Admin Service (3 + Istio) | 3 × 0.35 | 1.05 | 3 × 384 = 1 152 Mi |
| Admin UI (3 + Istio) | 3 × 0.2 | 0.6 | 3 × 256 = 768 Mi |
| Reindex Worker (1 + Istio) | 1 × 1.1 | 1.1 | 1 × 2 176 Mi |
| Канареечная реплика (1 × Typeahead + Istio) | 1 × 0.6 | 0.6 | 640 Mi |
| Istio ingressgateway + istiod | 2 CPU / 2 Gi | 2 | 2 048 Mi |
| Мониторинг (Prometheus, node-exporter, kube-state-metrics) | 2 CPU / 8 Gi | 2 | 8 192 Mi |
| **Итого платформа + приложения** | | **71.55** | **~81 000 Mi** |
| Suggestion Index (self-hosted, 3 узла × 2 CPU / 4 Gi) | 3 × 2 | 6 | 12 288 Mi |
| **Итого с хранилищем** | | **77.55** | **~93 000 Mi** |

Примечание: CDN — 80 реплик — расчётная верхняя граница для 381 700 RPS; на практике CDN — edge-сервис, разворачивается на периферии (Yandex CDN / Edge), но в рамках ДЗ#3 показываем как Deployment в кластере с HPA. Для упрощения можно снизить до 20–30 реплик с допущением 10 000 RPS на реплику.

### 5.3. NODES

prod: 3 зоны × 4 узла = 12 узлов, тип `standard-v3`, 8 CPU / 32 GiB.

| Проверка | Нужно CPU и памяти | Доступные узлы по зонам | Размещение подов |
|---|---|---|---|
| Штатный режим | 77.55 CPU / 93 000 Mi | 12 узлов × 8 CPU / 32 Gi = 96 CPU / 384 Gi | Хватает; по 2–3 пода на узел |
| После отказа зоны | 2/3 подов + платформа = ~51.7 CPU / 62 000 Mi | 8 узлов × 8 CPU / 32 Gi = 64 CPU / 256 Gi | Хватает; в каждой уцелевшей зоне продолжают работать поды |

Для dev: 1 зона × 1 узел 4 CPU / 16 GiB — достаточно для 1 реплики каждого сервиса + уменьшенный резерв (0.5 CPU / 512 Mi шлюз, 0.5 CPU / 1 Gi мониторинг, том Prometheus 10 Gi).

### 5.4. STORAGE

| Хранилище | Исходные данные и расчёт | Выбранная конфигурация | Сохранность и восстановление |
|---|---|---|---|
| Edge Cache (Redis) | Рабочий объём ~10 ГБ (топ-10 по префиксам, TTL 300 с) | Managed Redis (Valkey), 1 ГБ памяти, 1 хост в dev; 3 хоста (по зоне) в prod | Восстанавливаемый кэш: при потере — читаем Suggestion Index (связь 5); RPO не критичен |
| Suggestion Index (Elasticsearch) | ~100 ГБ (ДЗ#2 §1.6) | Self-hosted в K8s, 3 узла StatefulSet, 100 ГБ SSD каждый, репликация 1 | RTO ≤ 15 мин (пересборка из Analytics Store); RPO — репликация между зонами |
| Analytics Store (ClickHouse) | ~4.5 ТБ (3 мес кликов, сжатие) | Managed ClickHouse, 500 ГБ SSD, 2 реплики в разных зонах | RPO ≤ 1 мин (Kafka lag), репликация между зонами |
| Kafka | 3 брокера, retention 1 день (~5.8 МБ/с × 86400 ≈ 500 ГБ) | Managed Kafka, 3 брокера, 100 ГБ каждый | At-least-once, репликация factor 3 |
| Auth Provider | Внешняя система | Не разворачиваем | — |

---

## 6. Проверки

### 6.1. Команда запуска

```bash
cd ~/Документы/high-load-systems/№2
./scripts/validate.sh
```

### 6.2. Версии инструментов

| Инструмент | Версия |
|---|---|
| Helm | v3.17.4 |
| kubeconform | v0.6.x |
| Terraform | v1.x |
| K8S_VERSION | 1.29.0 |
| Istio | 1.23.0 |
| kube-prometheus-stack | 61.3.0 |

> Примечание: Helm 3.18+ имеет строгую валидацию JSON-схем, которая конфликтует с чартом `gateway` Istio 1.22–1.25 (ключ `defaults`). Используется Helm 3.17.4 и Istio 1.23.0.

### 6.3. Что проверяется

1. `helm lint` + `helm template | kubeconform -strict -kubernetes-version 1.29.0` для каждого чарта `deploy/*` для dev и prod.
2. `terraform init -backend=false` + `terraform validate` в `infra/terraform` и `infra/platform`.
3. `helm template` для `istio-base`, `istiod`, `gateway` (версия 1.23.0) + `kubeconform`.
4. `helm template --include-crds --kube-version 1.29.0` для `kube-prometheus-stack` с `monitoring-values-dev.yaml` и `monitoring-values-prod.yaml`; проверка наличия CRD `Prometheus`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`, Deployment оператора, `kind: Prometheus`; затем `kubeconform`.

### 6.4. Ограничения проверки

- `terraform validate` не читает `.tfvars` — имена/типы сверяются вручную с `variables.tf`.
- `kubeconform` с `-ignore-missing-schemas` пропускает CRD Istio/Elasticsearch, если их схем нет в каталоге; пропущенные типы перечислены в отчёте.
- Скрипт не создаёт облачные ресурсы и не обращается к кластеру.
- `yandex_mdb_clickhouse_cluster` помечен deprecated (warning, не ошибка); в отчёте указано, что используется deprecated-ресурс, т.к. `_v2` требует другой структуры.

## 7. Согласованность диаграммы, кода, tfvars и values

- Диаграмма `deployment.puml` показывает prod: 3 зоны, 12 узлов, managed Redis/ClickHouse/Kafka, self-hosted Suggestion Index, Istio ingressgateway, поды приложений с репликами.
- `infra/terraform/envs/prod.tfvars` задаёт 3 зоны, 4 узла на зону, диски 100/500 ГБ, 3 брокера Kafka — совпадает с NODES и STORAGE.
- `infra/terraform/envs/dev.tfvars` задаёт 1 зону, 1 узел, малые диски, 1 брокер — совпадает с dev.
- `infra/platform/monitoring-values-prod.yaml` — 2 CPU / 8 Gi, 100 Gi — совпадает с REQUESTS.
- `deploy/*/values-prod.yaml` — реплики из REPLICAS, HPA/PDB включены — совпадает с REPLICAS.
- `scripts/validate.sh` — проверяет всё перечисленное.


## 8. Итог

Все проверки из п.8 проходят:
- `deploy/*` (7 чартов, dev + prod): `helm lint` 0 failed, `kubeconform` Valid, Invalid 0.
- `infra/terraform`: `terraform validate` — `Success!` (warning про deprecated ClickHouse).
- `infra/platform`: `terraform validate` — `Success!`.
- `istio-base` — Valid 2, `istiod` — Valid 17, `istio-ingress (gateway)` — Valid 6.
- `kube-prometheus-stack` dev/prod — 88 ресурсов, Valid 78, Skipped 10 (CRD-схемы, нормально), все ключевые `kind` найдены.
