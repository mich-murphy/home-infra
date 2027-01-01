variable "proxmox_host" {
  type        = string
  description = "Proxmox API and SSH host; defaults to its Tailscale MagicDNS name."
  default     = "proxmox"
}

variable "unifi_ssh_public_key" {
  type        = string
  description = "SSH public key for the mm user on the UniFi OS Server VM."
  default     = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJB/6HGQa6B3kSZqVosObsWeiRSI5UsKkeBkLsxPlWqQ"
}

variable "truenas_macaddr" {
  type        = string
  description = "Pinned TrueNAS VM NIC MAC address. Provide via TF_VAR_truenas_macaddr in the ignored root .envrc."
  sensitive   = true
}

variable "ubuntu_server_24_04_template_vmid" {
  type        = number
  description = "Proxmox VMID for the ubuntu-server-24-04 cloud-init template."
  default     = 9003
}
