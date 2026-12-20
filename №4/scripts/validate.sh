#!/usr/bin/env bash
# scripts/validate-all.sh — объединённые проверки ДЗ#3 + ДЗ#4
# Запуск: ./scripts/validate-all.sh (из корня №4)

set -uo pipefail

K8S_VERSION="${K8S_VERSION:-1.29.0}"
TF_BIN="${TF_BIN:-terraform}"
CRDS_CATALOG="${CRDS_CATALOG:-https://raw.githubusercontent.com/datreeio/CRDs-catalog/main}"
ISTIO_REPO="https://blob.istio.io/istio-release/charts"
ISTIO_VERSION="1.23.0"
PROM_REPO="https://prometheus-community.github.io/helm-charts"
PROM_CHART="kube-prometheus-stack"
PROM_VERSION="61.3.0"

ROOT="$(pwd)"
while [ "$ROOT" != "/" ] && [ ! -d "$ROOT/deploy" ] && [ ! -d "$ROOT/infra" ]; do
  ROOT="$(dirname "$ROOT")"
done

FAILED=0
fail() { echo "  ERROR: $*" >&2; FAILED=$((FAILED + 1)); }

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    fail "инструмент '$1' не найден в PATH"
    return 1
  fi
  return 0
}

echo "==> root: $ROOT"
echo "==> K8S_VERSION: $K8S_VERSION"
echo "==> TF_BIN: $TF_BIN"
echo "==> ISTIO_VERSION: $ISTIO_VERSION"
echo "==> PROM_VERSION: $PROM_VERSION"
echo

# ============================================================
# 0. Инструменты
# ============================================================
echo "=== 0. Инструменты ==="
require helm || true
require kubeconform || true
require "$TF_BIN" || true
require promtool || true
require yq || true
if [ "$FAILED" -gt 0 ]; then
  echo
  echo "Установите недостающие инструменты:"
  echo "  helm:        sudo snap install helm --classic"
  echo "  kubeconform: curl -L https://github.com/yannh/kubeconform/releases/latest/download/kubeconform-linux-amd64.tar.gz | tar xvzf - && sudo mv kubeconform /usr/local/bin/"
  echo "  terraform:   sudo snap install terraform --classic"
  echo "  promtool:    wget https://github.com/prometheus/prometheus/releases/download/v2.53.0/prometheus-2.53.0.linux-amd64.tar.gz && tar xzf ... && sudo mv ... /usr/local/bin/"
  echo "  yq:          sudo snap install yq"
  exit 1
fi
echo "OK: helm, kubeconform, $TF_BIN, promtool, yq"
echo

