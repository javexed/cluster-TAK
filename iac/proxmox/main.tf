# Two VMs: the TAK host and its PostgreSQL server.
#
# The database is a separate VM, not infra-TAK's bundled takserver_db container, so that
# this build and the Azure one install TAK Server exactly the same way - native .deb
# against an external database. One install path to verify, one set of Ansible logic.
#
# Nothing here configures the machines beyond cloud-init. Everything else is the shared
# ansible/ tree, which does not care that these are Proxmox guests.

locals {
  tak_name = "${var.name_prefix}-host-1"
  pg_name  = "${var.name_prefix}-pg-1"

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
