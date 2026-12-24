# ---------- Edge Cache (Redis / Valkey) ----------
# Рабочий объём кэша ~10 ГБ (топ-10 по префиксам, TTL 300 с).
# prod: b2.xlarge (16 ГБ памяти) — запас 60% к 10 ГБ.
# dev:  b1.small (2 ГБ памяти) — минимальная конфигурация.
resource "yandex_mdb_redis_cluster" "cache" {
  name        = "typeahead-cache-${var.env}"
  environment = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id  = yandex_vpc_network.this.id

  config {
    version  = "7.0"
    password = var.redis_password
  }

  resources {
    resource_preset_id = var.env == "prod" ? "b2.xlarge" : "b1.small"
    disk_size          = var.redis_disk_gb
    disk_type_id       = "network-ssd"
  }

  dynamic "host" {
    for_each = range(var.redis_hosts)
    content {
      zone      = var.zones[host.value % length(var.zones)]
      subnet_id = yandex_vpc_subnet.this[host.value % length(var.zones)].id
    }
  }
}

# ---------- Analytics Store (ClickHouse v2 + ClickHouse Keeper) ----------
resource "yandex_mdb_clickhouse_cluster_v2" "analytics" {
  name        = "typeahead-analytics-${var.env}"
  environment = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id  = yandex_vpc_network.this.id

  clickhouse = {
    resources = {
      resource_preset_id = var.env == "prod" ? "s2.medium" : "s2.micro"
      disk_size          = var.clickhouse_disk_gb
      disk_type_id       = "network-ssd"
    }
  }

  # В v2 zookeeper — АТРИБУТ (не блок), задаётся через = { }.
  # Обязателен, если есть хосты KEEPER (type = "KEEPER").
  # Для dev (1 хост CLICKHOUSE, без Keeper) — не задаём (null).
  zookeeper = var.env == "prod" ? {
    resources = {
      resource_preset_id = "s2.micro"
      disk_size          = 10
      disk_type_id       = "network-ssd"
    }
  } : null

  # Хосты: ассоциативный массив (v2).
  # prod: 2 CLICKHOUSE (зоны a, b) + 3 KEEPER (зоны a, b, c).
  # dev:  1 CLICKHOUSE (зона a), без Keeper.
  hosts = merge(
    {
      for i in range(var.clickhouse_hosts) : "ch-${i}" => {
        type       = "CLICKHOUSE"
        zone       = var.zones[i % length(var.zones)]
        subnet_id  = yandex_vpc_subnet.this[i % length(var.zones)].id
        shard_name = "shard1"
      }
    },
    var.env == "prod" ? {
      for i in range(3) : "keeper-${i}" => {
        type      = "KEEPER"
        zone      = var.zones[i % length(var.zones)]
        subnet_id = yandex_vpc_subnet.this[i % length(var.zones)].id
      }
    } : {}
  )

  shards = {
    "shard1" = {
      weight = 1
    }
  }
}

# ---------- Kafka ----------
# brokers_count = 3, zones = 3 (prod) → 3 брокера по 1 на зону (не 9!).
# brokers_count = 1, zones = 1 (dev) → 1 брокер.
# Retention 1 день (~5.8 МБ/с × 86400 ≈ 500 ГБ; с RF=3 ≈ 1.5 ТБ на брокер).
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
        disk_size          = var.kafka_disk_gb
        disk_type_id       = "network-ssd"
      }
    }
  }
}
