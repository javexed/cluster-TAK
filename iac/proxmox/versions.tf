# OpenTofu, not Terraform: HashiCorp moved Terraform to the BUSL, and OpenTofu is the
# MPL-2.0 fork. The configuration is identical HCL, so `terraform` works too if that is
# what your environment already has.

terraform {
  required_version = ">= 1.6"

  required_providers {
    proxmox = {
      # bpg/proxmox, not Telmate/proxmox. The Telmate provider has been unmaintained for
      # long stretches and does not handle cloud-init as a first-class object.
      source  = "bpg/proxmox"
      version = "~> 0.66"
    }
  }
}

provider "proxmox" {
  endpoint = var.pve_endpoint
  # An API token, not a password. Create it in the Proxmox UI under
  # Datacenter -> Permissions -> API Tokens, and give it PVEVMAdmin on /vms plus
  # Datastore.AllocateSpace on the storage this uses.
  api_token = var.pve_api_token
  insecure  = var.pve_insecure

  ssh {
    # The provider shells into the node for a few operations cloud-init cannot do
    # through the API, chiefly importing a disk image.
    agent    = true
    username = var.pve_ssh_username
  }
}
