# LearningSteps Lockdown

[English](README.md) · **Deutsch**

Absicherung eines absichtlich unsicheren Azure-Deployments (FastAPI-App + PostgreSQL) nach
Zero-Trust-Prinzipien, umgesetzt mit Terraform. Kursprojekt „LearningSteps Lockdown“ von
CyberSteps. Die täglichen Aufgaben stehen in [handbook.md](handbook.md), die ursprüngliche
Anleitung zum Grund-Deployment in [README.base.md](README.base.md).

**Ausgangslage:** SSH offen fürs Internet mit statischem Schlüssel, kein TLS, keine WAF,
anonymer API-Zugriff, Datenbank öffentlich mit Firewall-Regel `allow_all` und Passwort im
Klartext.

**Ergebnis:** Jede Schicht verlangt eine Identität, die Netzwerkwege sind geschlossen, die
Datenbank ist nur aus dem eigenen Netz erreichbar und nimmt keine Passwörter mehr an. Angreifer
werden von Sentinel erkannt und automatisch in der NSG gesperrt.

---

## Endgültiger Aufbau

```
                         Internet
                            │
              NSG nsg-app   │  22  → nur Admin-IP
   sentinel-blocklist (100) │  80/443 → alle (außer Sentinel-Sperrliste)
                            ▼
 ┌──────────── West Europe · vnet-<prefix> 10.0.0.0/16 ────────────┐
 │ snet-app 10.0.1.0/24                                              │
 │  VM  ── NPMplus (TLS, Let's Encrypt) ── CrowdSec-WAF (AppSec)     │
 │       └─ oauth2-proxy (Entra ID OIDC) ── FastAPI-App :8000        │
 │            App meldet sich mit der Managed Identity der VM an     │
 └───────────────────────────────┬───────────────────────────────────┘
                                 │ VNet-Peering
 ┌──────────── France Central · vnet-<prefix>-db 10.1.0.0/16 ───────┐
 │ snet-db 10.1.1.0/24 (delegiert)                                   │
 │  PostgreSQL Flexible Server 16 – kein öffentlicher Zugang,        │
 │  nur Entra-ID-Anmeldung (Passwort-Login aus)                      │
 └───────────────────────────────────────────────────────────────────┘
 Private DNS-Zone privatelink.postgres.database.azure.com (mit beiden VNets verknüpft)
 Log Analytics + Microsoft Sentinel → Analyseregel → Automationsregel → Logic-App-Playbook
```

## Was abgesichert wurde

| Tag | Maßnahme | Nachweis |
|---|---|---|
| 1 | SSH-Login mit Entra ID (`AADSSHLoginForLinux`, Rolle *Virtual Machine Administrator Login*) statt Schlüsseldatei | `az ssh vm` / `ssh -F azssh_config` funktioniert |
| 1 | NSG-Regel `allow-ssh` nur für die Admin-IP (`source_address_prefix = var.admin_ip`) | SSH von anderen IPs läuft ins Leere |
| 2 | Reverse Proxy NPMplus mit Let's-Encrypt-Zertifikat | HTTPS → 200 mit gültigem Zertifikat, HTTP → 301 |
| 2 | CrowdSec-WAF (AppSec) aktiviert | SQLi- und XSS-Payloads → 403 |
| 3 | Entra-App-Registrierung (v2-Tokens, Scope `access_as_user`) + oauth2-proxy als `auth_request` in NPMplus | Ohne Anmeldung oder mit falschem Bearer-Token → 302 zum Microsoft-Login; angemeldet → App erreichbar |
| 3 | Reihenfolge Identität → WAF | SQLi ohne Anmeldung → 302, angemeldet → 403 |
| 3+ | Least Privilege für die App: `appRoleAssignmentRequired = true` am Service Principal, nur das Admin-Konto zugewiesen | Andere Benutzer des Tenants lehnt Entra schon vor oauth2-proxy ab |
| 4 | Erst Backup (`pg_dump`), dann Migration auf eine DB ohne öffentlichen Endpunkt | Laptop: `NXDOMAIN`; VM: löst auf `10.1.1.4` auf; Daten wieder eingespielt, `/entries` zeigt die Beispiel-Einträge |

### Über das Handbuch hinaus

- **NSG-Regeln als eigene Ressourcen.** Mit Inline-`security_rule` gehört Terraform die gesamte
  Regelliste der NSG. Dadurch hat jedes `terraform apply` die von Sentinel geschriebenen Regeln
  gelöscht. Die Basisregeln sind jetzt `azurerm_network_security_rule` (per `import` übernommen)
  auf den Prioritäten 1000+. Die Prioritäten 100–199 sind für Sentinel reserviert.
- **Sentinel-Playbook mit Sammelregel.** Das ursprüngliche Playbook legte pro IP eine
  Deny-Regel mit fester Priorität 100 an und scheiterte deshalb ab dem zweiten Angreifer an
  `SecurityRuleConflict`. Jetzt liest es die Regel `sentinel-blocklist`, ergänzt neue IPs in
  `sourceAddressPrefixes` und schreibt sie zurück. Die Läufe kommen nacheinander (Concurrency 1),
  das Playbook bricht ab, wenn die Regel nicht lesbar ist, und sperrt nie die Admin-IP oder
  `127.0.0.1`. Echte Angreifer wurden damit live gesperrt.
