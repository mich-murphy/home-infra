mock_provider "proxmox" {}
mock_provider "onepassword" {}

variables {
  proxmox_host    = "proxmox.test"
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
}
