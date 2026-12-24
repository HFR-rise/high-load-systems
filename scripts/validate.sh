#!/usr/bin/env bash
# scripts/validate.sh — проверки ДЗ#3 (п.8) + ДЗ#4 (п.6)
# Запуск из корня репозитория: ./scripts/validate.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG="$ROOT/validate.log"
: > "$LOG"

K8S_VERSION="${K8S_VERSION:-1.29.0}"
TF_BIN="${TF_BIN:-terraform}"
CRDS_CATALOG="${CRDS_CATALOG:-https://raw.githubusercontent.com/datreeio/CRDs-catalog/main}"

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
for tool in helm kubeconform "$TF_BIN" promtool; do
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

        if [ "$name" = "suggestion-index" ]; then
          if grep -q "kind: StatefulSet" "$tmp"; then
            log "    OK: StatefulSet"
          else
            fail "[$name/$env] MISSING StatefulSet"
          fi
        fi

        if grep -q 'proxy.istio.io/config' "$tmp"; then
          log "    OK: proxy.istio.io/config"
        else
          fail "[$name/$env] MISSING proxy.istio.io/config"
        fi

        # Для suggestion-index/dev пропускаем topologySpreadConstraints (1 реплика).
        if [ "$name" = "suggestion-index" ] && [ "$env" = "dev" ]; then
          log "    SKIP: topologySpreadConstraints (dev, 1 реплика)"
        else
          if grep -q 'topologySpreadConstraints' "$tmp"; then
            log "    OK: topologySpreadConstraints"
          else
            fail "[$name/$env] MISSING topologySpreadConstraints"
          fi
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
  for check in "node_count_per_zone = 6" "kafka_disk_gb       = 1500" "clickhouse_disk_gb  = 4500" "redis_hosts         = 3" "clickhouse_hosts    = 2"; do
    if grep -q "$check" "$PROD_TFVARS"; then
      log "OK: prod.tfvars $check"
    else
      fail "prod.tfvars: $check не найдено"
    fi
  done
else
  fail "MISSING: $PROD_TFVARS"
fi
if [ -f "$DEV_TFVARS" ]; then
  if grep -q "node_count_per_zone = 2" "$DEV_TFVARS"; then
    log "OK: dev.tfvars node_count_per_zone = 2"
  else
    fail "dev.tfvars: node_count_per_zone != 2"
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
    fail "диаграмма: не найдено 'по 6 узлов'"
  fi
  if grep -q "Typeahead Service × 14" "$DIAG"; then
    log "OK: диаграмма: Typeahead Service × 14"
  else
    fail "диаграмма: Typeahead Service × 14 не найдено"
  fi
else
  fail "MISSING: $DIAG"
fi

# ---------- 9. deploy/istio/ (ДЗ#4) ----------
log ""
log "=== 9. deploy/istio/ ==="
if [ -d "$ROOT/deploy/istio" ]; then
  for f in $(find "$ROOT/deploy/istio" -name '*.yaml' | sort); do
    log "[istio] kubeconform $(basename "$f")"
    if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      "${SCHEMA_LOCATIONS[@]}" < "$f" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[istio] $(basename "$f") kubeconform"
    fi
  done
else
  fail "MISSING: $ROOT/deploy/istio"
fi

# ---------- 10. deploy/argocd/ (ДЗ#4) ----------
log ""
log "=== 10. deploy/argocd/ ==="
if [ -d "$ROOT/deploy/argocd" ]; then
  for f in $(find "$ROOT/deploy/argocd" -name '*.yaml' | sort); do
    log "[argocd] kubeconform $(basename "$f")"
    # applicationset.yaml содержит Go-шаблоны {{prune}} / {{selfHeal}} —
    # kubeconform не валидирует шаблоны, используется -ignore-missing-schemas.
    if [ "$(basename "$f")" = "applicationset.yaml" ]; then
      if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        -ignore-missing-schemas < "$f" >>"$LOG" 2>&1; then
        log "    OK (ignore-missing-schemas — Go-шаблоны)"
      else
        fail "[argocd] $(basename "$f") kubeconform"
      fi
    else
      if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        "${SCHEMA_LOCATIONS[@]}" < "$f" >>"$LOG" 2>&1; then
        log "    OK"
      else
        fail "[argocd] $(basename "$f") kubeconform"
      fi
    fi
  done
else
  fail "MISSING: $ROOT/deploy/argocd"
fi

# ---------- 11. monitoring/scrape/ (ДЗ#4) ----------
log ""
log "=== 11. monitoring/scrape/ ==="
if [ -d "$ROOT/monitoring/scrape" ]; then
  for f in $(find "$ROOT/monitoring/scrape" -name '*.yaml' | sort); do
    log "[scrape] kubeconform $(basename "$f")"
    if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      "${SCHEMA_LOCATIONS[@]}" < "$f" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[scrape] $(basename "$f") kubeconform"
    fi
  done
else
  fail "MISSING: $ROOT/monitoring/scrape"
fi

# ---------- 12. monitoring/rules/ (ДЗ#4) ----------
log ""
log "=== 12. monitoring/rules/ ==="
if [ -d "$ROOT/monitoring/rules" ]; then
  for f in $(find "$ROOT/monitoring/rules" -maxdepth 1 -name '*.yaml' | sort); do
    log "[rules] kubeconform $(basename "$f")"
    if kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      "${SCHEMA_LOCATIONS[@]}" < "$f" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[rules] $(basename "$f") kubeconform"
    fi

    log "[rules] promtool check rules $(basename "$f")"
    tmp_rules="$ROOT/.tmp-rules-$(basename "$f")"
    python3 - "$f" >"$tmp_rules" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fp:
    docs = list(yaml.safe_load_all(fp))
groups = []
for d in docs:
    if d and d.get('kind') == 'PrometheusRule':
        groups.extend(d.get('spec', {}).get('groups', []))
yaml.safe_dump({'groups': groups}, sys.stdout)
PY
    if promtool check rules "$tmp_rules" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[rules] $(basename "$f") promtool check rules"
    fi
    rm -f "$tmp_rules"
  done

  # promtool test rules: извлечь spec.groups в tests/rules/ (plain YAML),
  # затем запустить promtool test rules.
  if [ -d "$ROOT/monitoring/rules/tests" ]; then
    mkdir -p "$ROOT/monitoring/rules/tests/rules"
    for f in $(find "$ROOT/monitoring/rules" -maxdepth 1 -name '*.yaml' | sort); do
      python3 - "$f" > "$ROOT/monitoring/rules/tests/rules/$(basename "$f")" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fp:
    docs = list(yaml.safe_load_all(fp))
groups = []
for d in docs:
    if d and d.get('kind') == 'PrometheusRule':
        groups.extend(d.get('spec', {}).get('groups', []))
yaml.safe_dump({'groups': groups}, sys.stdout)
PY
    done
    log "[rules] promtool test rules"
    if promtool test rules "$ROOT/monitoring/rules/tests/test-rules.yaml" >>"$LOG" 2>&1; then
      log "    OK"
    else
      fail "[rules] promtool test rules"
    fi
  fi
else
  fail "MISSING: $ROOT/monitoring/rules"
fi

log ""
if [ $FAILED -eq 0 ]; then
  log "=== ВСЕ ПРОВЕРКИ ПРОШЛИ ==="
else
  log "=== ЕСТЬ ОШИБКИ (см. $LOG) ==="
fi
exit $FAILED
