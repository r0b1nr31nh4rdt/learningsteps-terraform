# LearningSteps Lockdown

**English** · [Deutsch](README.de.md)

Hardening of a deliberately insecure Azure deployment (FastAPI app + PostgreSQL) following
Zero Trust principles, implemented with Terraform. This is the CyberSteps course project
"LearningSteps Lockdown"; the daily tasks are in [handbook.md](handbook.md), and the original
base-deployment instructions are in [README.base.md](README.base.md).

**Starting point:** SSH open to the internet with a static key, no TLS, no WAF, anonymous API
access, database publicly reachable with an `allow_all` firewall rule and a password stored in
plaintext.

**Result:** every layer now requires an identity, the network paths are closed, the database is
only reachable from inside the virtual network and no longer accepts passwords, and attackers
detected by Sentinel are blocked in the NSG automatically.

---

## Final architecture

```
                         Internet
                            │
              NSG nsg-app   │  22  → admin IP only
   sentinel-blocklist (100) │  80/443 → everyone (minus Sentinel blocklist)
                            ▼
 ┌──────────── West Europe · vnet-<prefix> 10.0.0.0/16 ────────────┐
 │ snet-app 10.0.1.0/24                                              │
 │  VM  ── NPMplus (TLS, Let's Encrypt) ── CrowdSec WAF (AppSec)     │
 │       └─ oauth2-proxy (Entra ID OIDC) ── FastAPI app :8000        │
 │            app logs in to the DB with the VM's managed identity   │
 └───────────────────────────────┬───────────────────────────────────┘
                                 │ VNet peering
 ┌──────────── France Central · vnet-<prefix>-db 10.1.0.0/16 ───────┐
 │ snet-db 10.1.1.0/24 (delegated)                                   │
 │  PostgreSQL Flexible Server 16 – no public access,                │
 │  Entra ID auth only (password auth disabled)                      │
 └───────────────────────────────────────────────────────────────────┘
 Private DNS zone privatelink.postgres.database.azure.com (linked to both VNets)
 Log Analytics + Microsoft Sentinel → analytics rule → automation rule → Logic App playbook
```

## What was hardened

| Day | Measure | Verified by |
|---|---|---|
| 1 | SSH login with Entra ID (`AADSSHLoginForLinux`, role *Virtual Machine Administrator Login*) instead of a key file | `az ssh vm` / `ssh -F azssh_config` works |
| 1 | NSG rule `allow-ssh` limited to the admin IP (`source_address_prefix = var.admin_ip`) | SSH from other IPs times out |
| 2 | NPMplus reverse proxy with a Let's Encrypt certificate | HTTPS → 200 with a valid certificate, HTTP → 301 |
| 2 | CrowdSec WAF (AppSec) enabled | SQLi and XSS payloads → 403 |
| 3 | Entra ID app registration (v2 tokens, scope `access_as_user`) + oauth2-proxy as `auth_request` in NPMplus | Without login or with a fake bearer token → 302 to Microsoft login; logged in → app reachable |
| 3 | Order identity → WAF | Unauthenticated SQLi → 302, authenticated SQLi → 403 |
| 3+ | Least privilege for the app: `appRoleAssignmentRequired = true` on the service principal, only the admin account assigned | Other tenant users are rejected by Entra before oauth2-proxy |
| 4 | Backup first (`pg_dump`), then migration to a database without a public endpoint | Laptop: `NXDOMAIN`; VM: resolves to `10.1.1.4`; data restored, `/entries` shows the seed entries |

### Beyond the handbook

- **NSG rules as separate resources.** Inline `security_rule` blocks make Terraform own the
  NSG's entire rule list, so every `terraform apply` deleted the rules written by Sentinel. The
  baseline rules are now `azurerm_network_security_rule` resources (adopted with `import`
  blocks) at priorities 1000+, and priorities 100–199 are reserved for Sentinel.
