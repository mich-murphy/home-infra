terraform {
  required_version = ">= 1.7.0"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.125.2"
    }
  }
}

variable "proxmox_endpoint" {
  type        = string
  description = "HTTPS Proxmox API URL including port, trusted by the operator's CA store."
}

locals {
  network = yamldecode(file("${path.module}/../../network/inventory.yaml")).network
  srv     = one([for vlan in local.network.vlans : vlan if vlan.name == "srv"])
}

provider "proxmox" {
  endpoint = var.proxmox_endpoint
}

resource "proxmox_download_file" "talos_iso" {
  content_type       = "iso"
  datastore_id       = "local"
  node_name          = "proxmox"
  url                = "https://github.com/siderolabs/talos/releases/download/v1.15.0/metal-amd64.iso"
  file_name          = "talos-v1.15.0-amd64.iso"
  checksum           = "ded06c1535c06864770e95b3bc3dfa7238db5b50fc8dab8253becd6a8d3232e8"
  checksum_algorithm = "sha256"
}

resource "proxmox_virtual_environment_vm" "talos" {
  vm_id         = 103
  name          = "talos-home"
  node_name     = "proxmox"
  bios          = "ovmf"
  machine       = "q35"
  scsi_hardware = "virtio-scsi-pci"
  boot_order    = ["scsi0", "ide2"]
  on_boot       = true
  started       = true

  operating_system {
    type = "l26"
  }

  cpu {
    cores = 4
    type  = "host"
  }

  memory {
    dedicated = 11264
    floating  = 0
  }

  efi_disk {
    datastore_id      = "local-zfs"
    type              = "4m"
    pre_enrolled_keys = false
  }

  cdrom {
    file_id   = proxmox_download_file.talos_iso.id
    interface = "ide2"
  }

  disk {
    datastore_id = "local-zfs"
    file_format  = "raw"
    interface    = "scsi0"
    size         = 100
    discard      = "on"
    backup       = false
  }

  disk {
    datastore_id = "local-zfs"
    file_format  = "raw"
    interface    = "scsi1"
    serial       = "talos-app-lvm"
    size         = 100
    discard      = "on"
    backup       = false
  }

  hostpci {
    device  = "hostpci0"
    mapping = "intel-uhd770"
    pcie    = true
    rombar  = false
  }

  network_device {
    bridge      = "vmbr0"
    mac_address = local.network.infrastructure.talos_mac
    model       = "virtio"
    vlan_id     = local.srv.id
  }
}
