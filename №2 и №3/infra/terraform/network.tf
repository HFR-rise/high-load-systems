resource "yandex_vpc_network" "this" {
  name = "typeahead-${var.env}"
}

resource "yandex_vpc_subnet" "this" {
  count          = length(var.zones)
  name           = "typeahead-${var.env}-${var.zones[count.index]}"
  network_id     = yandex_vpc_network.this.id
  zone           = var.zones[count.index]
  v4_cidr_blocks = ["10.${count.index}.0.0/24"]
}
