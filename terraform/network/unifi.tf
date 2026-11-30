# WLANs require an AP group + user group id; look these up from the controller defaults.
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

  # Both APs are wired; meshing only adds a hidden mesh SSID per band.
  connectivity = { enabled = false }
}

# third_party_gateway = the RB5009 owns L3/DHCP; the controller only tags the VLAN.
resource "unifi_network" "vlan" {
  for_each            = local.wireless_vlans
  name                = upper(each.key)
  subnet              = each.value.subnet
  vlan                = each.value.vlan
  third_party_gateway = true
}

# DFLT — WPA3 transition (Apple TV and AV gear share this subnet; mDNS stays native).
resource "unifi_wlan" "dflt" {
  name           = "madviLANy"
  security       = "wpapsk"
  passphrase     = local.psk["dflt"].value
  wpa3           = { support = true, transition = true, fast_roaming = true }
  pmf_mode       = "optional"
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default" # 1 (2.4 GHz) / 3 (5 GHz) / 3 (6 GHz)

  # 802.11r (FT-PSK and FT-SAE) so iPhones hand off between the two APs, and a
  # 12 Mbps 2.4 GHz floor that drops 802.11b rates. 5 GHz stays at 6 Mbps until
  # AP 2's 5 GHz cell is fixed, so its edge clients aren't pushed to 2.4 GHz.
  fast_roaming_enabled       = true
  minrate_setting_preference = "manual"
  minimum_data_rate_2g_kbps  = 12000
  minimum_data_rate_5g_kbps  = 6000
  roaming_assistant_na       = { enabled = false }

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  network_id    = unifi_network.vlan["dflt"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

# KDS — WPA3-only.
resource "unifi_wlan" "kds" {
  name           = "madviLANy-kds"
  security       = "wpapsk"
  passphrase     = local.psk["kds"].value
  wpa3           = { support = true, transition = false, fast_roaming = true }
  pmf_mode       = "required"
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default" # 1 (2.4 GHz) / 3 (5 GHz) / 3 (6 GHz)

  # 802.11r (FT-PSK and FT-SAE) so iPhones hand off between the two APs, and a
  # 12 Mbps 2.4 GHz floor that drops 802.11b rates. 5 GHz stays at 6 Mbps until
  # AP 2's 5 GHz cell is fixed, so its edge clients aren't pushed to 2.4 GHz.
  fast_roaming_enabled       = true
  minrate_setting_preference = "manual"
  minimum_data_rate_2g_kbps  = 12000
  minimum_data_rate_5g_kbps  = 6000
  roaming_assistant_na       = { enabled = false }

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  network_id    = unifi_network.vlan["kds"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

# GST — WPA3 transition on a plain VLAN; RouterOS enforces guest routing policy.
resource "unifi_wlan" "gst" {
  name           = "madviLANy-gst"
  security       = "wpapsk"
  passphrase     = local.psk["gst"].value
  wpa3           = { support = true, transition = true, fast_roaming = false }
  pmf_mode       = "optional"
  bss_transition = true
  iapp_enabled   = true
  group_rekey    = 0
  dtim_mode      = "default" # 1 (2.4 GHz) / 3 (5 GHz) / 3 (6 GHz)

  # No 802.11r for guests: unknown devices matter more than roaming speed.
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

# Sonos legacy compatibility (WPA2 only, no PMF). Stays on DFLT so mDNS remains
# native. The speaker still uses it: move it to madviLANy (or wire it) before
# removing this, then delete the SSID with a `removed` block.
resource "unifi_wlan" "sonos" {
  name                       = "madviLANy-sonos"
  security                   = "wpapsk"
  passphrase                 = local.psk[var.sonos_wlan_psk_field].value
  wpa3                       = { support = false, transition = false }
  pmf_mode                   = "disabled"
  iapp_enabled               = true
  group_rekey                = 3600
  dtim_mode                  = "default" # 1 (2.4 GHz) / 3 (5 GHz) / 3 (6 GHz)
  wlan_band                  = "both"
  wlan_bands                 = ["2g", "5g"]
  no2ghz_oui                 = false
  minrate_setting_preference = "auto"
  minimum_data_rate_2g_kbps  = 1000
  minimum_data_rate_5g_kbps  = 6000

  mac_filter = {
    enabled = false
    policy  = "allow"
  }

  network_id    = unifi_network.vlan["dflt"].id
  ap_group      = { ids = [data.unifi_ap_group.default.id] }
  user_group_id = data.unifi_client_qos_rate.default.id
}

# Two roof-mounted U7-Pros at opposite ends of the house. Fixed channels from the
# 2026-11-30 survey: AP 1 hears a strong hidden network on 2.4 GHz ch 1, AP 2 hears
# one on ch 11, and a neighbour sits on 5 GHz ch 132. In Australia 5 GHz ch 36-64
# is capped at 200 mW EIRP; ch 100 (DFS) allows 1 W and ch 149-161 allows 4 W
# with no DFS, which fixes AP 2's weak 5 GHz cell (it auto-picked ch 40).
locals {
  access_points = {
    ap1 = { mac = "74:f9:2c:7c:f9:30", name = "AP 1 (ether4)", ng = "6", na = "100" }
    ap2 = { mac = "74:f9:2c:42:04:dc", name = "AP 2 (ether8)", ng = "1", na = "149" }
  }
}

# 2.4 GHz at medium power so clients prefer 5 GHz; 6 GHz at 160 MHz because two
# 320 MHz channels would overlap in AU's 500 MHz and iPhones top out at 160 MHz.
resource "unifi_device" "ap" {
  for_each          = local.access_points
  mac               = each.value.mac
  name              = each.value.name
  forget_on_destroy = false

  radio_table = [
    { name = "wifi0", radio = "ng", channel = each.value.ng, ht = 20, tx_power_mode = "medium" },
    { name = "wifi1", radio = "na", channel = each.value.na, ht = 80, tx_power_mode = "high" },
    { name = "wifi2", radio = "6e", channel = "auto", ht = 160, tx_power_mode = "auto" },
  ]
}

# Terraform state is local and was not carried to this machine; adopt the
# existing controller objects instead of creating duplicates.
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
  to = unifi_wlan.sonos
  id = "6a2751c83f86501dff4d2697"
}

import {
  to = unifi_device.ap["ap1"]
  id = "6b0d0d4320480b4c52d288b5"
}

import {
  to = unifi_device.ap["ap2"]
  id = "6a235a91239387a52956fe48"
}
