#!/usr/bin/env bash
# Requiere: export CF_TOKEN=... CF_ZONE=...  (token con permiso Zone > Firewall Services > Edit)
: "${CF_TOKEN:?Define CF_TOKEN}"; : "${CF_ZONE:?Define CF_ZONE}"; IP="$1"
[ -z "$IP" ] && { echo "Uso: cf-unblock <IP>"; exit 1; }
IDS=$(curl -s "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/firewall/access_rules/rules?configuration.value=$IP" -H "Authorization: Bearer $CF_TOKEN" | jq -r '.result[].id')
for id in $IDS; do
  curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/firewall/access_rules/rules/$id" -H "Authorization: Bearer $CF_TOKEN" | jq -c '{success, id: .result.id}'
done