- **Sentinel playbook with a single blocklist rule.** The original playbook created one deny rule
  per IP at a fixed priority 100, so from the second attacker on it failed with
  `SecurityRuleConflict`. It now reads the rule `sentinel-blocklist`, merges new IPs into
  `sourceAddressPrefixes` and writes it back. Runs are serialized (concurrency 1), it stops if
  the rule can't be read, and the admin IP and `127.0.0.1` are never blocked. Real attackers have
  been blocked live.
- **Database login with Entra ID instead of a password.** The VM's managed identity has its own
  database role (`pgaadauth_create_principal`) with only `SELECT/INSERT/UPDATE/DELETE` on
  `entries`. A systemd timer fetches a token from IMDS every 15 minutes into a root-only file in
  `/run` and the app reads it via `PGPASSFILE`, so no app code change is needed: asyncpg opens a
  new pool per request and reads the file on every connection. Afterwards
  `db_password_auth_enabled = false`. See
  [scripts/setup-entra-db-auth.sh](scripts/setup-entra-db-auth.sh).
- **Drift-free `terraform plan`.** The `created-on` tag added by Azure Policy is ignored on every
  resource, `vm_agent_platform_updates_enabled` is set explicitly, the playbook template uses
  normalized parameter types, and role assignments no longer depend on deployment outputs.
- **Variables** `vm_size` (policy-compliant VM size), `db_location` and `db_password_auth_enabled`.

## Deviation from the handbook (Day 4)

The handbook uses VNet Integration in a delegated subnet of the existing VNet. That requires the
database to be in the same region as the VNet, and in West Europe this subscription got
`SkuNotAvailable` for PostgreSQL for several days. So:

- The database runs in **France Central** (`var.db_location`), integrated into its own VNet
  `vnet-<prefix>-db`.
- **VNet peering** in both directions connects it to the West Europe VNet. The private DNS zone
  is linked to both VNets.
- The isolation goal is the same: no public access, private IP only, reachable only from the
  VM. The VM was not replaced because `custom_data` builds the database FQDN statically.

## Troubleshooting / lessons learned

| Problem | Cause | Fix |
|---|---|---|
| `terraform apply` wanted to delete the Sentinel deny rules | Inline `security_rule` blocks make Terraform own the whole rule list | Separate `azurerm_network_security_rule` resources plus `import` blocks |
| Second auto-block failed with `SecurityRuleConflict` | One rule per IP, always at priority 100 | One collective rule `sentinel-blocklist`; the playbook merges IPs |
| `terraform plan` wanted to replace role assignments after a template change | `principal_id`/resource ID came from deployment outputs ("known after apply") | Static resource ID, `ignore_changes = [principal_id]` |
| Constant drift on many resources | Azure Policy adds a `created-on` tag | `lifecycle { ignore_changes = [tags["created-on"]] }` |
| NPMplus: "Unexpected token '<' … is not valid JSON" when saving | CrowdSec AppSec (rule `lfi`) blocked the admin `PUT` through the tunnel (127.0.0.1) | Turn the WAF off briefly, save, turn it back on |
| oauth2-proxy callback → 500 "neither the id_token nor the profileURL set an email" | The Entra account has no `mail` attribute | `OAUTH2_PROXY_OIDC_EMAIL_CLAIM=preferred_username` (now also in `setup-oauth2-proxy.sh`) |
| Sentinel alerts from your own IP during testing | Your own probes hit the 403 threshold | Admin IP and 127.0.0.1 on the playbook's never-block list; 127.0.0.1 excluded in the KQL |
| `ssh azureuser@<vm-ip>` → `Permission denied (publickey)` | Entra login uses the UPN as the user name and the certificate from `azssh_config` | `ssh -F azssh_config <vm-ip>` or `az ssh vm`; the certificate is valid for ~1 h |
| `azssh_config` contains duplicate entries | `az ssh config` appends instead of overwriting | Delete the file before regenerating it |
| Database migration: `SkuNotAvailable` in West Europe | No capacity for this subscription (the SKU catalog still listed B1ms as available) | Pin removed (`zone`), regions tested with a throwaway server: `germanywestcentral` restricted, `swedencentral`/`northeurope` SkuNotAvailable, `francecentral` OK |
| New attempt fails right away | After a failed create the server stays in `Dropping` for ~10 min; server names are globally unique | Wait until `az postgres flexible-server list` is empty |
| Private Endpoint (West Europe → DB in France Central) → `InternalServerError` | Error creating the endpoint's NIC; reproducible via the CLI too and with network policies disabled | Approach dropped → separate VNet + peering |
| Failed resources block the next `apply` | They are not in the state, so "already exists" | Delete them by hand |
| Drift after the database was created | Azure adds the `Microsoft.Storage` service endpoint and picks the zone itself | Declare `service_endpoints`, `ignore_changes = [zone]` |
| `psql: invalid sslmode value: "require""` | `systemctl show -p Environment` returns the URL with a closing quote | `DBURL=${DBURL%\"}` |
| Nothing reachable at the start of a session | A policy shuts down VMs on a schedule; the database is stopped too | Check `az vm start` / `az postgres flexible-server start` first |