- **DB-Anmeldung mit Entra ID statt Passwort.** Die Managed Identity der VM hat eine eigene
  DB-Rolle (`pgaadauth_create_principal`) mit nur `SELECT/INSERT/UPDATE/DELETE` auf `entries`. Ein
  systemd-Timer holt alle 15 Minuten ein Token über IMDS in eine Datei, die nur root lesen kann
  und nur im RAM liegt (`/run`). Die App liest es über `PGPASSFILE`. Am App-Code ändert sich
  nichts: asyncpg baut pro Request einen neuen Pool und liest die Datei bei jeder Verbindung.
  Danach `db_password_auth_enabled = false`. Siehe
  [scripts/setup-entra-db-auth.sh](scripts/setup-entra-db-auth.sh).
- **`terraform plan` ohne Drift.** Der `created-on`-Tag der Azure Policy wird überall ignoriert,
  `vm_agent_platform_updates_enabled` ist explizit gesetzt, die Parameter-Typen im
  Playbook-Template sind vereinheitlicht, und die Rollenzuweisungen hängen nicht mehr an
  Deployment-Outputs.
- **Variablen** `vm_size` (Policy-konforme VM-Größe), `db_location` und `db_password_auth_enabled`.

## Abweichung vom Handbuch (Tag 4)

Das Handbuch nutzt VNet Integration in einem delegierten Subnetz des vorhandenen VNets. Dafür
muss die DB in derselben Region wie das VNet liegen, und in West Europe bekam dieses Abo über
mehrere Tage `SkuNotAvailable` für PostgreSQL. Deshalb:

- Die DB läuft in **France Central** (`var.db_location`), integriert in ein eigenes VNet
  `vnet-<prefix>-db`.
- **VNet-Peering** in beide Richtungen verbindet es mit dem VNet in West Europe. Die private
  DNS-Zone ist mit beiden VNets verknüpft.
- Das Ziel der Isolation ist dasselbe: kein öffentlicher Zugang, nur eine private IP, erreichbar
  nur von der VM. Die VM wurde nicht ersetzt, weil `custom_data` den DB-Hostnamen statisch
  zusammensetzt.

## Stolperfallen / Lessons Learned

| Problem | Ursache | Lösung |
|---|---|---|
| `terraform apply` wollte die Sentinel-Sperrregeln löschen | Inline-`security_rule` lässt Terraform die gesamte Regelliste verwalten | Eigene `azurerm_network_security_rule`-Ressourcen plus `import`-Blöcke |
| Zweite automatische Sperre scheiterte mit `SecurityRuleConflict` | Eine Regel pro IP, immer auf Priorität 100 | Eine Sammelregel `sentinel-blocklist`, das Playbook führt die IPs zusammen |
| `terraform plan` wollte nach einer Template-Änderung die Rollenzuweisungen ersetzen | `principal_id`/Ressourcen-ID kamen aus Deployment-Outputs („known after apply“) | Statische Ressourcen-ID, `ignore_changes = [principal_id]` |
| Ständiger Drift auf vielen Ressourcen | Azure Policy setzt einen `created-on`-Tag | `lifecycle { ignore_changes = [tags["created-on"]] }` |
| NPMplus: „Unexpected token '<' … is not valid JSON“ beim Speichern | CrowdSec AppSec (Regel `lfi`) blockte den Admin-`PUT` über den Tunnel (127.0.0.1) | WAF kurz aus, speichern, WAF wieder an |
| oauth2-proxy-Callback → 500 „neither the id_token nor the profileURL set an email“ | Das Entra-Konto hat kein `mail`-Attribut | `OAUTH2_PROXY_OIDC_EMAIL_CLAIM=preferred_username` (jetzt auch in `setup-oauth2-proxy.sh`) |
| Sentinel-Alarme von der eigenen IP beim Testen | Eigene Tests erreichten die 403-Schwelle | Admin-IP und 127.0.0.1 auf der Nie-sperren-Liste des Playbooks, 127.0.0.1 in der KQL ausgeschlossen |
| `ssh azureuser@<vm-ip>` → `Permission denied (publickey)` | Der Entra-Login nutzt den UPN als Benutzernamen und das Zertifikat aus `azssh_config` | `ssh -F azssh_config <vm-ip>` oder `az ssh vm`; das Zertifikat gilt ca. 1 h |
| `azssh_config` enthält doppelte Einträge | `az ssh config` hängt an, statt zu überschreiben | Datei vor dem Neuerzeugen löschen |
| DB-Migration: `SkuNotAvailable` in West Europe | Keine Kapazität für dieses Abo (der SKU-Katalog zeigte B1ms trotzdem als verfügbar) | Feste `zone` entfernt, Regionen mit Wegwerf-Server getestet: `germanywestcentral` gesperrt, `swedencentral`/`northeurope` SkuNotAvailable, `francecentral` OK |
| Neuer Versuch scheitert sofort | Nach einem Fehlschlag steht der Server ~10 Min. auf `Dropping`; Servernamen sind weltweit eindeutig | Warten, bis `az postgres flexible-server list` leer ist |
| Private Endpoint (West Europe → DB in France Central) → `InternalServerError` | Fehler beim Anlegen der NIC des Endpoints; auch per CLI und mit ausgeschalteten Netzwerk-Richtlinien reproduzierbar | Ansatz verworfen → eigenes VNet + Peering |
| Gescheiterte Ressourcen blockieren das nächste `apply` | Sie stehen nicht im State, also „already exists“ | Von Hand löschen |
| Drift nach dem Anlegen der DB | Azure ergänzt den Service-Endpoint `Microsoft.Storage` und wählt die Zone selbst | `service_endpoints` deklarieren, `ignore_changes = [zone]` |
| `psql: invalid sslmode value: "require""` | `systemctl show -p Environment` liefert die URL mit schließendem Anführungszeichen | `DBURL=${DBURL%\"}` |
| Zu Beginn einer Sitzung ist nichts erreichbar | Eine Policy schaltet VMs zeitgesteuert ab, die DB ist ebenfalls gestoppt | Zuerst `az vm start` / `az postgres flexible-server start` prüfen |

