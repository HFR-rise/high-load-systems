#!/usr/bin/env bash
# scripts/validate-debug.sh — диагностика проверок ДЗ#3
# Никогда не вылетает: печатает каждую команду и её код возврата.
# Запуск: ./scripts/validate-debug.sh (из любого каталога)

ROOT="$(pwd)"
while [ "$ROOT" != "/" ] && [ ! -d "$ROOT/deploy" ] && [ ! -d "$ROOT/infra" ]; do
  ROOT="$(dirname "$ROOT")"
done

LOG="$ROOT/validate-debug.log"
: > "$LOG"

K8S_VERSION="${K8S_VERSION:-1.29.0}"
TF_BIN="${TF_BIN:-terraform}"
CRDS_CATALOG="${CRDS_CATALOG:-https://raw.githubusercontent.com/datreeio/CRDs-catalog/main}"
ISTIO_REPO="https://blob.istio.io/istio-release/charts"
ISTIO_VERSION="1.22.3"
PROM_REPO="https://prometheus-community.github.io/helm-charts"
PROM_CHART="kube-prometheus-stack"
PROM_VERSION="61.3.0"

log() {
  echo "$*" | tee -a "$LOG"
}

log "==> root: $ROOT"
log "==> K8S_VERSION: $K8S_VERSION"
log "==> TF_BIN: $TF_BIN"
log "==> PATH: $PATH"
log ""

# ---------- 0. Инструменты ----------
log "=== 0. Инструменты ==="
for tool in helm kubeconform "$TF_BIN"; do
  if command -v "$tool" >/dev/null 2>&1; then
    log "OK: $tool -> $(command -v "$tool")"
  else
    log "MISSING: $tool"
  fi
done

# ---------- 1. deploy/* ----------
log ""
log "=== 1. deploy/ ==="
if [ ! -d "$ROOT/deploy" ]; then
  log "MISSING: $ROOT/deploy"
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

      log ""
      log "[$name/$env] helm lint"
      helm lint "$chart" -f "$values" >>"$LOG" 2>&1
      log "    exit: $?"

      log ""
      log "[$name/$env] helm template"
      tmp="$ROOT/.tmp-$name-$env.yaml"
      helm template "$name" "$chart" -f "$values" >"$tmp" 2>>"$LOG"
      rc=$?
      log "    exit: $rc, размер: $(wc -c < "$tmp" 2>/dev/null || echo 0) байт"

      if [ $rc -eq 0 ] && [ -s "$tmp" ]; then
        log ""
        log "[$name/$env] kubeconform"
        kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
          -schema-location default \
          -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
          -ignore-missing-schemas < "$tmp" >>"$LOG" 2>&1
        log "    exit: $?"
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
    log "MISSING: $dir"
    continue
  fi
  log ""
  log "--- $dir ---"
  log "[init]"
  (cd "$dir" && "$TF_BIN" init -backend=false) >>"$LOG" 2>&1
  log "    exit: $?"
  log "[validate]"
  (cd "$dir" && "$TF_BIN" validate) >>"$LOG" 2>&1
  log "    exit: $?"
done

# ---------- 3. Istio ----------
log ""
log "=== 3. Istio ==="
for spec in "istio-base:base" "istiod:istiod" "istio-ingress:gateway"; do
  release="${spec%%:*}"; chart="${spec##*:}"
  log ""
  log "--- $release ($chart) ---"
  tmp="$ROOT/.tmp-istio-$release.yaml"
  helm template "$release" "$chart" \
    --repo "$ISTIO_REPO" --version "$ISTIO_VERSION" --namespace istio-system \
    >"$tmp" 2>>"$LOG"
  rc=$?
  log "    helm template exit: $rc, размер: $(wc -c < "$tmp" 2>/dev/null || echo 0) байт"
  if [ $rc -eq 0 ] && [ -s "$tmp" ]; then
    kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      -ignore-missing-schemas < "$tmp" >>"$LOG" 2>&1
    log "    kubeconform exit: $?"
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
  tmp="$ROOT/.tmp-prom-$env.yaml"
  helm template kube-prometheus-stack "$PROM_CHART" \
    --repo "$PROM_REPO" --version "$PROM_VERSION" --namespace monitoring \
    --include-crds --kube-version "$K8S_VERSION" \
    -f "$values" >"$tmp" 2>>"$LOG"
  rc=$?
  log "    helm template exit: $rc, размер: $(wc -c < "$tmp" 2>/dev/null || echo 0) байт"
  if [ $rc -eq 0 ] && [ -s "$tmp" ]; then
    for kind in "kind: Prometheus" "kind: ServiceMonitor" "kind: PodMonitor" "kind: PrometheusRule" "kind: Deployment" "kind: CustomResourceDefinition"; do
      if grep -q "$kind" "$tmp"; then
        log "    OK: $kind"
      else
        log "    MISSING: $kind"
      fi
    done
    kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      -schema-location default \
      -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
      -ignore-missing-schemas < "$tmp" >>"$LOG" 2>&1
    log "    kubeconform exit: $?"
  fi
  rm -f "$tmp"
done

log ""
log "=== Диагностика завершена. Полный лог: $LOG ==="
