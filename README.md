<div align="center">

# 🛡️ CENTINELA — SIEM + SOAR con Wazuh, Shuffle y Cloudflare

**Defensa en capas para una plataforma web de gestión interna: Cloudflare frena lo masivo en el borde, Wazuh detecta lo que lo atraviesa y Shuffle lo contiene automáticamente bloqueando la IP y avisando por Telegram.**

![Wazuh](https://img.shields.io/badge/Wazuh-4.14.10-3BB0E0?style=flat-square)
![Shuffle](https://img.shields.io/badge/Shuffle-SOAR-FF6A00?style=flat-square)
![Cloudflare](https://img.shields.io/badge/Cloudflare-Tunnel%20%7C%20WAF%20%7C%20Turnstile-F38020?style=flat-square&logo=cloudflare&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?style=flat-square&logo=docker&logoColor=white)
![Debian](https://img.shields.io/badge/Debian-13-A81D33?style=flat-square&logo=debian&logoColor=white)
![MITRE ATT&CK](https://img.shields.io/badge/MITRE-ATT%26CK-C8102E?style=flat-square)

</div>

---

## 📌 Resumen

| | |
|---|---|
| **Problema** | Una plataforma web de gestión (usuarios internos y clientes) sin visibilidad de lo que ocurre detrás del borde y con contención manual de cada incidente |
| **Solución** | SIEM (Wazuh) + SOAR (Shuffle) sobre el borde de Cloudflare, con reglas propias, FIM, detección de CVE y respuesta automática |
| **Resultado** | Detección y bloqueo automático en **segundos**: la IP queda bloqueada en Cloudflare y el analista recibe el aviso en Telegram para validar y documentar |
| **Alcance** | Diseño, despliegue de los dos servidores, la plataforma web (`makaha`), reglas, workflow, dashboard y pruebas de ataque. Todo montado por mí en mi laboratorio |

---

## 🧱 Arquitectura

```mermaid
flowchart LR
    A["Atacante / usuarios<br/>Internet"] --> CF["Cloudflare<br/>Tunnel · WAF · Rate limiting · Turnstile"]
    CF -->|cloudflared| WEB["srv-web<br/>Apache + PHP + MariaDB<br/>agente Wazuh"]
    WEB -->|logs + FIM cifrado| WZ["srv-soc<br/>Wazuh manager · indexer · dashboard"]
    WZ -->|webhook HTTPS| SH["Shuffle SOAR"]
    SH -->|API: IP Access Rule| CF
    SH -->|alerta| TG["Telegram<br/>analista SOC"]
```

| Capa | Herramienta | Qué resuelve |
|---|---|---|
| **Borde · prevención** | Cloudflare: Tunnel, rate limiting, Turnstile, Bot Fight Mode, WAF | Ataques masivos y bots. Sin puertos abiertos (CGNAT) |
| **Detección** | Wazuh (manager, indexer y dashboard en Docker) + agente | Fuerza bruta lenta, login con credenciales robadas, accesos indebidos, cambios en archivos, CVE |
| **Respuesta** | Shuffle (Docker) + API de Cloudflare + Telegram | Bloqueo persistente de la IP y aviso al analista, con lista de excepciones |

| Servidor | Rol | Recursos |
|---|---|---|
| `srv-soc` · `192.168.18.50` | Wazuh + Shuffle (Docker) + nginx con HTTPS | 4 vCPU · 12 GB · 100 GB |
| `srv-web` · `192.168.18.51` | Apache + PHP 8.4 + MariaDB · agente Wazuh · `cloudflared` | 2 vCPU · 4 GB · 30 GB |

---

## 🔁 Flujo de detección y respuesta

```mermaid
sequenceDiagram
    participant At as Atacante
    participant CF as Cloudflare
    participant Web as srv-web (Apache)
    participant Wz as Wazuh
    participant Sh as Shuffle
    participant Tg as Telegram
    At->>CF: POST /login (lento o credencial robada)
    CF->>Web: pasa el borde (bajo el umbral)
    Web->>Wz: 401 / 302 en access.log
    Wz->>Wz: correlación 100102 / 100104
    Wz->>Sh: alerta (webhook)
    Sh->>Sh: ¿IP en lista de excepciones?
    Sh->>CF: crear IP Access Rule (block)
    Sh->>Tg: aviso al analista
```

**Por qué hacen falta las dos capas:** el plan gratuito de Cloudflare cuenta peticiones por IP en ventanas de 10 s y no ve si el login falló. Un ataque más lento que 5 intentos cada 10 s, o un login exitoso con una contraseña robada, **pasa el borde sin ser visto**. Wazuh lee el `401`/`302` real en los logs, correlaciona en ventanas de minutos y Shuffle aplica un bloqueo persistente en el mismo borde.

---

## 🎯 Detecciones (Wazuh)

Reglas propias en [`wazuh/manager/local_rules.xml`](wazuh/manager/local_rules.xml):

| Regla | Nivel | Detecta | Fuente | MITRE | Respuesta |
|---|:---:|---|---|---|---|
| 100100 | 5 | Login fallido (`401`/`403` en `/login`) | Apache | — | — |
| **100101** | 10 | Fuerza bruta rápida: 8 fallos en 60 s, misma IP | Apache | T1110 | 🚫 Bloqueo |
| **100102** | 10 | Fuerza bruta **lenta**: 5 fallos en 10 min | Apache | T1110 | 🚫 Bloqueo |
| 100103 | 3 | Login exitoso (`302`) | Apache | — | — |
| **100104** | 12 | **Login exitoso tras varios fallos** (credencial robada) | Apache | T1110 · T1078 | 🚫 Bloqueo |
| 100201 | 3 | Inicio de sesión (auditoría de la app) | `app.log` (JSON) | — | — |
| 100202 | 8 | Inicio de sesión fuera de horario (20:00–08:00) | `app.log` | — | — |
| **100203** | 10 | Misma cuenta desde IP distintas en < 1 h | `app.log` | T1078 | 🔎 Revisión |
| 100204 | 7 | Acceso denegado a un recurso ajeno | `app.log` | — | — |
| **100205** | 10 | Posible enumeración: 5 accesos denegados en 10 min | `app.log` | T1083 | 🔎 Revisión |
| 100206 | 6 | Acción administrativa (alta, baja o cambio de rol) | `app.log` | — | — |
| **100300** | 10 | Cambio en archivo crítico de la plataforma (FIM) | syscheck | T1565.001 | 🔎 Revisión |

Además: **FIM en tiempo real** sobre la configuración, el código, Apache y SSH (`.env` sin enviar su contenido), e **inventario de vulnerabilidades (CVE)** del servidor web.

| Agente activo | FIM en el agente | Reglas propias | Inventario de CVE |
|:---:|:---:|:---:|:---:|
| ![](docs/img/03-agente-activo.png) | ![](docs/img/04-fim-syscheck.png) | ![](docs/img/05-local-rules.png) | ![](docs/img/06-cve-inventario.png) |

---

## ⚡ Respuesta automática (Shuffle)

![Workflow de Shuffle](docs/img/07-workflow-shuffle.png)

| Alerta | Reglas | Acción |
|---|---|---|
| Ataque al login, IP externa | 100101 · 100102 · 100104 | Crea una **IP Access Rule** en Cloudflare (IPv4 o IPv6) y avisa por Telegram 🚫 |
| Ataque al login, IP de confianza | ídem | Solo avisa ⚠️ (nunca se bloquea la oficina ni la LAN) |
| Para revisión humana | 100203 · 100205 · 100300 | Solo avisa 🔎 (vienen de usuarios autenticados o del servidor) |

Detalle de nodos, condiciones y pruebas en [`shuffle/`](shuffle/).

---

## 📊 Tablero del SOC

![Dashboard SOC](docs/img/08-dashboard-soc.png)

Ocho paneles sobre `wazuh-alerts-*`: alertas en 24 h, IP atacantes, éxito vs. fallo en el login, alertas por regla, línea de tiempo, top de IP de origen, FIM y técnicas MITRE ATT&CK. Se importa desde [`dashboards/SOC-makaha-dashboard.ndjson`](dashboards/SOC-makaha-dashboard.ndjson) (*Dashboards Management → Saved objects → Import*).

---

## 🧪 Pruebas de ataque

Se lanzan desde una red externa (datos móviles), nunca desde una IP de la lista de excepciones. Script: [`scripts/ataque_makaha.sh`](scripts/ataque_makaha.sh), que obtiene el token CSRF en cada intento como haría un atacante real.

| Prueba | Comando | Resultado esperado |
|---|---|---|
| Fuerza bruta **lenta** | `./ataque_makaha.sh 5 120` | 5 × `401` → regla **100102** → bloqueo en Cloudflare → Telegram |
| **Credencial robada** | 3 fallos + 1 login correcto | 3 × `401` + `302` → regla **100104**. Es lo que el borde solo no ve |
| Fuerza bruta **rápida** | `./ataque_makaha.sh 15 0` | `401` … y Cloudflare corta con `429` en el borde |

---

## 🔐 Seguridad de la propia solución

- **Nada del SOC expuesto a internet:** Wazuh y Shuffle solo escuchan en `127.0.0.1`; nginx con HTTPS (Let's Encrypt, DNS-01) es la única puerta y solo admite la LAN.
- Docker publica puertos saltándose UFW, así que los paneles se publican en loopback (abajo).
- **Mínimo privilegio:** un token de Cloudflare para el firewall (Shuffle) y otro distinto solo para DNS (Certbot).
- **Cifrado en todos los saltos:** borde ↔ origen en *Full (strict)*, agente ↔ manager cifrado, webhook Wazuh → Shuffle por HTTPS en la LAN.
- La plataforma web cumple un **contrato de seguridad**: Argon2id, CSRF, PDO preparado, CSP estricta, cookies `__Host-`, sin bloqueo de cuentas (evita DoS a usuarios legítimos) y log de auditoría en JSON sin secretos.

<details>
<summary><b>Puertos de Docker solo en loopback</b></summary>

![Puertos en loopback](docs/img/09-puertos-loopback.png)

</details>

<details>
<summary><b>Despliegue de Wazuh y Shuffle en Docker</b></summary>

| Wazuh 4.14.10 | Shuffle |
|:---:|:---:|
| ![](docs/img/01-wazuh-docker.png) | ![](docs/img/02-shuffle-docker.png) |

</details>

---

## 📁 Estructura

```
centinela-siem-soar/
├── docs/
│   ├── 01-manual-implementacion.md   # Guía completa paso a paso (Partes 0–6)
│   ├── 02-https-access-captcha.md    # HTTPS interno, Cloudflare Access y CAPTCHA
│   └── img/
├── wazuh/
│   ├── manager/local_rules.xml        # Reglas 100100–100300
│   ├── manager/integration-shuffle.xml
│   └── agent/ossec-agent-snippet.xml  # Logs (Apache + app.log JSON) y FIM
├── shuffle/                           # Workflow, condiciones y prueba del webhook
├── cloudflare/                        # Controles de borde y su límite
├── apache/                            # VirtualHost y mod_remoteip (IP real tras el túnel)
├── nginx/soc.conf                     # Proxy inverso HTTPS de los paneles
├── dashboards/SOC-makaha-dashboard.ndjson
└── scripts/
    ├── ataque_makaha.sh               # Simulación de fuerza bruta
    └── cf-unblock.sh                  # Desbloqueo de una IP en Cloudflare
```

---

## 🚀 Próximos pasos

- [ ] Detección de *password spraying* (muchas cuentas, pocas contraseñas, una IP).
- [ ] Respuesta en el host con *active response* de Wazuh, además del borde.
- [ ] Desbloqueo automático con caducidad y registro del caso (ticket) en el workflow.
- [ ] Reglas Sigma equivalentes para hacer portables las detecciones.

<sub>Laboratorio propio. Los nombres de dominio son de ejemplo (`example.com`) y las IP de las pruebas son de documentación (RFC 5737 / RFC 3849).</sub>
