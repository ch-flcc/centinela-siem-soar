#!/usr/bin/env bash
# Prueba las 4 ramas del workflow de Shuffle sin Wazuh (IP de documentación RFC 5737/3849)
# Uso: HOOK="https://shuffle.example.com/api/v1/hooks/webhook_XXXX" ./test-webhook.sh
: "${HOOK:?Define HOOK con la URL del webhook}"
# A) IPv4 externa -> bloqueo + Telegram
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: fuerza bruta lenta","rule_id":"100102","timestamp":"2026-11-20T10:00:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"203.0.113.50"}}}'
# B) IPv6 -> bloqueo ip6
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: login tras fallos","rule_id":"100104","timestamp":"2026-11-20T10:01:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"2001:db8::50"}}}'
# C) LAN (excepción) -> solo Telegram
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: fuerza bruta","rule_id":"100101","timestamp":"2026-11-20T10:02:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"192.168.18.10"}}}'
# D) FIM -> Telegram de revisión
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: cambio en archivo critico","rule_id":"100300","timestamp":"2026-11-20T10:03:00-0500","all_fields":{"agent":{"name":"srv-web"},"syscheck":{"path":"/var/www/makaha/config/app.php"}}}'
