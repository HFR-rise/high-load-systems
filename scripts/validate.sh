#!/usr/bin/env bash
# scripts/validate.sh — проверки ДЗ#3 (п.8)
# Запуск из корня репозитория: ./scripts/validate.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG="$ROOT/validate.log"
: > "$LOG"

K8S_VERSION="${K8S_VERSION:-1.29.0}"
TF_BIN="${TF_BIN:-terraform}"
CRDS_CATALOG="${CRDS_CATALOG:-https://raw.githubusercontent.com/datreeio/CRDs-catalog/main}"

# Версии и репозитории — синхронизированы с infra/platform/istio.tf и monitoring.tf
ISTIO_REPO="https://blob.istio.io/istio-release/charts"
ISTIO_VERSION="1.23.0"
PROM_REPO="https://prometheus-community.github.io/helm-charts"
PROM_CHART="kube-prometheus-stack"
PROM_VERSION="61.3.0"

SCHEMA_LOCATIONS=(
  -schema-location default
  -schema-location "${CRDS_CATALOG}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
)

FAILED=0
log() { echo "$*" | tee -a "$LOG"; }
fail() { log "FAIL: $*"; FAILED=1; }

log "==> root: $ROOT"
log "==> K8S_VERSION: $K8S_VERSION"
log "==> TF_BIN: $TF_BIN"
log ""

# ---------- 0. Инструменты ----------
log "=== 0. Инструменты ==="
for tool in helm kubeconform "$TF_BIN"; do
  if command -v "$tool" >/dev/null 2>&1; then
    log "OK: $tool -> $(command -v "$tool")"
  else
    fail "MISSING: $tool"
  fi
done

# ---------- 1. deploy/* ----------
log ""
log "=== 1. deploy/ ==="
if [ ! -d "$ROOT/deploy" ]; then
  fail "MISSING: $ROOT/deploy"
