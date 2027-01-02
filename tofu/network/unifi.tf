data "unifi_ap_group" "default" {
  name = var.unifi_ap_group_name
}

data "unifi_client_qos_rate" "default" {
  name = var.unifi_user_group_name
}

resource "unifi_setting" "mgmt" {
  mgmt = {
    auto_upgrade = { enabled = true }
    ssh          = { enabled = false }
  }

  connectivity = { enabled = false }
}

resource "unifi_network" "vlan" {
  for_each            = local.wireless_vlans
  name                = upper(each.key)
  subnet              = each.value.subnet
  vlan                = each.value.vlan
  third_party_gateway = true
}

resource "unifi_wlan" "dflt" {
  name           = "madviLANy"
  security       = "wpapsk"
  passphrase     = local.psk["dflt"].value
  wpa3           = { support = true, transition = false, fast_roaming = true }
  pmf_mode       = "required"
  wlan_bands     = ["2g", "5g", "6g"]
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default"

  fast_roaming_enabled       = true
  minrate_setting_preference = "manual"
  minimum_data_rate_2g_kbps  = 12000
  minimum_data_rate_5g_kbps  = 6000

  roaming_assistant_na = { enabled = true, rssi = -75 }
  roaming_assistant_6e = { enabled = true, rssi = -78 }

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  network_id    = unifi_network.vlan["dflt"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

resource "unifi_wlan" "kds" {
  name           = "madviLANy-kds"
  security       = "wpapsk"
  passphrase     = local.psk["kds"].value
  wpa3           = { support = true, transition = false, fast_roaming = true }
  pmf_mode       = "required"
  wlan_bands     = ["2g", "5g", "6g"]
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default"

  fast_roaming_enabled       = true
  minrate_setting_preference = "manual"
  minimum_data_rate_2g_kbps  = 12000
  minimum_data_rate_5g_kbps  = 6000

  roaming_assistant_na = { enabled = true, rssi = -75 }
  roaming_assistant_6e = { enabled = true, rssi = -78 }

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  network_id    = unifi_network.vlan["kds"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

resource "unifi_wlan" "gst" {
  name           = "madviLANy-gst"
  security       = "wpapsk"
  passphrase     = local.psk["gst"].value
  wpa3           = { support = true, transition = true, fast_roaming = false }
  pmf_mode       = "optional"
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default"

  fast_roaming_enabled       = false
  minrate_setting_preference = "manual"
  minimum_data_rate_2g_kbps  = 12000
  minimum_data_rate_5g_kbps  = 6000
  roaming_assistant_na       = { enabled = false }

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  is_guest      = false
  l2_isolation  = true
  network_id    = unifi_network.vlan["gst"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

locals {
  access_points = {
    front = { mac = local.network.access_points.front.mac, name = "Front AP (ether8)", ng = "1", na = "149", six = "37" }
    rear  = { mac = local.network.access_points.rear.mac, name = "Rear AP (ether4)", ng = "6", na = "100", six = "69" }
  }
}

moved {
  from = unifi_device.ap["ap1"]
  to   = unifi_device.ap["front"]
}

moved {
  from = unifi_device.ap["ap2"]
  to   = unifi_device.ap["rear"]
}

resource "unifi_device" "ap" {
  for_each          = local.access_points
  mac               = each.value.mac
  name              = each.value.name
  forget_on_destroy = false

  radio_table = [
    { name = "wifi0", radio = "ng", channel = each.value.ng, ht = 20, tx_power_mode = "medium" },
    { name = "wifi1", radio = "na", channel = each.value.na, ht = 80, tx_power_mode = "high" },
    { name = "wifi2", radio = "6e", channel = each.value.six, ht = 160, tx_power_mode = "auto" },
  ]
}

import {
  to = unifi_network.vlan["dflt"]
  id = "6a235e24239387a52956fe57"
}

import {
  to = unifi_network.vlan["kds"]
  id = "6a235e23239387a52956fe54"
}

import {
  to = unifi_network.vlan["gst"]
  id = "6a235e24239387a52956fe5a"
}

import {
  to = unifi_wlan.dflt
  id = "6a1d2bf092cc244bfde76246"
}

import {
  to = unifi_wlan.kds
  id = "6a23691b239387a52956feae"
}

import {
  to = unifi_wlan.gst
  id = "6a236937239387a52956feb2"
}

import {
  to = unifi_device.ap["front"]
  id = "6b0d0d4320480b4c52d288b5"
}

import {
  to = unifi_device.ap["rear"]
  id = "6a235a91239387a52956fe48"
}
