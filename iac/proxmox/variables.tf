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

variable "tak_secondary_ips" {
  description = <<-EOT
    Static addresses for additional TAK hosts (<prefix>-host-2, -host-3, ...). Empty -
    the default - builds the single box. Secondaries exist for the dormant cluster work
    (cluster_mode); they get the same sizing and cloud-init as the primary.
  EOT
  type        = list(string)
  default     = []
}

variable "tak_secondary_vm_ids" {
  description = "Proxmox VM IDs for the secondaries, in the same order as tak_secondary_ips. Empty lets the provider pick. See tak_vm_id."
  type        = list(number)
  default     = []

  validation {
    condition     = length(var.tak_secondary_vm_ids) == 0 || length(var.tak_secondary_vm_ids) == length(var.tak_secondary_ips)
    error_message = "Give one VM ID per secondary address, or none."
  }
}

variable "tak_secondary_nodes" {
  description = <<-EOT
    Proxmox node for each secondary, in the same order as tak_secondary_ips. Empty - the
    default - puts them all on pve_node. Spreading the cluster over nodes is what makes a
    node failure survivable. Changing a running secondary's node migrates it (disks too)
    rather than rebuilding it.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.tak_secondary_nodes) == 0 || length(var.tak_secondary_nodes) == length(var.tak_secondary_ips)
    error_message = "Give one node per secondary address, or none."
  }
}

variable "tak_secondary_memory_mb" {
  description = "Memory for each secondary, in the same order as tak_secondary_ips. Empty gives every secondary tak_memory_mb."
  type        = list(number)
  default     = []

  validation {
    condition     = length(var.tak_secondary_memory_mb) == 0 || length(var.tak_secondary_memory_mb) == length(var.tak_secondary_ips)
    error_message = "Give one memory size per secondary address, or none."
  }
}

variable "lb_ips" {
  description = <<-EOT
    Static addresses for load balancers in front of a TAK cluster (<prefix>-lb-1, -lb-2).
    Empty - the default - builds none. They share a floating address through keepalived,
    which Ansible configures; this only creates the machines.
  EOT
  type        = list(string)
  default     = []
}

variable "lb_vm_ids" {
  description = "Proxmox VM IDs for the load balancers, in the same order as lb_ips. Empty lets the provider pick."
  type        = list(number)
  default     = []

  validation {
    condition     = length(var.lb_vm_ids) == 0 || length(var.lb_vm_ids) == length(var.lb_ips)
    error_message = "Give one VM ID per load balancer address, or none."
  }
}

variable "lb_nodes" {
  description = "Proxmox node for each load balancer, in the same order as lb_ips. Empty puts them all on pve_node; one per node keeps the floating address up when a node fails."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.lb_nodes) == 0 || length(var.lb_nodes) == length(var.lb_ips)
    error_message = "Give one node per load balancer address, or none."
  }
}

variable "lb_cores" {
  type    = number
  default = 2
}

variable "lb_memory_mb" {
  type    = number
  default = 2048
}

variable "lb_os_disk_gb" {
  type    = number
  default = 16
}

variable "tak_lb_vip" {
  description = <<-EOT
    The cluster's address, which devices connect to: keepalived keeps it on one load balancer.
    Set it exactly when lb_ips is set; it must not be one of them. Goes into the inventory as
    tak_lb_vip; this does not create anything.
  EOT
  type        = string
  default     = ""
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

variable "pg_replica_ips" {
  description = <<-EOT
    Static addresses for more database hosts (<prefix>-pg-2, -pg-3, ...). Empty - the
    default - builds the single database VM. With two, Ansible's pg_ha: patroni runs
    PostgreSQL as a three-member Patroni cluster with etcd. They get the database host's
    sizing and cloud-init.
  EOT
  type        = list(string)
  default     = []
}

variable "pg_replica_vm_ids" {
  description = "Proxmox VM IDs for the database replicas, in the same order as pg_replica_ips. Empty lets the provider pick."
  type        = list(number)
  default     = []

  validation {
    condition     = length(var.pg_replica_vm_ids) == 0 || length(var.pg_replica_vm_ids) == length(var.pg_replica_ips)
    error_message = "pg_replica_vm_ids needs one ID per address in pg_replica_ips, or none."
  }
}

variable "pg_replica_nodes" {
  description = "Proxmox node for each database replica, in the same order as pg_replica_ips. Empty puts them all on pve_node; spreading them over nodes is what lets the database survive a node failure."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.pg_replica_nodes) == 0 || length(var.pg_replica_nodes) == length(var.pg_replica_ips)
    error_message = "pg_replica_nodes needs one node per address in pg_replica_ips, or none."
  }
}

