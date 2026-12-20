# ---------- Edge Cache (Redis / Valkey) ----------
resource "yandex_mdb_redis_cluster" "cache" {
  name        = "typeahead-cache-${var.env}"
  environment = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id  = yandex_vpc_network.this.id

  config {
    version  = "7.0"
    password = "typeahead-redis-${var.env}"
  }

  resources {
    resource_preset_id = var.env == "prod" ? "b2.medium" : "b1.small"
    disk_size          = var.redis_disk_gb
    disk_type_id       = "network-ssd"
  }

  host {
    zone      = var.zones[0]
    subnet_id = yandex_vpc_subnet.this[0].id
  }
}

# ---------- Analytics Store (ClickHouse) ----------
resource "yandex_mdb_clickhouse_cluster" "analytics" {
  name        = "typeahead-analytics-${var.env}"
  environment = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id  = yandex_vpc_network.this.id

  clickhouse {
    resources {
      resource_preset_id = var.env == "prod" ? "s2.medium" : "s2.micro"
      disk_size          = var.clickhouse_disk_gb
      disk_type_id       = "network-ssd"
    }
  }

  host {
    type      = "CLICKHOUSE"
    zone      = var.zones[0]
    subnet_id = yandex_vpc_subnet.this[0].id
  }
}

# ---------- Kafka ----------
resource "yandex_mdb_kafka_cluster" "events" {
  name        = "typeahead-kafka-${var.env}"
  environment = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id  = yandex_vpc_network.this.id

  config {
    version       = "3.5"
    zones         = var.zones
    brokers_count = var.kafka_brokers

    kafka {
      resources {
        resource_preset_id = var.env == "prod" ? "s2.medium" : "s2.micro"
        disk_size          = 100
        disk_type_id       = "network-ssd"
      }
    }
  }
}
