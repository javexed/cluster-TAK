# Two VMs: the TAK host and its PostgreSQL server.
#
# The database is a separate VM, not infra-TAK's bundled takserver_db container, so that
# this build and the Azure one install TAK Server exactly the same way - native .deb
# against an external database. One install path to verify, one set of Ansible logic.
#
# Nothing here configures the machines beyond cloud-init. Everything else is the shared
# ansible/ tree, which does not care that these are Proxmox guests.

locals {
  tak_name            = "${var.name_prefix}-host-1"
  pg_name             = "${var.name_prefix}-pg-1"
  tak_secondary_names = [for i in range(length(var.tak_secondary_ips)) : "${var.name_prefix}-host-${i + 2}"]
  lb_names            = [for i in range(length(var.lb_ips)) : "${var.name_prefix}-lb-${i + 1}"]
  pg_replica_names    = [for i in range(length(var.pg_replica_ips)) : "${var.name_prefix}-pg-${i + 2}"]
  witness_name        = "${var.name_prefix}-witness"
  witness_node        = var.pg_witness_node != "" ? var.pg_witness_node : var.pve_node

  # Cluster support VMs, each only when its address is given.
  support_vms = { for k, v in {
    mgmt          = { ip = var.mgmt_ip, vm_id = var.mgmt_vm_id, node = var.mgmt_node, cores = var.mgmt_cores, memory_mb = var.mgmt_memory_mb, disk_gb = var.mgmt_os_disk_gb }
    observability = { ip = var.observability_ip, vm_id = var.observability_vm_id, node = var.observability_node, cores = var.observability_cores, memory_mb = var.observability_memory_mb, disk_gb = var.observability_os_disk_gb }
    } : k => merge(v, { name = "${var.name_prefix}-${k}", node = v.node != "" ? v.node : var.pve_node }) if v.ip != ""
  }

  # Node of each secondary and load balancer (pve_node unless placed elsewhere).
  tak_secondary_nodes = [for i in range(length(var.tak_secondary_ips)) : length(var.tak_secondary_nodes) > 0 ? var.tak_secondary_nodes[i] : var.pve_node]
  lb_nodes            = [for i in range(length(var.lb_ips)) : length(var.lb_nodes) > 0 ? var.lb_nodes[i] : var.pve_node]
  pg_replica_nodes    = [for i in range(length(var.pg_replica_ips)) : length(var.pg_replica_nodes) > 0 ? var.pg_replica_nodes[i] : var.pve_node]

  # A VM imports its disk from an image on its own node, so every node in use gets a copy.
  extra_image_nodes = setsubtract(toset(concat(local.tak_secondary_nodes, local.lb_nodes, local.pg_replica_nodes, var.pg_witness_ip != "" ? [local.witness_node] : [], [for v in values(local.support_vms) : v.node])), [var.pve_node])
  image_ids = merge(
    { (var.pve_node) = proxmox_download_file.ubuntu.id },
    { for n, f in proxmox_download_file.ubuntu_extra : n => f.id },
  )

  tak_image_id = var.tak_os == "almalinux9" ? proxmox_download_file.almalinux9[0].id : proxmox_download_file.ubuntu.id
  # The group that grants sudo: sudo on Ubuntu, wheel on EL.
  tak_admin_group = var.tak_os == "almalinux9" ? "wheel" : "sudo"
}

# The provider imports this once and both VMs clone from it. file_id is referenced by the
# disk blocks below rather than by a template VM, which avoids keeping a template in sync.
resource "proxmox_download_file" "ubuntu" {
  content_type = "iso"
  datastore_id = var.snippets_datastore
  node_name    = var.pve_node
  url          = var.ubuntu_image_url
  file_name    = "ubuntu-cloudimg-${var.name_prefix}.img"
  overwrite    = false
}

