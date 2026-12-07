# Home infrastructure terms

Use these terms for the infrastructure this repository manages.

**RouterOS firewall policy**: the ordered traffic rules and NAT that the router
enforces in strict or recovery mode. Avoid "router rules" and "firewall
config."

**Docker host provisioning**: the Ansible setup of the Docker host, which
covers the Docker runtime, storage mounts, published-port policy, daemon
policy, and the bootstrap stack. Avoid "media role" and "app stack
deployment."
