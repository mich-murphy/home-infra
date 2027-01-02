data "onepassword_item" "proxmox" {
  vault = "5v7zjyz2kanfxgsui2jx735vum"
  title = "proxmox_creds"
}

locals {
  network       = yamldecode(file("${path.module}/../../network/inventory.yaml")).network
  network_vlans = { for vlan in local.network.vlans : vlan.name => vlan }
  proxmox_node  = "proxmox"
  srv_vlan_id   = local.network_vlans.srv.id
  guest_dns = {
    domain  = "home.arpa"
    servers = [local.network.mgmt.gateway]
  }
}

provider "proxmox" {
  endpoint  = "https://${var.proxmox_host}:8006"
  api_token = "${data.onepassword_item.proxmox.username}=${data.onepassword_item.proxmox.password}"
  insecure  = true
}

resource "proxmox_virtual_environment_vm" "truenas" {
  vm_id           = 101
  name            = "truenas"
  node_name       = local.proxmox_node
  tags            = ["truenas"]
  bios            = "seabios"
  keyboard_layout = "en-us"
  machine         = "q35"
  boot_order      = ["scsi0", "net0"]
  scsi_hardware   = "virtio-scsi-single"
  on_boot         = true
  operating_system {
    type = "l26"
  }
  startup {
    order    = 1
    up_delay = 60
  }
  cpu {
    cores   = 2
    sockets = 1
    type    = "host"
  }
  memory {
    dedicated = 8192
    floating  = 8192
  }
  disk {
    datastore_id = "local-zfs"
    discard      = "on"
    file_format  = "raw"
    interface    = "scsi0"
    replicate    = true
    size         = 32
  }
  network_device {
    bridge      = "vmbr0"
    firewall    = true
    mac_address = var.truenas_macaddr
    model       = "virtio"
    vlan_id     = local.srv_vlan_id
  }
  hostpci {
    device = "hostpci1"
    id     = "0000:02:00"
    pcie   = true
    rombar = false
  }
  lifecycle {
    prevent_destroy = true
    ignore_changes  = [agent]

    postcondition {
      condition     = alltrue([for a in self.agent : !a.enabled && !a.trim && a.type == "virtio"])
      error_message = "TrueNAS must have no QEMU agent or the disabled virtio defaults. Review any agent change in a storage maintenance window."
    }
  }
}

resource "proxmox_virtual_environment_vm" "unifi_controller" {
  vm_id               = 111
  name                = "unifi-controller"
  description         = "UniFi OS Server (managed by Terraform and Ansible)."
  node_name           = local.proxmox_node
  tags                = ["ubuntu", "unifi"]
  bios                = "seabios"
  keyboard_layout     = "en-us"
  boot_order          = ["scsi0"]
  on_boot             = false
  reboot_after_update = true
  scsi_hardware       = "virtio-scsi-single"
  started             = false
  agent {
    enabled = true
    type    = "virtio"
  }
  operating_system {
    type = "l26"
  }
  startup {
    order = 3
  }
  clone {
    full      = false
    node_name = local.proxmox_node
    vm_id     = var.ubuntu_server_24_04_template_vmid
  }
  cpu {
    cores   = 2
    sockets = 1
    type    = "host"
  }
  memory {
    dedicated = 3072
    floating  = 2048
  }
  initialization {
    datastore_id = "local-zfs"
    interface    = "ide1"
    ip_config {
      ipv4 {
        address = "${local.network.mgmt.unifi_controller}/${split("/", local.network.mgmt.subnet)[1]}"
        gateway = local.network.mgmt.gateway
      }
    }
    dns {
      domain  = local.guest_dns.domain
      servers = local.guest_dns.servers
    }
    user_account {
      keys     = [var.unifi_ssh_public_key]
      username = "mm"
    }
  }
  serial_device {
    device = "socket"
  }
  disk {
    datastore_id = "local-zfs"
    discard      = "on"
    file_format  = "raw"
    interface    = "scsi0"
    iothread     = false
    replicate    = false
    size         = 40
  }
  network_device {
    bridge = "vmbr0"
    model  = "virtio"
  }
  lifecycle {
    ignore_changes  = [clone]
    prevent_destroy = true
  }
}
