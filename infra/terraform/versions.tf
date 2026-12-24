terraform {
  # use_lockfile в backend s3 требует Terraform >= 1.10 (или OpenTofu >= 1.7).
  required_version = ">= 1.10.0"

  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "~> 0.130"
    }
  }

  backend "s3" {}
}
