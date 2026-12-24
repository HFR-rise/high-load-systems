env = "dev"

cluster_endpoint       = "https://<dev-cluster-endpoint>"
cluster_ca_certificate = "<base64-encoded-ca>"
cluster_token          = "<token>"

monitoring_values_file = "monitoring-values-dev.yaml"

istiod_requests_cpu            = "250m"
istiod_requests_memory         = "256Mi"
ingressgateway_requests_cpu    = "250m"
ingressgateway_requests_memory = "256Mi"
ingressgateway_min_replicas    = 1
ingressgateway_max_replicas    = 1
