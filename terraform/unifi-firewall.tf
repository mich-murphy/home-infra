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
        try(cidrhost("${ip}/${split("/", local.network.mgmt.subnet)[1]}", 0) == cidrhost(local.network.mgmt.subnet, 0), false)
      ])
      error_message = "Use reserved IPv4 addresses on the management subnet, not networks or ranges."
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
