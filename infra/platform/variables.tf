variable "env" {
  description = "Environment name: dev or prod"
  type        = string
  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "cluster_endpoint" {
  description = "Kubernetes API endpoint"
  type        = string
}

variable "cluster_ca_certificate" {
  description = "Base64-encoded CA certificate of the Kubernetes cluster"
  type        = string
}

variable "cluster_token" {
  description = "Bearer token for Kubernetes API"
  type        = string
  sensitive   = true
}

variable "monitoring_values_file" {
  description = "Path to monitoring values file for the environment"
  type        = string
}

# --- Istio: параметры, различающиеся между dev и prod ---
variable "istiod_requests_cpu" {
  description = "istiod CPU request"
  type        = string
}

variable "istiod_requests_memory" {
  description = "istiod memory request"
  type        = string
}

variable "ingressgateway_requests_cpu" {
  description = "istio-ingressgateway CPU request per replica"
  type        = string
}

variable "ingressgateway_requests_memory" {
  description = "istio-ingressgateway memory request per replica"
  type        = string
}

variable "ingressgateway_min_replicas" {
  description = "istio-ingressgateway min replicas"
  type        = number
}

variable "ingressgateway_max_replicas" {
  description = "istio-ingressgateway max replicas"
  type        = number
}
