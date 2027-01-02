mock_provider "proxmox" {
  mock_resource "proxmox_download_file" {
    defaults = { id = "local:iso/synthetic.iso" }
  }
}

variables {
  proxmox_endpoint = "https://proxmox.test:8006/"
}

run "talos_app_disk" {
  command = plan

  assert {
    condition = [
      for disk in proxmox_virtual_environment_vm.talos.disk :
      { serial = disk.serial, backup = disk.backup }
      if disk.interface == "scsi1"
    ] == [{ serial = "talos-app-lvm", backup = false }]
    error_message = "The VM must keep one separate, unbacked-up Talos app disk on scsi1."
  }
}