# Only when the TAK host runs AlmaLinux. The image is qcow2; the iso content type wants an
# .img or .iso name, and the import reads the format from the file, not the name.
resource "proxmox_download_file" "almalinux9" {
  count = var.tak_os == "almalinux9" ? 1 : 0

  content_type = "iso"
  datastore_id = var.snippets_datastore
  node_name    = var.pve_node
  url          = var.almalinux9_image_url
  file_name    = "almalinux9-cloudimg-${var.name_prefix}.img"
  overwrite    = false
}

resource "proxmox_download_file" "ubuntu_extra" {
  for_each = local.extra_image_nodes

  content_type = "iso"
  datastore_id = var.snippets_datastore
  node_name    = each.key
  url          = var.ubuntu_image_url
  file_name    = "ubuntu-cloudimg-${var.name_prefix}.img"
  overwrite    = false
}

# --- cloud-init -----------------------------------------------------------------

# Rendered as snippets rather than passed through the provider's user_account block,
# because the TAK host needs a full user-data document - daemon.json has to exist before
# Docker is installed, and the provider's shorthand cannot express that.
resource "proxmox_virtual_environment_file" "tak_user_data" {
  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = var.pve_node

  source_raw {
    file_name = "${local.tak_name}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/tak-host.yaml.tftpl", {
      hostname         = local.tak_name
      username         = var.admin_username
      admin_group      = local.tak_admin_group
      ssh_key          = var.admin_public_key
      docker_pool_base = var.docker_pool_base
      pg_host          = var.pg_ip
    })
  }
}

resource "proxmox_virtual_environment_file" "tak_secondary_user_data" {
  count = length(var.tak_secondary_ips)

  # On the VM's own node: the snippets datastore is per node. Same file name everywhere,
  # so a VM that moves keeps the same user_data_file_id.
  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = local.tak_secondary_nodes[count.index]

  source_raw {
    file_name = "${local.tak_secondary_names[count.index]}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/tak-host.yaml.tftpl", {
      hostname         = local.tak_secondary_names[count.index]
      username         = var.admin_username
      admin_group      = "sudo" # secondaries are built from the Ubuntu image
      ssh_key          = var.admin_public_key
      docker_pool_base = var.docker_pool_base
      pg_host          = var.pg_ip
    })
  }
}

resource "proxmox_virtual_environment_file" "pg_user_data" {
  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = var.pve_node

  source_raw {
    file_name = "${local.pg_name}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/pg-host.yaml.tftpl", {
      hostname = local.pg_name
      username = var.admin_username
      ssh_key  = var.admin_public_key
    })
  }
}

resource "proxmox_virtual_environment_file" "pg_replica_user_data" {
  count = length(var.pg_replica_ips)

  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = local.pg_replica_nodes[count.index]

  source_raw {
    file_name = "${local.pg_replica_names[count.index]}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/pg-host.yaml.tftpl", {
      hostname = local.pg_replica_names[count.index]
      username = var.admin_username
      ssh_key  = var.admin_public_key
    })
  }
}

# --- the TAK host -----------------------------------------------------------------

resource "proxmox_virtual_environment_vm" "tak" {
  name      = local.tak_name
  node_name = var.pve_node
  vm_id     = var.tak_vm_id
  tags      = var.tags

  # One VM at a time. Both import the cloud image onto the same datastore, and on a
  # busy ZFS pool two concurrent imports made `zfs create` time out ("scsi0: unable to
  # parse volume ID"), leaving this VM tainted. Costs about a minute and a half.
  depends_on = [proxmox_virtual_environment_vm.pg, proxmox_virtual_environment_file.tak_user_data]

  # The guest agent is what lets Proxmox report the VM's address and shut it down
  # cleanly. cloud-init installs qemu-guest-agent; without it, `tofu apply` waits for an
  # IP that never arrives and times out after ten minutes.
  agent {
    enabled = true
  }

  cpu {
    cores = var.tak_cores
    # host passes the physical CPU flags through. TAK Server's JVM and the TLS work on
    # 8089 both benefit, and there is no live migration requirement here that would
    # argue for a lowest-common-denominator model.
    type = "host"
  }

  memory {
    dedicated = var.tak_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.tak_image_id
    interface    = "scsi0"
    size         = var.tak_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  disk {
    datastore_id = var.datastore
    interface    = "scsi1"
    size         = var.tak_data_disk_gb
    discard      = "on"
    ssd          = true
    file_format  = "raw"
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    # Written out rather than taken from the snippet resource: an edit to the cloud-init
    # template replaces the snippet, and its "known after apply" id would then rebuild
    # this running VM - for a file read only at first boot. depends_on keeps the order.
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.tak_name}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.tak_ip}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    # The downloaded image gets a new id when the URL's content changes upstream, and
    # Ubuntu republishes `current` constantly. Without this, a routine plan wants to
    # rebuild the VM from scratch.
    ignore_changes = [disk[0].file_id]
  }
}

