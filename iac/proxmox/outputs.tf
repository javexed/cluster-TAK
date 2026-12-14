output "tak_host_name" {
  value = proxmox_virtual_environment_vm.tak.name
}

output "tak_host_ip" {
  value = var.tak_ip
}

output "tak_secondary_ips" {
  value = var.tak_secondary_ips
}

output "lb_ips" {
  value = var.lb_ips
}

output "postgres_host_name" {
  value = proxmox_virtual_environment_vm.pg.name
}

# Feeds pg_host in ansible/inventory/group_vars/all/91-infra.yml (inventory-from-outputs.sh). On Proxmox this is an address,
# where on Azure it is the Flexible Server FQDN; everything downstream treats it the same.
output "postgres_host" {
  value = var.pg_address != "" ? var.pg_address : var.pg_ip
}

# Feeds docker_pool_base in 91-infra.yml. preflight checks /etc/docker/daemon.json against
# Ansible's copy, so the two must come from the same place.
output "docker_pool_base" {
  value = var.docker_pool_base
}

# The secondaries as inventory lines, indented for their place under tak_secondary.hosts
# below, so that with none the output is exactly what it always was: `hosts: {}`.
# provision.sh reads hosts.yml with sed, so the plain unquoted style matters.
locals {
  tak_secondary_inventory = length(var.tak_secondary_ips) == 0 ? " {}" : join("", [
    for i, ip in var.tak_secondary_ips :
    "\n            ${local.tak_secondary_names[i]}:\n              ansible_host: ${ip}\n              overlay_self_ip: ${ip}"
  ])
  witness_inventory = var.pg_witness_ip == "" ? " {}" : "\n        ${local.witness_name}:\n          ansible_host: ${var.pg_witness_ip}"
  support_inventory = { for k in ["mgmt", "observability"] : k => contains(keys(local.support_vms), k) ? "\n        ${local.support_vms[k].name}:\n          ansible_host: ${local.support_vms[k].ip}" : " {}" }
  lb_inventory = length(var.lb_ips) == 0 ? " {}" : join("", [
    for i, ip in var.lb_ips :
    "\n        ${local.lb_names[i]}:\n          ansible_host: ${ip}"
  ])
  pg_replica_inventory = join("", [
    for i, ip in var.pg_replica_ips :
    "\n        ${local.pg_replica_names[i]}:\n          ansible_host: ${ip}"
  ])
}

output "ansible_inventory" {
  description = "Paste into ansible/inventory/hosts.yml, or redirect to a file."
  precondition {
    condition     = (length(var.lb_ips) == 0) == (var.tak_lb_vip == "") && !contains(var.lb_ips, var.tak_lb_vip)
    error_message = "Load balancers need tak_lb_vip, their shared address, and it must not be one of lb_ips; without lb_ips leave it empty."
  }
  value = <<-EOT
    all:
      children:
        tak_hosts:
          children:
            tak_primary:
              hosts:
                ${proxmox_virtual_environment_vm.tak.name}:
                  ansible_host: ${var.tak_ip}
                  overlay_self_ip: ${var.tak_ip}
            tak_secondary:
              hosts:${local.tak_secondary_inventory}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        tak_db:
          hosts:
            ${proxmox_virtual_environment_vm.pg.name}:
              ansible_host: ${var.pg_ip}${local.pg_replica_inventory}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        pg_witness:
          hosts:${local.witness_inventory}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        management:
          hosts:${local.support_inventory["mgmt"]}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        observability:
          hosts:${local.support_inventory["observability"]}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        tak_lb:
          hosts:${local.lb_inventory}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true%{if var.tak_lb_vip != ""}
            tak_lb_vip: ${var.tak_lb_vip}%{endif}
  EOT
}