variable "pg_replica_memory_mb" {
  description = "Memory for each database replica, in the same order as pg_replica_ips. Empty gives every replica pg_memory_mb."
  type        = list(number)
  default     = []

  validation {
    condition     = length(var.pg_replica_memory_mb) == 0 || length(var.pg_replica_memory_mb) == length(var.pg_replica_ips)
    error_message = "pg_replica_memory_mb needs one value per address in pg_replica_ips, or none."
  }
}

variable "pg_witness_ip" {
  description = <<-EOT
    Static address for a witness VM (<prefix>-witness): the third etcd member of a Patroni
    cluster with only two database VMs, so that two members can always outvote one. Empty
    - the default - builds none. It runs no PostgreSQL. It only adds fault tolerance on a
    machine that fails separately from the two database VMs.
  EOT
  type        = string
  default     = ""
}

variable "pg_witness_vm_id" {
  description = "Proxmox VM ID for the witness, or null to let the provider pick."
  type        = number
  default     = null
}

variable "pg_witness_node" {
  description = "Proxmox node for the witness. Empty puts it on pve_node."
  type        = string
  default     = ""
}

variable "pg_witness_cores" {
  type    = number
  default = 2
}

# etcd alone: the management VM runs the rest.
variable "pg_witness_memory_mb" {
  type    = number
  default = 2048
}

variable "pg_witness_os_disk_gb" {
  type    = number
  default = 24
}

variable "pg_address" {
  description = <<-EOT
    The address TAK connects to the database on, when that is not pg_ip: a floating
    address in front of a Patroni cluster, routed to the current leader. Empty - the
    default - is pg_ip. The routing itself (HAProxy checking Patroni's REST API) is not
    built here.
  EOT
  type        = string
  default     = ""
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

# --- cluster support VMs (cluster_mode only; configure.sh asks) -----------------------

variable "mgmt_ip" {
  description = <<-EOT
    Static address for the management VM (<prefix>-mgmt): the infra-TAK console with its
    Cluster operations page, the runner that carries the operations out, and Nuthatch. Every
    cluster build has one; empty - the default, and every single or two server build - builds none.
  EOT
  type        = string
  default     = ""
}

variable "mgmt_vm_id" {
  description = "Proxmox VM ID for the management VM, or null to let the provider pick."
  type        = number
  default     = null
}

variable "mgmt_node" {
  description = "Proxmox node for the management VM. Empty puts it on pve_node."
  type        = string
  default     = ""
}

variable "mgmt_cores" {
  type    = number
  default = 2
}

# infra-TAK's console, the runner's Ansible runs, and Nuthatch (built with Node, which wants
# room while it builds).
variable "mgmt_memory_mb" {
  type    = number
  default = 4096
}

variable "mgmt_os_disk_gb" {
  type    = number
  default = 32
}

variable "observability_ip" {
  description = <<-EOT
    Static address for the observability VM (<prefix>-observability): Grafana, with
    VictoriaMetrics, VictoriaLogs and Tempo keeping the cluster's metrics, logs and traces
    (OpenTelemetry). Empty - the default - builds none. configure.sh asks on cluster builds.
  EOT
  type        = string
  default     = ""
}

variable "observability_vm_id" {
  description = "Proxmox VM ID for the observability VM, or null to let the provider pick."
  type        = number
  default     = null
}

variable "observability_node" {
  description = "Proxmox node for the observability VM. Empty puts it on pve_node."
  type        = string
  default     = ""
}

variable "observability_cores" {
  type    = number
  default = 2
}

variable "observability_memory_mb" {
  type    = number
  default = 4096
}

# What VictoriaMetrics, VictoriaLogs and Tempo keep lives on this disk.
variable "observability_os_disk_gb" {
  type    = number
  default = 60
}
