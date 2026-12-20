resource "kubernetes_namespace" "istio_system" {
  metadata { name = "istio-system" }
}

resource "helm_release" "istio_base" {
  name       = "istio-base"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "base"
  version    = "1.27.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name
}

resource "helm_release" "istiod" {
  name       = "istiod"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "istiod"
  version    = "1.27.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name
  depends_on = [helm_release.istio_base]
}

resource "helm_release" "istio_gateway" {
  name       = "istio-ingress"
  repository = "https://blob.istio.io/istio-release/charts"
  chart      = "gateway"
  version    = "1.27.0"
  namespace  = kubernetes_namespace.istio_system.metadata[0].name
  depends_on = [helm_release.istiod]
  set {
    name  = "service.type"
    value = "LoadBalancer"
  }
}
