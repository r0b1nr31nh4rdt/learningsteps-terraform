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
