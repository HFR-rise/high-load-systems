resource "yandex_kubernetes_cluster" "this" {
  name       = "typeahead-${var.env}"
  network_id = yandex_vpc_network.this.id
  folder_id  = var.folder_id

  master {
    version = var.k8s_version
    zonal {
      zone      = var.zones[0]
      subnet_id = yandex_vpc_subnet.this[0].id
    }
    public_ip = true
  }

  service_account_id      = yandex_iam_service_account.k8s.id
  node_service_account_id = yandex_iam_service_account.k8s.id
  release_channel         = "REGULAR"
}

resource "yandex_kubernetes_node_group" "workers" {
  count      = length(var.zones)
  cluster_id = yandex_kubernetes_cluster.this.id
  name       = "workers-${var.env}-${var.zones[count.index]}"

  instance_template {
    platform_id = var.node_platform
    resources {
      cores  = var.node_cores
      memory = var.node_memory_gb
    }
    boot_disk {
      size = 100
      type = "network-ssd"
    }
  }

  scale_policy {
    fixed_scale {
      size = var.node_count_per_zone
    }
  }

  allocation_policy {
    location {
      zone = var.zones[count.index]
    }
  }
}