# --- additional TAK hosts (cluster work; none by default) ------------------------------

resource "proxmox_virtual_environment_vm" "tak_secondary" {
  count     = length(var.tak_secondary_ips)
  name      = local.tak_secondary_names[count.index]
  node_name = local.tak_secondary_nodes[count.index]
  vm_id     = length(var.tak_secondary_vm_ids) > 0 ? var.tak_secondary_vm_ids[count.index] : null
  tags      = var.tags

  # A node change moves the VM, disks included, instead of destroying and rebuilding it.
  migrate = true

  # After the primary, for the same reason the primary waits for the database. Several
  # secondaries still import in parallel with each other.
  depends_on = [proxmox_virtual_environment_vm.tak, proxmox_virtual_environment_file.tak_secondary_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = var.tak_cores
    type  = "host"
  }

  memory {
    dedicated = length(var.tak_secondary_memory_mb) > 0 ? var.tak_secondary_memory_mb[count.index] : var.tak_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.image_ids[local.tak_secondary_nodes[count.index]]
    interface    = "scsi0"
    size         = var.tak_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  disk {
    datastore_id = var.datastore
    interface    = "scsi1"
    size         = var.tak_data_disk_gb
    discard      = "on"
    ssd          = true
    file_format  = "raw"
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    # user_data_file_id is written out rather than taken from the snippet resource: when
    # the VM moves node the snippet is recreated there under the same id, and an id that is
    # "known after apply" would force this VM to be rebuilt instead of migrated.
    # depends_on keeps the order.
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.tak_secondary_names[count.index]}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.tak_secondary_ips[count.index]}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# --- load balancers (cluster work; none by default) ------------------------------------

resource "proxmox_virtual_environment_file" "lb_user_data" {
  count = length(var.lb_ips)

  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = local.lb_nodes[count.index]

  source_raw {
    file_name = "${local.lb_names[count.index]}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/lb-host.yaml.tftpl", {
      hostname = local.lb_names[count.index]
      username = var.admin_username
      ssh_key  = var.admin_public_key
    })
  }
}

resource "proxmox_virtual_environment_vm" "lb" {
  count     = length(var.lb_ips)
  name      = local.lb_names[count.index]
  node_name = local.lb_nodes[count.index]
  vm_id     = length(var.lb_vm_ids) > 0 ? var.lb_vm_ids[count.index] : null
  tags      = var.tags
  migrate   = true

  # After the TAK hosts, for the same cloud-image import reason as the others.
  depends_on = [proxmox_virtual_environment_vm.tak_secondary, proxmox_virtual_environment_file.lb_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = var.lb_cores
    type  = "host"
  }

  memory {
    dedicated = var.lb_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.image_ids[local.lb_nodes[count.index]]
    interface    = "scsi0"
    size         = var.lb_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.lb_names[count.index]}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.lb_ips[count.index]}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# --- the database host ---------------------------------------------------------------