**Most important lesson:** a migration that replaces a resource can fail for reasons outside
your own code (here, cloud capacity). The old server was gone before it was clear the new one
could not be created, and only the verified backup prevented data loss.

## Remaining risks (accepted / open)

- **Terraform state is local** and contains sensitive values. A remote backend with access
  control is open (`backend.tf.example`).
- The **database password** still exists in `custom_data`, the state and `terraform.tfvars`, but
  it no longer opens the database (password auth is disabled).
- **Root on the VM** can request a database token, because the app needs that access (assume
  breach).
- The **app has no authorization of its own**: whoever is assigned to the Entra app can read, change
  and delete everything. Mitigated by assigning only the admin account. oauth2-proxy sessions last
  7 days.
- The **NPMplus admin login** uses a dummy email. The password has been changed, and the panel is
  only reachable through the SSH tunnel.
- **CrowdSec console sharing** of alerts with the community: decision pending.

## Operations

```bash
# Start (policy shuts down VM/DB regularly)
az vm start -g rg-<prefix> -n vm-<prefix>
az postgres flexible-server start -g rg-<prefix> -n psql-<prefix>

# SSH with Entra ID
az ssh config -g rg-<prefix> -n vm-<prefix> --file azssh_config
ssh -F azssh_config <vm-ip>
ssh -F azssh_config -L 8081:127.0.0.1:81 <vm-ip>   # NPMplus admin panel

# Changes always via a saved plan
terraform plan -out tf.plan && terraform apply tf.plan && rm tf.plan
```

On a completely fresh deploy, the database bootstrap (cloud-init, `deploy.py`) still needs the
password, so `db_password_auth_enabled` defaults to `true`. Run
`scripts/setup-entra-db-auth.sh` afterwards and then set it to `false`.

## Relevant files

| File | Contents |
|---|---|
| [network.tf](network.tf) | VNets, subnets, peering, NSG and its rules, private DNS zone |
| [postgresql.tf](postgresql.tf) | Database without a public endpoint, Entra auth, Entra admin |
| [vm.tf](vm.tf) | VM with managed identity, Entra SSH extension, static database FQDN |
| [sentinel.tf](sentinel.tf) | Log Analytics, Sentinel, analytics rule, automation rule, roles |
| [templates/block-ip-playbook.json](templates/block-ip-playbook.json) | Logic App playbook (collective blocklist rule) |
| [scripts/setup-entra-db-auth.sh](scripts/setup-entra-db-auth.sh) | Switch the database login to the managed identity |
| [scripts/setup-oauth2-proxy.sh](scripts/setup-oauth2-proxy.sh) | oauth2-proxy installation including the email-claim fix |
