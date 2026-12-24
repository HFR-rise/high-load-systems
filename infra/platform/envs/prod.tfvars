env = "prod"

cluster_endpoint       = "https://<prod-cluster-endpoint>"
cluster_ca_certificate = "<base64-encoded-ca>"
cluster_token          = "<token>"

monitoring_values_file = "monitoring-values-prod.yaml"

# istiod 0.5 CPU/0.5 Gi + gateway 3 x (0.5 CPU/0.5 Gi) = 2 CPU/2 Gi
istiod_requests_cpu            = "500m"
istiod_requests_memory         = "512Mi"
ingressgateway_requests_cpu    = "500m"
ingressgateway_requests_memory = "512Mi"
ingressgateway_min_replicas    = 3
ingressgateway_max_replicas    = 6
