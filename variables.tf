variable "prefix" {
  description = "Prefix for all resource names"
  type        = string
  default     = "learningsteps"
}

variable "location" {
  description = "Azure region"
  type        = string
  default     = "westeurope"
}

variable "vm_admin_username" {
  description = "Admin username for the VM"
  type        = string
  default     = "azureuser"
}

variable "vm_admin_ssh_key" {
  description = "SSH public key for VM access"
  type        = string
}

variable "admin_ip" {
  description = "Öffentliche IP für SSH-Zugriff (CIDR, z.B. 1.2.3.4/32)"
  type        = string
}

variable "db_admin_username" {
  description = "Administrator username for PostgreSQL"
  type        = string
  default     = "psqladmin"
}

variable "db_admin_password" {
  description = "Administrator password for PostgreSQL"
  type        = string
  sensitive   = true
}

variable "db_name" {
  description = "Name of the application database"
  type        = string
  default     = "learning_journal"
}

variable "vm_size" {
  description = "VM size auf Policy kompatible Größe festlegen"
  type        = string
  default     = "Standard_D2s_v6"
}