variable "env" {
  description = "Environment name: dev or prod"
  type        = string
  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "folder_id" {
  description = "Yandex Cloud folder ID"
  type        = string
}

variable "cloud_id" {
  description = "Yandex Cloud ID"
  type        = string
}

variable "zones" {
  description = "Availability zones for node groups and subnets"
  type        = list(string)
}

variable "node_count_per_zone" {
  description = "Number of worker nodes per zone"
  type        = number
}

variable "k8s_version" {
  description = "Kubernetes version"
  type        = string
}

variable "node_platform" {
  description = "Yandex Cloud compute platform for worker nodes"
  type        = string
}

variable "node_cores" {
  description = "vCPU per worker node"
  type        = number
}

variable "node_memory_gb" {
  description = "Memory in GiB per worker node"
  type        = number
}

variable "redis_disk_gb" {
  description = "Redis disk size in GiB"
  type        = number
}

variable "redis_hosts" {
  description = "Number of Redis hosts"
  type        = number
  default     = 1
}

variable "redis_password" {
  description = "Redis password"
  type        = string
  sensitive   = true
}

variable "clickhouse_disk_gb" {
  description = "ClickHouse disk size in GiB per host"
  type        = number
}

variable "clickhouse_hosts" {
  description = "Number of ClickHouse hosts"
  type        = number
  default     = 1
}

variable "kafka_brokers" {
  description = "Number of Kafka brokers"
  type        = number
}

variable "kafka_disk_gb" {
  description = "Kafka disk size in GiB per broker"
  type        = number
  default     = 200
}