# ============================================================
# 1. ДЗ#3: Helm-чарты deploy/* (dev + prod)
# ============================================================
echo "=== 1. Helm lint + kubeconform: deploy/* (ДЗ#3) ==="
if [ -d "$ROOT/deploy" ]; then
  for chart in "$ROOT/deploy"/*/; do
    [ -d "$chart" ] || continue
    name="$(basename "$chart")"
    echo "--- $name ---"

    for env in dev prod; do
      values="$chart/values-$env.yaml"
      if [ ! -f "$values" ]; then
        echo "  SKIP: нет $values"
        continue
      fi

      echo "  [$name/$env] helm lint"
      if ! helm lint "$chart" -f "$values" >/tmp/helm-lint.out 2>&1; then
        cat /tmp/helm-lint.out
        fail "helm lint $name/$env"
      else
        tail -n 2 /tmp/helm-lint.out
      fi

      echo "  [$name/$env] helm template | kubeconform -strict"
      if ! helm template "$name" "$chart" -f "$values" 2>/tmp/helm-template.err | \
          kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
            -schema-location default \
            -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
            -ignore-missing-schemas; then
        cat /tmp/helm-template.err >&2
        fail "kubeconform $name/$env"
      fi
    done
  done
else
  fail "каталог $ROOT/deploy не найден"
fi
echo

# ============================================================
# 2. ДЗ#3: Terraform validate
# ============================================================
echo "=== 2. Terraform validate (ДЗ#3) ==="
for dir in "$ROOT/infra/terraform" "$ROOT/infra/platform"; do
  if [ ! -d "$dir" ]; then
    fail "каталог $dir не найден"
    continue
  fi
  echo "--- $dir ---"
  if ! (cd "$dir" && "$TF_BIN" init -backend=false >/tmp/tf-init.out 2>&1); then
    cat /tmp/tf-init.out
    fail "$TF_BIN init в $dir"
    continue
  fi
  if ! (cd "$dir" && "$TF_BIN" validate); then
    fail "$TF_BIN validate в $dir"
  fi
done
echo

# ============================================================
# 3. ДЗ#3: Istio (base, istiod, gateway)
# ============================================================
echo "=== 3. Helm template: Istio (ДЗ#3) ==="
for spec in "istio-base:base" "istiod:istiod" "istio-ingress:gateway"; do
  release="${spec%%:*}"; chart="${spec##*:}"
  echo "--- $release ($chart) ---"
  if ! helm template "$release" "$chart" \
      --repo "$ISTIO_REPO" --version "$ISTIO_VERSION" --namespace istio-system \
      | kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
          -ignore-missing-schemas; then
    fail "istio $release"
  fi
done
echo

# ============================================================
# 4. ДЗ#3: kube-prometheus-stack
# ============================================================
echo "=== 4. Helm template: kube-prometheus-stack (ДЗ#3) ==="
for env in dev prod; do
  values="$ROOT/infra/platform/monitoring-values-$env.yaml"
  if [ ! -f "$values" ]; then
    echo "  SKIP: нет $values"
    continue
  fi

  echo "--- monitoring/$env ---"
  out="$(mktemp)"
  if ! helm template kube-prometheus-stack "$PROM_CHART" \
      --repo "$PROM_REPO" --version "$PROM_VERSION" --namespace monitoring \
      --include-crds --kube-version "$K8S_VERSION" \
      -f "$values" > "$out" 2>/tmp/helm-prom.err; then
    cat /tmp/helm-prom.err >&2
    fail "helm template kube-prometheus-stack/$env"
    rm -f "$out"
    continue
  fi

  for kind in "kind: Prometheus" "kind: ServiceMonitor" "kind: PodMonitor" "kind: PrometheusRule" "kind: Deployment" "kind: CustomResourceDefinition"; do
    if grep -q "$kind" "$out"; then
      echo "  OK: $kind"
    else
      fail "отсутствует $kind в monitoring/$env"
    fi
  done

  if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
      -schema-location default \
      -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
      -ignore-missing-schemas < "$out"; then
    fail "kubeconform kube-prometheus-stack/$env"
  fi

  rm -f "$out"
done
echo

# ============================================================
# 5. ДЗ#4: Argo CD
# ============================================================
echo "=== 5. deploy/argocd/ (ДЗ#4) ==="
if [ -d "$ROOT/deploy/argocd" ]; then
  for f in "$ROOT/deploy/argocd"/*.yaml; do
    [ -f "$f" ] || continue
    echo "--- $(basename "$f") ---"
    if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        -schema-location default \
        -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
        -ignore-missing-schemas < "$f"; then
      fail "kubeconform $(basename "$f")"
    fi
  done
else
  fail "каталог $ROOT/deploy/argocd не найден"
fi
echo

# ============================================================
# 6. ДЗ#4: monitoring/scrape
# ============================================================
echo "=== 6. monitoring/scrape/ (ДЗ#4) ==="
if [ -d "$ROOT/monitoring/scrape" ]; then
  for f in "$ROOT/monitoring/scrape"/*.yaml; do
    [ -f "$f" ] || continue
    echo "--- $(basename "$f") ---"
    if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        -schema-location default \
        -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
        -ignore-missing-schemas < "$f"; then
      fail "kubeconform $(basename "$f")"
    fi
  done
else
  fail "каталог $ROOT/monitoring/scrape не найден"
fi
echo

# ============================================================
# 7. ДЗ#4: monitoring/rules + promtool
# ============================================================
echo "=== 7. monitoring/rules/ (ДЗ#4) ==="
if [ -d "$ROOT/monitoring/rules" ]; then
  for f in "$ROOT/monitoring/rules"/*.yaml; do
    [ -f "$f" ] || continue
    echo "--- $(basename "$f") ---"
    if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        -schema-location default \
        -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
        -ignore-missing-schemas < "$f"; then
      fail "kubeconform $(basename "$f")"
    fi

    echo "  promtool check rules"
    if command -v yq >/dev/null 2>&1; then
      yq eval '.spec' "$f" > /tmp/rules-check.yaml
    else
      python3 -c "import yaml; d = yaml.safe_load(open('$f')); print(yaml.safe_dump(d.get('spec', d)))" > /tmp/rules-check.yaml
    fi
    if ! promtool check rules /tmp/rules-check.yaml; then
      fail "promtool $(basename "$f")"
    fi
  done
else
  fail "каталог $ROOT/monitoring/rules не найден"
fi
echo

# ============================================================
# 8. ДЗ#4: Istio-ресурсы в deploy/*/templates/
# ============================================================
echo "=== 8. Istio-ресурсы в deploy/*/templates/ (ДЗ#4) ==="
for chart in "$ROOT/deploy"/*/; do
  [ -d "$chart/templates" ] || continue
  name="$(basename "$chart")"
  for f in "$chart/templates"/virtualservice.yaml "$chart/templates"/destinationrule.yaml "$chart/templates"/gateway.yaml "$chart/templates"/peerauthentication*.yaml; do
    [ -f "$f" ] || continue
    echo "--- $name/$(basename "$f") ---"
    if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" -summary \
        -schema-location default \
        -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
        -ignore-missing-schemas < "$f"; then
      fail "kubeconform $name/$(basename "$f")"
    fi
  done
done
echo

# ============================================================
# Итог
# ============================================================
echo "=== Все проверки завершены ==="
if [ "$FAILED" -eq 0 ]; then
  echo "=== Все проверки ДЗ#3 и ДЗ#4 прошли успешно ==="
  exit 0
else
  echo "=== Проверки завершены с ошибками: $FAILED ==="
  exit 1
fi
