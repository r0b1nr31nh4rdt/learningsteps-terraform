resource "azurerm_postgresql_flexible_server" "main" {
  name                   = "psql-${var.prefix}"
  location               = var.db_location
  resource_group_name    = azurerm_resource_group.main.name
  version                = "16"
  administrator_login    = var.db_admin_username
  administrator_password = var.db_admin_password
  sku_name               = "B_Standard_B1ms"
  storage_mb             = 32768
  # No fixed zone: Azure picks one with capacity.

  # Day 4: VNet Integration, no public endpoint. The server lives in
  # var.db_location (West Europe: SkuNotAvailable for this subscription) inside
  # its own VNet, peered with the main VNet (network.tf). Changing these on an
  # existing server forces Terraform to destroy and recreate it (backup first!).
  public_network_access_enabled = false
  delegated_subnet_id           = azurerm_subnet.db.id
  private_dns_zone_id           = azurerm_private_dns_zone.postgres.id

  depends_on = [azurerm_private_dns_zone_virtual_network_link.postgres_db]

  # Entra ID authentication: the app logs in with the VM's managed identity
  # (short-lived token, no stored password; scripts/setup-entra-db-auth.sh).
  # Password auth stays on for the switch-over and a fresh deploy (cloud-init
  # and deploy.py still bootstrap with psqladmin); afterwards set
  # db_password_auth_enabled = false so the password in custom_data, the state
  # and tfvars no longer opens the database.
  authentication {
    active_directory_auth_enabled = true
    password_auth_enabled         = var.db_password_auth_enabled
    tenant_id                     = data.azurerm_client_config.current.tenant_id
  }

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean.
  # zone: not pinned, Azure picks one with capacity; don't fight its choice.
  lifecycle {
    ignore_changes = [tags["created-on"], zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "app" {
  name      = var.db_name
  server_id = azurerm_postgresql_flexible_server.main.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# Entra admin of the server: the person running Terraform. Needed once to
# create the database role for the VM's managed identity
# (pgaadauth_create_principal); the app itself never uses this account.
data "azuread_user" "db_admin" {
  object_id = data.azurerm_client_config.current.object_id
}

resource "azurerm_postgresql_flexible_server_active_directory_administrator" "admin" {
  server_name         = azurerm_postgresql_flexible_server.main.name
  resource_group_name = azurerm_resource_group.main.name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  object_id           = data.azuread_user.db_admin.object_id
  principal_name      = data.azuread_user.db_admin.user_principal_name
  principal_type      = "User"
}
