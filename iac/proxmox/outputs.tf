output "tak_host_name" {
  value = proxmox_virtual_environment_vm.tak.name
}

output "tak_host_ip" {
  value = var.tak_ip
}

output "postgres_host_name" {
  value = proxmox_virtual_environment_vm.pg.name
}

# Feeds pg_host in ansible/inventory/group_vars/all/91-infra.yml (inventory-from-outputs.sh). On Proxmox this is an address,
# where on Azure it is the Flexible Server FQDN; everything downstream treats it the same.
output "postgres_host" {
  value = var.pg_ip
}

# Feeds docker_pool_base in 91-infra.yml. preflight checks /etc/docker/daemon.json against
# Ansible's copy, so the two must come from the same place.
output "docker_pool_base" {
  value = var.docker_pool_base
}

output "ansible_inventory" {
  description = "Paste into ansible/inventory/hosts.yml, or redirect to a file."
  value       = <<-EOT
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
              hosts: {}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
        tak_db:
          hosts:
            ${proxmox_virtual_environment_vm.pg.name}:
              ansible_host: ${var.pg_ip}
          vars:
            ansible_user: ${var.admin_username}
            ansible_become: true
  EOT
}
