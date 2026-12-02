# --- connection -------------------------------------------------------------

variable "pve_endpoint" {
  description = "Proxmox API endpoint, e.g. https://pve01.example.com:8006/"
  type        = string
}

variable "pve_api_token" {
  description = "API token in the form user@realm!tokenid=uuid. Supply it from the environment (TF_VAR_pve_api_token), never in a .tfvars file that gets committed."
  type        = string
  sensitive   = true
}

variable "pve_insecure" {
  description = "Skip TLS verification on the API endpoint. Leave false once the node has a certificate the client trusts."
  type        = bool
  default     = false
}

variable "pve_ssh_username" {
  description = "User the provider SSHes to the node as, for disk import."
  type        = string
  default     = "root"
}

variable "pve_node" {
  description = "Proxmox node name to place the VMs on."
  type        = string
}

# --- placement and images ----------------------------------------------------

variable "datastore" {
  description = "Datastore for VM disks (local-lvm, local-zfs, a Ceph pool...)."
  type        = string
  default     = "local-lvm"
}

variable "snippets_datastore" {
  description = "Datastore holding cloud-init snippets. Must have the Snippets content type enabled - the default local does not, and the error when it is missing is unhelpful."
  type        = string
  default     = "local"
}

variable "ubuntu_image_url" {
  description = "Ubuntu cloud image. 22.04 and 24.04 are both first-class for infra-TAK."
  type        = string
  default     = "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img"
}

variable "tak_os" {
  description = <<-EOT
    OS of the TAK host: ubuntu (ubuntu_image_url, as the database VM) or almalinux9.
    infra-TAK supports the EL9 family (Rocky, RHEL, Alma) with dnf, firewalld and SELinux
    enforcing. The database VM stays on Ubuntu either way.
  EOT
  type        = string
  default     = "ubuntu"

  validation {
    condition     = contains(["ubuntu", "almalinux9"], var.tak_os)
    error_message = "tak_os is ubuntu or almalinux9."
  }
}

variable "almalinux9_image_url" {
  description = "AlmaLinux 9 cloud image, used when tak_os is almalinux9."
  type        = string
  default     = "https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2"
}

# --- naming and network -------------------------------------------------------

variable "name_prefix" {
  type    = string
  default = "org-dev-tak" # same convention as Azure: <org>-<env>-<project>
}

variable "network_bridge" {
  description = "Proxmox bridge the VMs attach to."
  type        = string
  default     = "vmbr0"
}

variable "vlan_id" {
  description = "VLAN tag, or null for an untagged bridge."
  type        = number
  default     = null
}

variable "gateway" {
  description = "Default gateway for both VMs."
  type        = string
}

variable "netmask" {
  description = "Prefix length, e.g. 24."
  type        = number
  default     = 24
}

variable "nameservers" {
  description = "Resolvers. Use the internal ones, so the private TAK service name resolves."
  type        = list(string)
}

variable "search_domain" {
  type    = string
  default = "example.com"
}

# --- the TAK host -------------------------------------------------------------

variable "tak_ip" {
  description = "Static address for the TAK host."
  type        = string
}

variable "tak_vm_id" {
  description = <<-EOT
    Proxmox VM ID for the TAK host, or null to let the provider pick. Set it when the
    cluster's IDs have gaps: the provider's next-ID lookup can keep proposing an ID that
    is already taken on another node and time out.
  EOT
  type        = number
  default     = null
}

variable "tak_cores" {
  type    = number
  default = 8
}

variable "tak_memory_mb" {
  type    = number
  default = 32768
}

variable "tak_os_disk_gb" {
  type    = number
  default = 128
}

variable "tak_data_disk_gb" {
  description = "Mounted at /var/lib/docker. infra-TAK's container layers and logs live here, not on the OS disk."
  type        = number
  default     = 512
}

# --- the database host ----------------------------------------------------------

variable "pg_ip" {
  description = "Static address for the PostgreSQL VM."
  type        = string
}

variable "pg_vm_id" {
  description = "Proxmox VM ID for the PostgreSQL host, or null to let the provider pick. See tak_vm_id."
  type        = number
  default     = null
}

variable "pg_cores" {
  type    = number
  default = 4
}

variable "pg_memory_mb" {
  type    = number
  default = 16384
}

variable "pg_os_disk_gb" {
  type    = number
  default = 64
}

variable "pg_data_disk_gb" {
  description = "Mounted at /var/lib/postgresql. Separate from the OS disk so a full database is a resize, not a dead VM."
  type        = number
  default     = 512
}

# --- access -------------------------------------------------------------------

variable "admin_username" {
  type    = string
  default = "takadmin"
}

variable "admin_public_key" {
  description = "SSH public key for admin_username on both VMs."
  type        = string
}

variable "docker_pool_base" {
  description = "Docker's default address pool on the TAK host. Docker's own default is 172.17.0.0/12, which silently swallows any on-prem destination inside it - the bridge route beats the default route. Clear this with IPAM."
  type        = string
  default     = "10.41.0.0/16"
}

variable "tags" {
  type    = list(string)
  default = ["tak", "terraform"]
}
