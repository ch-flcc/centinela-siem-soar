# Workflow de Shuffle — `SOC makaha`

![Workflow](../docs/img/07-workflow-shuffle.png)

## Nodos

| Nodo | App | Acción |
|---|---|---|
| `Alerta Wazuh` | Webhook (trigger) | Recibe la alerta JSON de la integración de Wazuh |
| `Clasificar alerta` | Shuffle Tools | *Repeat back to me* (`$exec`). Es el **nodo de inicio** y reparte a las 4 ramas |
| `Bloquear IPv4` / `Bloquear IPv6` | HTTP | `POST` a la API de Cloudflare (IP Access Rule, modo `block`) |
| `Telegram bloqueo v4/v6`, `Telegram excepcion`, `Telegram revision` | Telegram | Envía el mensaje al grupo del SOC |

## Ramas

| Rama | Condiciones (todas se cumplen) | Resultado |
|---|---|---|
| **A** | `rule_id` ∈ {100101, 100102, 100104} · IP **no** está en `$exceptions` · IP sin `:` | Bloqueo IPv4 + aviso 🚫 |
| **B** | `rule_id` ∈ {100101, 100102, 100104} · IP contiene `:` | Bloqueo IPv6 (`ip6`) + aviso 🚫 |
| **C** | `rule_id` ∈ {100101, 100102, 100104} · IP **sí** está en `$exceptions` | Solo aviso ⚠️ |
| **D** | `rule_id` ∈ {100203, 100205, 100300} | Solo aviso 🔎 para revisión humana |

Las alertas de la rama D vienen de usuarios autenticados o de cambios en archivos, así que **no se bloquean a ciegas**: las decide el analista.

## Llamada a Cloudflare (nodo HTTP)

```
POST https://api.cloudflare.com/client/v4/zones/<CF_ZONE>/firewall/access_rules/rules
Content-Type: application/json
Authorization: Bearer <CF_TOKEN>

{"mode": "block",
 "configuration": {"target": "ip", "value": "$exec.all_fields.data.srcip"},
 "notes": "Wazuh $exec.rule_id - SOAR Shuffle - $exec.timestamp"}
```

- El token tiene **mínimo privilegio**: solo `Zone → Firewall Services → Edit` sobre una zona.
- En el cuerpo no se usan `true`/`false`/`null`, porque la app HTTP de Shuffle los interpreta con reglas de Python.

## Variable `exceptions`

IP de confianza separadas por coma (red interna y oficina), que nunca se bloquean:

```
127.0.0.1,192.168.18.,<IP_PUBLICA_OFICINA>
```

## Probar sin Wazuh

[`test-webhook.sh`](test-webhook.sh) envía 4 alertas falsas con IP de documentación (RFC 5737 / RFC 3849), una por rama. Las reglas de bloqueo de prueba se borran con [`../scripts/cf-unblock.sh`](../scripts/cf-unblock.sh).
