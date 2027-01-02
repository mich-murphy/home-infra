data "onepassword_item" "unifi_controller" {
  vault = "5v7zjyz2kanfxgsui2jx735vum"
  title = "unifi_controller"
}

data "onepassword_item" "unifi_wlan_psks" {
  vault = "5v7zjyz2kanfxgsui2jx735vum"
  title = "unifi_wlan_psks"
}

locals {
  network = yamldecode(file("${path.module}/../../network/inventory.yaml")).network
  wireless_vlans = {
    for vlan in local.network.vlans : vlan.name => {
      vlan   = vlan.id
      subnet = "${vlan.gateway}/${split("/", vlan.subnet)[1]}"
    } if vlan.wireless
  }
  psk = data.onepassword_item.unifi_wlan_psks.section_map["WLAN"].field_map
}

provider "unifi" {
  username       = data.onepassword_item.unifi_controller.username
  password       = data.onepassword_item.unifi_controller.password
  api_url        = var.unifi_api_url
  allow_insecure = true
}
