mock_provider "proxmox" {}
mock_provider "onepassword" {}

variables {
  truenas_macaddr = "02:00:00:00:00:01"
}

run "unifi_dns" {
  command = plan

  assert {
    condition = (
      one(proxmox_virtual_environment_vm.unifi_controller.initialization[0].dns[0].servers) == local.network.mgmt.gateway &&
      proxmox_virtual_environment_vm.unifi_controller.initialization[0].dns[0].domain == "home.arpa"
    )
    error_message = "UniFi must use the management gateway, not Proxmox's MagicDNS resolver."
  }

  assert {
    condition = (
      !proxmox_virtual_environment_vm.unifi_controller.network_device[0].firewall &&
      length(proxmox_virtual_environment_firewall_rules.unifi) == 0 &&
      length(proxmox_virtual_environment_firewall_options.unifi) == 0
    )
    error_message = "No firewall changes before cutover."
  }
}

run "unifi_firewall" {
  command = plan

  variables {
    unifi_firewall_sources = {
      admin = "10.77.1.241"
      aps   = ["10.77.1.202", "10.77.1.201"]
    }
  }

  assert {
    condition = (
      proxmox_virtual_environment_vm.unifi_controller.network_device[0].firewall &&
      !proxmox_virtual_environment_vm.unifi_controller.started &&
      !proxmox_virtual_environment_vm.unifi_controller.on_boot &&
      one(proxmox_virtual_environment_firewall_options.unifi).vm_id == 111 &&
      one(proxmox_virtual_environment_firewall_options.unifi).enabled &&
      one(proxmox_virtual_environment_firewall_options.unifi).input_policy == "DROP" &&
      one(proxmox_virtual_environment_firewall_options.unifi).output_policy == "ACCEPT"
    )
    error_message = "Filter inbound traffic only on the stopped controller VM."
  }

  assert {
    condition = [for r in one(proxmox_virtual_environment_firewall_rules.unifi).rule :
      "${r.iface} ${r.type} ${r.action} ${r.source} ${r.proto} ${r.dport}"] == [
      "net0 in ACCEPT 10.77.1.241 tcp 22,8443,11443",
      "net0 in ACCEPT 10.77.1.201,10.77.1.202 tcp 8080,8444",
      "net0 in ACCEPT 10.77.1.201,10.77.1.202 udp 3478,10001",
    ]
    error_message = "Do not grant APs administrative access or admit the whole management VLAN."
  }
}

run "reject_unifi_subnet" {
  command = plan

  variables {
    unifi_firewall_sources = { admin = "10.77.1.0/24", aps = ["10.77.1.201"] }
  }

  expect_failures = [proxmox_virtual_environment_firewall_rules.unifi]
}

run "reject_admin_on_proxmox_address" {
  command = plan

  variables {
    unifi_firewall_sources = { admin = "10.77.1.100", aps = ["10.77.1.201"] }
  }

  expect_failures = [proxmox_virtual_environment_firewall_rules.unifi]
}

run "reject_ap_on_broadcast_address" {
  command = plan

  variables {
    unifi_firewall_sources = { admin = "10.77.1.241", aps = ["10.77.1.255"] }
  }

  expect_failures = [proxmox_virtual_environment_firewall_rules.unifi]
}
