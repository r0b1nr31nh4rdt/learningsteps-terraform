resource "azurerm_virtual_network" "main" {
  name                = "vnet-${var.prefix}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.0.0.0/16"]

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}

resource "azurerm_subnet" "app" {
  name                 = "snet-app"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.1.0/24"]
}

resource "azurerm_network_security_group" "app" {
  name                = "nsg-app"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  # Priorities 100-199 are reserved for Sentinel's auto-block playbook
  # (templates/block-ip-playbook.json maintains ONE deny rule
  # "sentinel-blocklist" at priority 100 and appends each attacker IP to its
  # sourceAddressPrefixes; one rule per IP at a fixed priority failed with
  # SecurityRuleConflict from the second IP on). Found by testing: with the allow-* rules
  # originally at 100/110/120 and the deny rule at 200, the lower-numbered
  # (higher-precedence) allow-* rules always won and the auto-block was
  # silently a no-op — confirmed live (SSH and the app both remained
  # reachable from a "blocked" IP). Baseline allow rules now start at 1000
  # so the auto-block deny rule always evaluates first.
  #
  # No inline security_rule blocks on purpose: as soon as one is defined here,
  # Terraform owns the NSG's entire rule list and deletes every rule it
  # doesn't know about, including Sentinel's "sentinel-blocklist" rule.
  # The baseline rules are separate azurerm_network_security_rule resources
  # below, so Terraform only manages those and leaves Sentinel's alone.

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}

resource "azurerm_network_security_rule" "allow_ssh" {
  name                        = "allow-ssh"
  priority                    = 1000
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = var.admin_ip
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_network_security_rule" "allow_http" {
  name                        = "allow-http"
  priority                    = 1010
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "80"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}

resource "azurerm_network_security_rule" "allow_https" {
  name                        = "allow-https"
  priority                    = 1020
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.app.name
}


resource "azurerm_subnet_network_security_group_association" "app" {
  subnet_id                 = azurerm_subnet.app.id
  network_security_group_id = azurerm_network_security_group.app.id
}

# ── Day 4: Database isolation (VNet Integration in a peered VNet) ────────────
# Handbook: VNet Integration in a delegated snet-db of the main VNet. That needs
# the DB in the VNet's region, and West Europe gives this subscription
# SkuNotAvailable for PostgreSQL (2026-11-12/13). A Private Endpoint from West
# Europe to a DB elsewhere failed with InternalServerError on its NIC every time
# (2026-11-14). So: the DB gets its own VNet in var.db_location with the
# delegated subnet, peered with the main VNet. Same isolation as the handbook
# (no public access, private IP only), the VM reaches it over the peering.
resource "azurerm_virtual_network" "db" {
  name                = "vnet-${var.prefix}-db"
  location            = var.db_location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.1.0.0/16"] # must not overlap the main VNet (10.0.0.0/16)

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}

resource "azurerm_subnet" "db" {
  name                 = "snet-db"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.db.name
  address_prefixes     = ["10.1.1.0/24"]

  # Azure adds this endpoint itself when the Flexible Server is created in the
  # subnet; declaring it keeps plan free of drift.
  service_endpoints = ["Microsoft.Storage"]

  delegation {
    name = "postgresql"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# Peering in both directions: VM (10.0.1.0/24) <-> DB (10.1.1.0/24)
resource "azurerm_virtual_network_peering" "main_to_db" {
  name                      = "peer-main-to-db"
  resource_group_name       = azurerm_resource_group.main.name
  virtual_network_name      = azurerm_virtual_network.main.name
  remote_virtual_network_id = azurerm_virtual_network.db.id
}

resource "azurerm_virtual_network_peering" "db_to_main" {
  name                      = "peer-db-to-main"
  resource_group_name       = azurerm_resource_group.main.name
  virtual_network_name      = azurerm_virtual_network.db.name
  remote_virtual_network_id = azurerm_virtual_network.main.id
}

# Private DNS zone: resolves psql-<prefix>.postgres.database.azure.com to the
# private IP, but only from inside the linked VNets.
resource "azurerm_private_dns_zone" "postgres" {
  name                = "privatelink.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.main.name

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}

# Link to the main VNet: the VM resolves the DB name here
resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  name                  = "postgres-dns-link"
  resource_group_name   = azurerm_resource_group.main.name
  private_dns_zone_name = azurerm_private_dns_zone.postgres.name
  virtual_network_id    = azurerm_virtual_network.main.id

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}

# Link to the DB VNet: required by the Flexible Server (zone must be linked to
# the VNet it is integrated into)
resource "azurerm_private_dns_zone_virtual_network_link" "postgres_db" {
  name                  = "postgres-dns-link-db"
  resource_group_name   = azurerm_resource_group.main.name
  private_dns_zone_name = azurerm_private_dns_zone.postgres.name
  virtual_network_id    = azurerm_virtual_network.db.id

  # Azure Policy adds a created-on tag after creation; ignore it so plan stays clean
  lifecycle {
    ignore_changes = [tags["created-on"]]
  }
}
