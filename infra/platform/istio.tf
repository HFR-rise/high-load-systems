resource "kubernetes_namespace" "istio_system" {
  metadata {
    name = "istio-system"
    labels = {
      "istio-injection" = "enabled"
    }
  }
}

resource "helm_release" "istio_base" {
  name       = "istio-base"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "base"
  version    = "1.23.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name

  depends_on = [kubernetes_namespace.istio_system]
}

resource "helm_release" "istiod" {
  name       = "istiod"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "istiod"
  version    = "1.23.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name

  set {
    name  = "resources.requests.cpu"
    value = var.istiod_requests_cpu
  }
  set {
    name  = "resources.requests.memory"
    value = var.istiod_requests_memory
  }

  # Приложение не должно обращаться к сети до готовности прокси.
  set {
    name  = "global.proxy.holdApplicationUntilProxyStarts"
    value = "true"
  }

  depends_on = [helm_release.istio_base]
}

resource "helm_release" "istio_gateway" {
  name       = "istio-ingress"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "gateway"
  version    = "1.23.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name

  set {
    name  = "service.type"
    value = "LoadBalancer"
  }
  set {
    name  = "resources.requests.cpu"
    value = var.ingressgateway_requests_cpu
  }
  set {
    name  = "resources.requests.memory"
    value = var.ingressgateway_requests_memory
  }
  set {
    name  = "autoscaling.enabled"
    value = "true"
  }
  set {
    name  = "autoscaling.minReplicas"
    value = tostring(var.ingressgateway_min_replicas)
  }
  set {
    name  = "autoscaling.maxReplicas"
    value = tostring(var.ingressgateway_max_replicas)
  }

  # В prod — по одной реплике на зону (3 зоны). В dev — 1.
  set {
    name  = "replicaCount"
    value = tostring(var.ingressgateway_min_replicas)
  }

  depends_on = [helm_release.istiod]
}
