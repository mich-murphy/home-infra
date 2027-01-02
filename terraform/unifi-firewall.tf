locals {
  mgmt_subnet = local.network.mgmt.subnet
  mgmt_reserved = concat(values(local.network.mgmt), [
    cidrhost(local.mgmt_subnet, 0),
    cidrhost(local.mgmt_subnet, -1),
  ])
}

resource "proxmox_virtual_environment_firewall_rules" "unifi" {
  count     = var.unifi_firewall_sources == null ? 0 : 1
  node_name = proxmox_virtual_environment_vm.unifi_controller.node_name
  vm_id     = proxmox_virtual_environment_vm.unifi_controller.vm_id

  rule {
    type   = "in"
    action = "ACCEPT"
    iface  = "net0"
    source = var.unifi_firewall_sources.admin
    proto  = "tcp"
    dport  = "22,8443,11443"
  }

  rule {
    type   = "in"
    action = "ACCEPT"
    iface  = "net0"
    source = join(",", sort(tolist(var.unifi_firewall_sources.aps)))
    proto  = "tcp"
    dport  = "8080,8444"
  }

  rule {
    type   = "in"
    action = "ACCEPT"
    iface  = "net0"
    source = join(",", sort(tolist(var.unifi_firewall_sources.aps)))
    proto  = "udp"
    dport  = "3478,10001"
  }

  lifecycle {
    prevent_destroy = true

    precondition {
      condition = alltrue([
        for ip in setunion(var.unifi_firewall_sources.aps, [var.unifi_firewall_sources.admin]) :
        try(
          cidrhost("${ip}/32", 0) == ip &&
          cidrhost("${ip}/${split("/", local.mgmt_subnet)[1]}", 0) == cidrhost(local.mgmt_subnet, 0) &&
          !contains(local.mgmt_reserved, ip),
          false
        )
      ])
      error_message = "Use individual MGMT IPv4 addresses, not networks, ranges, broadcast or infrastructure addresses."
    }
  }
}

resource "proxmox_virtual_environment_firewall_options" "unifi" {
  count         = var.unifi_firewall_sources == null ? 0 : 1
  node_name     = proxmox_virtual_environment_firewall_rules.unifi[count.index].node_name
  vm_id         = proxmox_virtual_environment_firewall_rules.unifi[count.index].vm_id
  enabled       = true
  input_policy  = "DROP"
  output_policy = "ACCEPT"
  radv          = false

  lifecycle {
    prevent_destroy = true
  }
}
