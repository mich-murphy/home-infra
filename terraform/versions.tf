terraform {
  required_version = ">= 1.7.0"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.125.1"
    }
    onepassword = {
      source  = "1password/onepassword"
      version = "3.4.1"
    }
  }
}