resource "proxmox_virtual_environment_vm" "pg" {
  name      = local.pg_name
  node_name = var.pve_node
  vm_id     = var.pg_vm_id
  tags      = var.tags

  depends_on = [proxmox_virtual_environment_file.pg_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = var.pg_cores
    type  = "host"
  }

  memory {
    dedicated = var.pg_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = proxmox_download_file.ubuntu.id
    interface    = "scsi0"
    size         = var.pg_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  disk {
    datastore_id = var.datastore
    interface    = "scsi1"
    size         = var.pg_data_disk_gb
    discard      = "on"
    ssd          = true
    file_format  = "raw"
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    # Written out, as for the TAK host: a template edit must not rebuild the database VM.
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.pg_name}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.pg_ip}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# Standbys for a Patroni cluster (pg_ha: patroni in Ansible): the same machine as the
# database host, built empty. Patroni copies the data from the leader.
resource "proxmox_virtual_environment_vm" "pg_replica" {
  count     = length(var.pg_replica_ips)
  name      = local.pg_replica_names[count.index]
  node_name = local.pg_replica_nodes[count.index]
  vm_id     = length(var.pg_replica_vm_ids) > 0 ? var.pg_replica_vm_ids[count.index] : null
  tags      = var.tags

  depends_on = [proxmox_virtual_environment_vm.pg, proxmox_virtual_environment_file.pg_replica_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = var.pg_cores
    type  = "host"
  }

  memory {
    dedicated = length(var.pg_replica_memory_mb) > 0 ? var.pg_replica_memory_mb[count.index] : var.pg_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.image_ids[local.pg_replica_nodes[count.index]]
    interface    = "scsi0"
    size         = var.pg_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  disk {
    datastore_id = var.datastore
    interface    = "scsi1"
    size         = var.pg_data_disk_gb
    discard      = "on"
    ssd          = true
    file_format  = "raw"
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.pg_replica_names[count.index]}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.pg_replica_ips[count.index]}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# --- the witness (a two-database Patroni cluster's third etcd member) ---------------

resource "proxmox_virtual_environment_file" "witness_user_data" {
  count = var.pg_witness_ip != "" ? 1 : 0

  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = local.witness_node

  source_raw {
    file_name = "${local.witness_name}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/witness-host.yaml.tftpl", {
      hostname = local.witness_name
      username = var.admin_username
      ssh_key  = var.admin_public_key
    })
  }
}

resource "proxmox_virtual_environment_vm" "witness" {
  count     = var.pg_witness_ip != "" ? 1 : 0
  name      = local.witness_name
  node_name = local.witness_node
  vm_id     = var.pg_witness_vm_id
  tags      = var.tags
  migrate   = true

  depends_on = [proxmox_virtual_environment_vm.pg, proxmox_virtual_environment_file.witness_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = var.pg_witness_cores
    type  = "host"
  }

  memory {
    dedicated = var.pg_witness_memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.image_ids[local.witness_node]
    interface    = "scsi0"
    size         = var.pg_witness_os_disk_gb
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${local.witness_name}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${var.pg_witness_ip}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# --- cluster support VMs: the management VM and the observability VM ----------------

resource "proxmox_virtual_environment_file" "support_user_data" {
  for_each = local.support_vms

  content_type = "snippets"
  datastore_id = var.snippets_datastore
  node_name    = each.value.node

  source_raw {
    file_name = "${each.value.name}-user-data.yaml"
    data = templatefile("${path.module}/cloud-init/support-host.yaml.tftpl", {
      hostname = each.value.name
      username = var.admin_username
      ssh_key  = var.admin_public_key
    })
  }
}

resource "proxmox_virtual_environment_vm" "support" {
  for_each  = local.support_vms
  name      = each.value.name
  node_name = each.value.node
  vm_id     = each.value.vm_id
  tags      = var.tags
  migrate   = true

  depends_on = [proxmox_virtual_environment_file.support_user_data]

  agent {
    enabled = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory_mb
  }

  disk {
    datastore_id = var.datastore
    file_id      = local.image_ids[each.value.node]
    interface    = "scsi0"
    size         = each.value.disk_gb
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge  = var.network_bridge
    vlan_id = var.vlan_id
  }

  initialization {
    datastore_id      = var.datastore
    user_data_file_id = "${var.snippets_datastore}:snippets/${each.value.name}-user-data.yaml"

    ip_config {
      ipv4 {
        address = "${each.value.ip}/${var.netmask}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
      domain  = var.search_domain
    }
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

