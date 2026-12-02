terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    # Senhas dos usuarios dos servicos (bancos-dos-servicos.tf)
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}
