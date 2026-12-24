terraform {
  # use_lockfile в backend s3 требует Terraform >= 1.10 либо OpenTofu >= 1.7.
  # Проект проверяется через Terraform 1.10+ (см. docs/3-platform.md §6.2).
  required_version = ">= 1.10.0"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.38"
    }
  }

  backend "s3" {}
}
