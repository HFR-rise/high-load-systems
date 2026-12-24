output "cluster_id" {
  value = yandex_kubernetes_cluster.this.id
}

output "cluster_endpoint" {
  value = yandex_kubernetes_cluster.this.master[0].external_v4_endpoint
}

output "cluster_ca_certificate" {
  value     = yandex_kubernetes_cluster.this.master[0].cluster_ca_certificate
  sensitive = true
}

output "redis_host" {
  value = yandex_mdb_redis_cluster.cache.host[0].fqdn
}

# ClickHouse v2: hosts — ассоциативный массив. Берём первый CLICKHOUSE-хост.
output "clickhouse_host" {
  value = try(
    [for h in values(yandex_mdb_clickhouse_cluster_v2.analytics.hosts) : h.fqdn if h.type == "CLICKHOUSE"][0],
    null
  )
}

output "kafka_host" {
  value = try(tolist(yandex_mdb_kafka_cluster.events.host)[0].fqdn, null)
}
