variable "unifi_api_url" {
  type        = string
  description = "UniFi OS Server URL (LAN). Do NOT include the /api path; the SDK discovers the Network API path."
  default     = "https://10.77.1.10:11443"
}

variable "unifi_ap_group_name" {
  type        = string
  description = "Controller AP group the SSIDs attach to (Settings -> WiFi)."
  default     = "All APs"
}

variable "unifi_user_group_name" {
  type        = string
  description = "Controller user group the SSIDs attach to."
  default     = "Default"
}
