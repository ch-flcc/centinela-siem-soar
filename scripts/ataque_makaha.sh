#!/usr/bin/env bash
# Uso: ./ataque_makaha.sh <n_intentos> <pausa_seg> [email] [password]
URL="https://makaha.example.com/login"
N="${1:-8}"; PAUSA="${2:-1}"; EMAIL="${3:-atacante@test.com}"; PASS="${4:-ClaveMala123}"
JAR=$(mktemp)
for i in $(seq 1 "$N"); do
  TOKEN=$(curl -s -c "$JAR" "$URL" | grep -oP 'name="_csrf" value="\K[^"]+')
  CODE=$(curl -s -o /dev/null -w "%{http_code}" -b "$JAR" -c "$JAR" -X POST "$URL" \
         --data-urlencode "_csrf=$TOKEN" --data-urlencode "email=$EMAIL" --data-urlencode "password=$PASS")
  echo "$(date '+%H:%M:%S')  intento $i -> HTTP $CODE"; sleep "$PAUSA"
done; rm -f "$JAR"
