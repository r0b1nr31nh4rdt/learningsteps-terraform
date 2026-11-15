#!/usr/bin/env bash
# Switch the LearningSteps API from the psqladmin password to Entra ID
# authentication with the VM's system-assigned managed identity.
#
# Run ON THE VM as root, AFTER the DB role for the identity exists
# (pgaadauth_create_principal, see notes) and while password auth is still on:
#   ssh -F azssh_config <vm-ip> 'sudo bash -s' < scripts/setup-entra-db-auth.sh
#
# How it works without touching the app code: the app builds a new asyncpg
# pool per request from DATABASE_URL. With no password in the URL, asyncpg
# reads it from $PGPASSFILE. A systemd timer keeps a fresh managed-identity
# token in that file (root-only, tmpfs under /run).
set -euo pipefail

MI_ROLE="vm-learningsteps"   # DB role name = display name of the VM's identity
TOKEN_DIR=/run/learningsteps
PASSFILE=$TOKEN_DIR/pgpass
UNIT=/etc/systemd/system/learningsteps.service

# Current (password) URL from the unit, only used once for the GRANTs below
OLD_URL=$(grep -o 'postgresql://[^ "]*' "$UNIT" || true)
if [[ -z "$OLD_URL" ]]; then
  OLD_URL=$(grep -o 'postgresql://[^ "]*' /etc/systemd/system/learningsteps.service.d/entra.conf 2>/dev/null || true)
fi
HOST=$(sed -E 's#^postgresql://[^@]+@([^/]+)/.*#\1#' <<<"$OLD_URL")
DB=$(sed -E 's#^postgresql://[^/]+/([^?]+).*#\1#' <<<"$OLD_URL")
NEW_URL="postgresql://${MI_ROLE}@${HOST}/${DB}?sslmode=require"
echo "DB host: $HOST, database: $DB, role: $MI_ROLE"

echo "== 1/5 Least-privilege grants for $MI_ROLE (as table owner psqladmin)"
if [[ "$OLD_URL" == postgresql://*:*@* ]]; then
  psql "$OLD_URL" -v ON_ERROR_STOP=1 <<SQL
GRANT CONNECT ON DATABASE "$DB" TO "$MI_ROLE";
GRANT USAGE ON SCHEMA public TO "$MI_ROLE";
GRANT SELECT, INSERT, UPDATE, DELETE ON entries TO "$MI_ROLE";
SQL
else
  echo "   unit has no password URL anymore, skipping (already switched?)"
fi

echo "== 2/5 Token refresher (managed identity -> \$PGPASSFILE)"
cat > /usr/local/bin/learningsteps-db-token <<SCRIPT
#!/usr/bin/env bash
set -euo pipefail
umask 077
install -d -m 700 $TOKEN_DIR
TOKEN=\$(curl -sf -H Metadata:true \
  "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fossrdbms-aad.database.windows.net" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')
printf '*:*:*:$MI_ROLE:%s\n' "\$TOKEN" > $PASSFILE.tmp
mv $PASSFILE.tmp $PASSFILE
SCRIPT
chmod 755 /usr/local/bin/learningsteps-db-token

cat > /etc/systemd/system/learningsteps-db-token.service <<UNITEOF
[Unit]
Description=Refresh Entra ID token for the LearningSteps database
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/learningsteps-db-token
UNITEOF

cat > /etc/systemd/system/learningsteps-db-token.timer <<UNITEOF
[Unit]
Description=Refresh the LearningSteps database token every 15 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
UNITEOF

systemctl daemon-reload
systemctl enable --now learningsteps-db-token.timer
systemctl start learningsteps-db-token.service

echo "== 3/5 Test login as $MI_ROLE with the token"
PGPASSFILE=$PASSFILE psql "$NEW_URL" -v ON_ERROR_STOP=1 -tAc "SELECT current_user, count(*) FROM entries"

echo "== 4/5 Remove the password from the app unit"
sed -i '/^Environment=DATABASE_URL=/d' "$UNIT"
install -d /etc/systemd/system/learningsteps.service.d
cat > /etc/systemd/system/learningsteps.service.d/entra.conf <<UNITEOF
[Unit]
Requires=learningsteps-db-token.service
After=learningsteps-db-token.service

[Service]
Environment=DATABASE_URL=$NEW_URL
Environment=PGPASSFILE=$PASSFILE
UNITEOF
systemctl daemon-reload
systemctl restart learningsteps

echo "== 5/5 Check the app"
sleep 3
curl -sf http://127.0.0.1:8000/entries | python3 -c 'import json,sys; d=json.load(sys.stdin); print("entries:", d["count"])'
if systemctl show learningsteps -p Environment | grep -q 'psqladmin:'; then
  echo "WARNING: password still visible in the unit environment"
else
  echo "OK: no password in the unit environment anymore"
fi
