resource "kubernetes_namespace" "monitoring" {
  metadata {
    name = "monitoring"
  }
}

resource "helm_release" "kube_prometheus_stack" {
  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "61.3.0"
  namespace        = kubernetes_namespace.monitoring.metadata[0].name
  values           = [file("${path.module}/${var.monitoring_values_file}")]
  create_namespace = false
  timeout          = 600
  atomic           = true

  depends_on = [kubernetes_namespace.monitoring]
}