else
  for chart in "$ROOT/deploy"/*/; do
    [ -d "$chart" ] || continue
    name="$(basename "$chart")"
    log ""
    log "--- $name ---"

    for env in dev prod; do
      values="$chart/values-$env.yaml"
      if [ ! -f "$values" ]; then
        log "SKIP: нет $values"
        continue
      fi

      log "[$name/$env] helm lint"
      if helm lint "$chart" -f "$values" >>"$LOG" 2>&1; then
        log "    OK"
      else
        fail "[$name/$env] helm lint"
      fi

      tmp="$ROOT/.tmp-$name-$env.yaml"
      if helm template "$name" "$chart" -f "$values" >"$tmp" 2>>"$LOG"; then
        log "[$name/$env] helm template OK ($(wc -c < "$tmp") байт)"
        log "[$name/$env] kubeconform"
        if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
          "${SCHEMA_LOCATIONS[@]}" < "$tmp" >>"$LOG" 2>&1; then
          log "    OK"
        else
          fail "[$name/$env] kubeconform"
        fi

        # Для suggestion-index проверяем наличие StatefulSet
        if [ "$name" = "suggestion-index" ]; then
          if grep -q "kind: StatefulSet" "$tmp"; then
            log "    OK: StatefulSet"
          else
            fail "[$name/$env] MISSING StatefulSet"
          fi
        fi

        # Проверка аннотации proxy.istio.io/config (graceful shutdown + proxy readiness)
        if grep -q 'proxy.istio.io/config' "$tmp"; then
          log "    OK: proxy.istio.io/config"
        else
          fail "[$name/$env] MISSING proxy.istio.io/config"
        fi

        # Проверка topologySpreadConstraints (распределение по зонам)
        if grep -q 'topologySpreadConstraints' "$tmp"; then
          log "    OK: topologySpreadConstraints"
        else
          fail "[$name/$env] MISSING topologySpreadConstraints"
        fi
      else
        fail "[$name/$env] helm template"
      fi
      rm -f "$tmp"
    done
  done
fi

# ---------- 2. Terraform ----------
log ""
log "=== 2. Terraform ==="
for dir in "$ROOT/infra/terraform" "$ROOT/infra/platform"; do
  if [ ! -d "$dir" ]; then
    fail "MISSING: $dir"
    continue
  fi
  log ""
  log "--- $dir ---"
  log "[init -backend=false -upgrade]"
  if (cd "$dir" && "$TF_BIN" init -backend=false -upgrade) >>"$LOG" 2>&1; then
    log "    OK"
  else
    fail "[$dir] init"
  fi
  log "[validate]"
  if (cd "$dir" && "$TF_BIN" validate) >>"$LOG" 2>&1; then
    log "    OK"
  else
    fail "[$dir] validate"
  fi
done

# ---------- 3. Istio ----------
log ""
log "=== 3. Istio ==="
for spec in "istio-base:base" "istiod:istiod" "istio-ingress:gateway"; do
  release="${spec%%:*}"; chart="${spec##*:}"
  log ""
  log "--- $release ($chart) ---"
  tmp="$ROOT/.tmp-istio-$release.yaml"
  if helm template "$release" "$chart" \
    --repo "$ISTIO_REPO" --version "$ISTIO_VERSION" \
    --namespace istio-system \
    --kube-version "$K8S_VERSION" \
    >"$tmp" 2>>"$LOG"; then
    log "    helm template OK ($(wc -c < "$tmp") байт)"
    if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      -ignore-missing-schemas < "$tmp" >>"$LOG" 2>&1; then
      log "    kubeconform OK"
    else
      fail "[istio/$release] kubeconform"
    fi
  else
    fail "[istio/$release] helm template"
  fi
  rm -f "$tmp"
done

# ---------- 4. kube-prometheus-stack ----------
log ""
log "=== 4. kube-prometheus-stack ==="
for env in dev prod; do
  values="$ROOT/infra/platform/monitoring-values-$env.yaml"
  if [ ! -f "$values" ]; then
    log "SKIP: нет $values"
    continue
  fi
  log ""
  log "--- monitoring/$env ---"

  # Проверка crds.enabled
  if grep -q '^crds:' "$values" && grep -q 'enabled: true' "$values"; then
    log "    OK: crds.enabled: true"
  else
    fail "[monitoring/$env] crds.enabled: true отсутствует"
  fi

  tmp="$ROOT/.tmp-prom-$env.yaml"
  if helm template kube-prometheus-stack "$PROM_CHART" \
    --repo "$PROM_REPO" --version "$PROM_VERSION" --namespace monitoring \
    --include-crds --kube-version "$K8S_VERSION" \
    -f "$values" >"$tmp" 2>>"$LOG"; then
    log "    helm template OK ($(wc -c < "$tmp") байт)"

    for kind in "kind: Prometheus" "kind: ServiceMonitor" "kind: PodMonitor" "kind: PrometheusRule" "kind: Deployment" "kind: CustomResourceDefinition"; do
      if grep -q "$kind" "$tmp"; then
        log "    OK: $kind"
      else
        fail "[monitoring/$env] MISSING $kind"
      fi
    done

    log "[monitoring/$env] kubeconform"
    if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      -skip CustomResourceDefinition \
      "${SCHEMA_LOCATIONS[@]}" < "$tmp" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[monitoring/$env] kubeconform"
    fi
  else
    fail "[monitoring/$env] helm template"
  fi
  rm -f "$tmp"
done

# ---------- 5. Диаграмма ----------
log ""
log "=== 5. Диаграмма ==="
if [ -f "$ROOT/docs/diagrams/deployment.puml" ] || [ -f "$ROOT/docs/diagrams/deployment.drawio" ]; then
  log "OK: docs/diagrams/deployment.puml или deployment.drawio существует"
else
  fail "MISSING: docs/diagrams/deployment.puml или deployment.drawio"
fi

# ---------- 6. Согласованность версий ----------
log ""
log "=== 6. Согласованность версий ==="
if grep -q "ISTIO_VERSION=\"$ISTIO_VERSION\"" "$0" && grep -q "version    = \"$ISTIO_VERSION\"" "$ROOT/infra/platform/istio.tf"; then
  log "OK: Istio $ISTIO_VERSION согласован с istio.tf"
else
  fail "Istio версия в validate.sh не совпадает с istio.tf"
fi

# ---------- 7. Согласованность tfvars (NODES/STORAGE) ----------
log ""
log "=== 7. Согласованность tfvars ==="
PROD_TFVARS="$ROOT/infra/terraform/envs/prod.tfvars"
DEV_TFVARS="$ROOT/infra/terraform/envs/dev.tfvars"
if [ -f "$PROD_TFVARS" ]; then
  if grep -q "node_count_per_zone = 6" "$PROD_TFVARS"; then
    log "OK: prod.tfvars node_count_per_zone = 6"
  else
    fail "prod.tfvars: node_count_per_zone != 6 (ожидается 6 для 18 узлов)"
  fi
  if grep -q "kafka_disk_gb       = 1500" "$PROD_TFVARS"; then
    log "OK: prod.tfvars kafka_disk_gb = 1500"
  else
    fail "prod.tfvars: kafka_disk_gb != 1500"
  fi
  if grep -q "clickhouse_disk_gb  = 4500" "$PROD_TFVARS"; then
    log "OK: prod.tfvars clickhouse_disk_gb = 4500"
  else
    fail "prod.tfvars: clickhouse_disk_gb != 4500"
  fi
  if grep -q "redis_hosts         = 3" "$PROD_TFVARS"; then
    log "OK: prod.tfvars redis_hosts = 3"
  else
    fail "prod.tfvars: redis_hosts != 3"
  fi
  if grep -q "clickhouse_hosts    = 2" "$PROD_TFVARS"; then
    log "OK: prod.tfvars clickhouse_hosts = 2"
  else
    fail "prod.tfvars: clickhouse_hosts != 2"
  fi
else
  fail "MISSING: $PROD_TFVARS"
fi
if [ -f "$DEV_TFVARS" ]; then
  if grep -q "node_count_per_zone = 2" "$DEV_TFVARS"; then
    log "OK: dev.tfvars node_count_per_zone = 2"
  else
    fail "dev.tfvars: node_count_per_zone != 2 (ожидается 2 для dev)"
  fi
else
  fail "MISSING: $DEV_TFVARS"
fi

# ---------- 8. Согласованность диаграммы ----------
log ""
log "=== 8. Согласованность диаграммы ==="
DIAG="$ROOT/docs/diagrams/deployment.puml"
if [ -f "$DIAG" ]; then
  if grep -q "по 6 узлов" "$DIAG"; then
    log "OK: диаграмма: по 6 узлов в каждой зоне"
  else
    fail "диаграмма: не найдено 'по 6 узлов' (синхронизация с prod.tfvars)"
  fi
  if grep -q "Typeahead Service × 14" "$DIAG"; then
    log "OK: диаграмма: Typeahead Service × 14"
  else
    fail "диаграмма: Typeahead Service × 14 не найдено"
  fi
else
  fail "MISSING: $DIAG"
fi

log ""
if [ $FAILED -eq 0 ]; then
  log "=== ВСЕ ПРОВЕРКИ ПРОШЛИ ==="
else
  log "=== ЕСТЬ ОШИБКИ (см. $LOG) ==="
fi
exit $FAILED