**Wichtigste Lehre:** Eine Migration, die eine Ressource ersetzt, kann an Faktoren außerhalb des
eigenen Codes scheitern, hier an der Kapazität in der Cloud. Der alte Server war schon weg, bevor
klar war, dass der neue nicht angelegt werden kann. Nur das vorher geprüfte Backup hat
Datenverlust verhindert.

## Restrisiken (bewusst akzeptiert / offen)

- Der **Terraform-State liegt lokal** und enthält sensible Werte. Ein Remote-Backend mit
  Zugriffsschutz ist noch offen (`backend.tf.example`).
- Das **DB-Passwort** steht noch in `custom_data`, im State und in `terraform.tfvars`, öffnet die
  DB aber nicht mehr (Passwort-Login aus).
- **Root auf der VM** kann ein DB-Token holen, denn die App braucht diesen Zugriff (Assume Breach).
- Die **App hat keine eigene Rechteverwaltung**: Wer der Entra-App zugewiesen ist, kann alles lesen,
  ändern und löschen. Abgemildert, weil nur das Admin-Konto zugewiesen ist. Sessions von
  oauth2-proxy gelten 7 Tage.
- Der **NPMplus-Admin-Login** nutzt eine Dummy-E-Mail. Das Passwort ist geändert, und das Panel
  ist nur über den SSH-Tunnel erreichbar.
- **CrowdSec Console**: Ob Alerts weiter mit der Community geteilt werden, ist noch nicht
  entschieden.

## Betrieb

```bash
# Starten (eine Policy schaltet VM/DB regelmäßig ab)
az vm start -g rg-<prefix> -n vm-<prefix>
az postgres flexible-server start -g rg-<prefix> -n psql-<prefix>

# SSH mit Entra ID
az ssh config -g rg-<prefix> -n vm-<prefix> --file azssh_config
ssh -F azssh_config <vm-ip>
ssh -F azssh_config -L 8081:127.0.0.1:81 <vm-ip>   # NPMplus-Admin-Panel

# Änderungen immer über einen gespeicherten Plan
terraform plan -out tf.plan && terraform apply tf.plan && rm tf.plan
```

Bei einem komplett neuen Deployment braucht die Einrichtung der DB (cloud-init, `deploy.py`) noch
das Passwort. Deshalb ist `db_password_auth_enabled` standardmäßig `true`. Danach
`scripts/setup-entra-db-auth.sh` ausführen und die Variable auf `false` setzen.

## Wichtige Dateien

| Datei | Inhalt |
|---|---|
| [network.tf](network.tf) | VNets, Subnetze, Peering, NSG und ihre Regeln, private DNS-Zone |
| [postgresql.tf](postgresql.tf) | DB ohne öffentlichen Endpunkt, Entra-Anmeldung, Entra-Admin |
| [vm.tf](vm.tf) | VM mit Managed Identity, Entra-SSH-Erweiterung, statischer DB-Hostname |
| [sentinel.tf](sentinel.tf) | Log Analytics, Sentinel, Analyseregel, Automationsregel, Rollen |
| [templates/block-ip-playbook.json](templates/block-ip-playbook.json) | Logic-App-Playbook (Sammelregel) |
| [scripts/setup-entra-db-auth.sh](scripts/setup-entra-db-auth.sh) | Umstellung der DB-Anmeldung auf die Managed Identity |
| [scripts/setup-oauth2-proxy.sh](scripts/setup-oauth2-proxy.sh) | Installation von oauth2-proxy inkl. Fix für den E-Mail-Claim |
