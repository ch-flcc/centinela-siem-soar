# Guía complementaria — HTTPS con dominio propio, exposición de Wazuh/Shuffle y control "CAPTCHA" en Cloudflare

**Complementa a:** *Manual de implementación — Proyecto CENTINELA* (se ejecuta después de la Parte 5 y antes de la Parte 6).
**Qué resuelve:**
1. Que Wazuh y Shuffle se abran con **HTTPS válido de `example.com`** (candado verde, sin "certificado no seguro").
2. Que un **revisor externo** pueda verlos desde internet durante una demostración, **sin abrir puertos** y sin dejarlos públicos.
3. Que en el diseño de la empresa los paneles queden **solo en la LAN**, pero igual con HTTPS de dominio.
4. Responder con precisión: **¿hay CAPTCHA en Cloudflare contra múltiples intentos?**

---

## PARTE A — Decisión de arquitectura

### A.1 Dos modos con la misma base

| Modo | Para qué | Cómo se llega a Wazuh/Shuffle |
|---|---|---|
| **Empresa (diseño final)** | Lo que se propone a la empresa | Solo desde la LAN: `https://wazuh.example.com` y `https://shuffle.example.com` resuelven a `192.168.18.50` por DNS interno. HTTPS con certificado público de Let's Encrypt. **Nada expuesto a internet.** |
| **Presentación (temporal)** | Mostrarlo a revisores externos desde cualquier red | Lo anterior **más** un Cloudflare Tunnel propio de srv-soc y **Cloudflare Access** delante: antes de ver el login de Wazuh o Shuffle, la persona debe probar su identidad con un código enviado a un correo autorizado. Se apaga al terminar. |

La base (certificado + proxy inverso + puertos cerrados) es la misma en los dos modos; el modo presentación solo **añade** el túnel y Access. Así no se construye nada "solo para la demo".

### A.2 Por qué así y no de otra forma

- **¿Por qué túnel y no abrir puertos?** La conexión está detrás de CGNAT (sin IP pública), igual que la web. Y aunque hubiera IP pública, abrir el SIEM y el SOAR a internet es exponer las "joyas de la corona": quien controla Shuffle puede bloquear IPs en Cloudflare.
- **¿Por qué Cloudflare Access encima del túnel?** Un túnel solo, sin Access, deja los paneles **públicos** (cualquiera llega al login). Access pone una capa de identidad antes de la aplicación: solo los correos que tú autorices reciben el código. En la práctica es un **segundo factor** delante del usuario/contraseña de Wazuh y Shuffle. Es gratis para hasta 50 usuarios.
- **¿Por qué Let's Encrypt y no el certificado de origen de Cloudflare?** El *Origin Certificate* que usa srv-web solo lo confía Cloudflare; un navegador que entra **directo por la LAN** mostraría error. Let's Encrypt sí es de confianza pública, y con el desafío **DNS-01** se emite sin que el servidor sea accesible desde internet (Certbot crea un registro TXT temporal en Cloudflare por API). Es la forma correcta de tener HTTPS legítimo en un servicio interno.
- **¿Por qué nombres de un solo nivel (`wazuh.example.com`, no `wazuh.soc.example.com`)?** El certificado gratuito del borde de Cloudflare cubre `example.com` y `*.example.com`, no subdominios de segundo nivel. Con un solo nivel, el acceso por túnel también tiene candado sin pagar nada.
- **¿Por qué un túnel aparte en srv-soc y no reutilizar `makaha-tunnel`?** Segmentación: si srv-web fuera comprometido, su túnel no tiene ruta a los paneles del SOC. Además, el túnel del SOC se apaga tras la demostración sin tocar la web.

### A.3 Nombres y flujo

| Nombre | Servicio | Desde la LAN | Desde internet (solo modo presentación) |
|---|---|---|---|
| `wazuh.example.com` | Wazuh dashboard | DNS interno → `192.168.18.50:443` (nginx) | Cloudflare → Access (OTP) → `soc-tunnel` → nginx |
| `shuffle.example.com` | Shuffle | DNS interno → `192.168.18.50:443` (nginx) | Cloudflare → Access (OTP) → `soc-tunnel` → nginx |

```
            LAN (empresa)                                   Internet (solo demo)
 PC analista ──HTTPS (Let's Encrypt)──┐          Revisor ─► Cloudflare ─► Access (correo + OTP)
                                      ▼                                          │ soc-tunnel
                              srv-soc: nginx :443  ◄─────────────────────────────┘ (saliente)
                                ├─► 127.0.0.1:5601  Wazuh dashboard
                                └─► 127.0.0.1:3001  Shuffle
 Wazuh manager ──HTTPS──► shuffle.example.com (por LAN, nunca por internet)
```

---

## PARTE B — Implementación (srv-soc)

### B.1 Token de Cloudflare para DNS (mínimo privilegio)

Es **otro** token, distinto del de Shuffle (que solo puede tocar el firewall):
**My Profile → API Tokens → Create Token → plantilla *Edit zone DNS*** → Zone Resources: *Specific zone* → `example.com`. Copia el token.

### B.2 Certificado de Let's Encrypt (DNS-01)

```bash
sudo apt install -y nginx certbot python3-certbot-dns-cloudflare
sudo install -d -m 700 /root/.secrets
echo "dns_cloudflare_api_token = PEGA_AQUI_EL_TOKEN_DNS" | sudo tee /root/.secrets/cloudflare.ini >/dev/null
sudo chmod 600 /root/.secrets/cloudflare.ini

sudo certbot certonly --dns-cloudflare \
  --dns-cloudflare-credentials /root/.secrets/cloudflare.ini \
  --dns-cloudflare-propagation-seconds 30 \
  --cert-name soc-example \
  -d wazuh.example.com -d shuffle.example.com \
  -m TU_CORREO@dominio.com --agree-tos -n

sudo certbot certificates      # debe listar soc-example con los 2 nombres y la fecha de vencimiento
```

Renovación automática (Certbot instala su temporizador) y recarga de nginx al renovar:

```bash
printf '#!/bin/sh\nsystemctl reload nginx\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
sudo chmod 755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
sudo certbot renew --dry-run
```

> Nota: los certificados públicos quedan registrados en los logs de *Certificate Transparency*, así que los nombres `wazuh.example.com` y `shuffle.example.com` son visibles. Se publica el **nombre**, no la IP ni el acceso: en modo empresa no resuelven a nada público.

📸 **Evidencia:** salida de `certbot certificates`.

### B.3 Cerrar los puertos de Docker (solo loopback)

**Punto clave:** Docker publica sus puertos saltándose UFW. Por eso no basta con el firewall: hay que publicar los paneles solo en `127.0.0.1` y dejar que nginx sea la única puerta (443).

**Wazuh** — `/opt/wazuh-docker/single-node/docker-compose.yml`:

```yaml
  wazuh.manager:
    ports:
      - "1514:1514"                 # agentes (se queda)
      - "1515:1515"                 # registro de agentes (se queda)
      - "514:514/udp"
      - "127.0.0.1:55000:55000"     # API: antes "55000:55000"
    extra_hosts:
      - "shuffle.example.com:192.168.18.50"   # el manager llega a Shuffle por la LAN (B.6)

  wazuh.indexer:
    ports:
      - "127.0.0.1:9200:9200"       # antes "9200:9200"

  wazuh.dashboard:
    ports:
      - "127.0.0.1:5601:5601"       # antes "443:5601" — libera el 443 para nginx
```

El dashboard se comunica con el indexador y la API por la red interna de Docker, así que no necesita esos puertos en el host.

**Shuffle** — `/opt/Shuffle/docker-compose.yml`:

```yaml
  frontend:
    ports:
      - "127.0.0.1:${FRONTEND_PORT}:80"        # antes "${FRONTEND_PORT}:80"
      # elimina la línea "${FRONTEND_PORT_HTTPS}:443"
  backend:
    ports:
      - "127.0.0.1:${BACKEND_PORT}:5001"       # antes "${BACKEND_PORT}:5001"
```

Aplica (aún no actives nginx en 443; primero libera el puerto):

```bash
cd /opt/wazuh-docker/single-node && docker compose up -d --force-recreate
cd /opt/Shuffle && docker compose up -d
sudo ss -tlnp | grep -E ':(443|5601|9200|55000|3001|5001|1514|1515)\b'
```

Debe verse `127.0.0.1` en 5601, 9200, 55000, 3001 y 5001; `0.0.0.0` solo en 1514 y 1515 (agentes).

> Desde este momento `https://192.168.18.50` y `http://192.168.18.50:3001` dejan de funcionar **a propósito**. Termina B.4–B.6 seguido para no perder alertas hacia Shuffle.

### B.4 nginx como proxy inverso con HTTPS

```bash
sudo rm -f /etc/nginx/sites-enabled/default
sudo sed -i 's/# server_tokens off;/server_tokens off;/' /etc/nginx/nginx.conf
```

`/etc/nginx/sites-available/soc.conf`:

```nginx
# Cualquier nombre que no sea de los paneles: se rechaza
server {
    listen 80 default_server;
    return 444;
}
server {
    listen 443 ssl default_server;
    ssl_reject_handshake on;
}

# HTTP -> HTTPS
server {
    listen 80;
    server_name wazuh.example.com shuffle.example.com;
    return 301 https://$host$request_uri;
}

# Parámetros TLS comunes
ssl_certificate     /etc/letsencrypt/live/soc-example/fullchain.pem;
ssl_certificate_key /etc/letsencrypt/live/soc-example/privkey.pem;
ssl_protocols TLSv1.2 TLSv1.3;
ssl_session_cache shared:SSL:10m;

# Wazuh dashboard
server {
    listen 443 ssl;
    http2 on;
    server_name wazuh.example.com;

    # Solo LAN, el propio host (túnel) y las redes de Docker
    allow 127.0.0.1;
    allow 192.168.18.0/24;
    allow 172.16.0.0/12;
    deny  all;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;

    location / {
        proxy_pass https://127.0.0.1:5601;
        proxy_ssl_verify off;                 # salto interno en loopback hacia el cert autofirmado del dashboard
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300;
    }
}

# Shuffle
server {
    listen 443 ssl;
    http2 on;
    server_name shuffle.example.com;

    allow 127.0.0.1;
    allow 192.168.18.0/24;
    allow 172.16.0.0/12;      # el contenedor de Wazuh llega desde la red de Docker (webhook)
    deny  all;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;
    client_max_body_size 100m;

    location / {
        proxy_pass http://127.0.0.1:3001;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300;
    }
}
```

```bash
sudo ln -s /etc/nginx/sites-available/soc.conf /etc/nginx/sites-enabled/soc.conf
sudo nginx -t && sudo systemctl enable --now nginx && sudo systemctl reload nginx
```

Firewall de srv-soc (para lo que **no** es Docker):

```bash
sudo ufw default deny incoming && sudo ufw default allow outgoing
sudo ufw allow from 192.168.18.0/24 to any port 22 proto tcp
sudo ufw allow from 192.168.18.0/24 to any port 443 proto tcp
sudo ufw allow from 192.168.18.0/24 to any port 80 proto tcp
sudo ufw enable
```

📸 **Evidencia:** `soc.conf` y `ss -tlnp` con los puertos en 127.0.0.1.

### B.5 DNS interno (los nombres apuntan a la LAN)

En la empresa esto es un registro en el DNS interno. En tu laboratorio, cualquiera de estas opciones:

- **Router** (si permite DNS local / *static DNS*): `wazuh.example.com` y `shuffle.example.com` → `192.168.18.50`.
- **Archivo hosts** de cada PC del analista:
  - Linux/macOS: `/etc/hosts`
  - Windows (Bloc de notas como administrador): `C:\Windows\System32\drivers\etc\hosts`

```
192.168.18.50  wazuh.example.com shuffle.example.com
```

No crees registros A con la IP privada en el DNS público de Cloudflare: filtra la red interna y muchos routers los descartan (protección contra *DNS rebinding*).

**Comprobación:** desde una PC de la LAN, `https://wazuh.example.com` y `https://shuffle.example.com` abren con candado; en los detalles del certificado figura **Let's Encrypt** y el nombre correcto.

📸 **Evidencia:** el candado y el detalle del certificado en ambos paneles.

### B.6 La integración Wazuh → Shuffle también por HTTPS

En `config/wazuh_cluster/wazuh_manager.conf` cambia solo el `hook_url` (el ID del webhook es el mismo):

```xml
  <integration>
    <name>shuffle</name>
    <hook_url>https://shuffle.example.com/api/v1/hooks/webhook_XXXXXXXX</hook_url>
    <rule_id>100101,100102,100104,100203,100205,100300</rule_id>
    <alert_format>json</alert_format>
  </integration>
```

Gracias al `extra_hosts` de B.3, el manager resuelve `shuffle.example.com` a la LAN y **nunca** sale a internet (si saliera, Cloudflare Access lo frenaría).

```bash
cd /opt/wazuh-docker/single-node
docker compose up -d --force-recreate wazuh.manager
sleep 90
docker compose exec wazuh.manager grep -i "integrat" /var/ossec/logs/ossec.log | tail -n 3
```

Repite las 4 pruebas de la Parte 5.7 del manual desde una PC de la LAN, con:

```bash
HOOK="https://shuffle.example.com/api/v1/hooks/webhook_XXXXXXXX"
```

Cada una debe seguir su rama, igual que antes.

### B.7 Contraseñas por defecto (obligatorio antes de exponer)

- **Wazuh:** el usuario `admin` / `SecretPassword` del `docker-compose.yml` **no puede** quedar en uso. Sigue el procedimiento oficial para Docker, *Changing the default password of Wazuh users* (documentación 4.14). En resumen: detener los servicios, generar el hash de la nueva contraseña y reemplazarlo en el archivo `config/wazuh_indexer/internal_users.yml`; después cambiar todas las apariciones de la contraseña anterior en `docker-compose.yml`, y levantar de nuevo el stack y volver a aplicar la configuración con la herramienta `securityadmin.sh`. Dos cuidados: si la contraseña tiene el carácter `$`, en el `docker-compose.yml` hay que escribirlo doble, y solo se cambia la contraseña de un usuario a la vez.
- **Shuffle:** contraseña fuerte para el administrador (Settings → cambiar contraseña).

---

## PARTE C — Modo presentación: túnel + Cloudflare Access

**Orden importante:** primero se crea la aplicación de Access (C.1) y **después** se publica el túnel (C.2). Si lo haces al revés, durante unos minutos los paneles quedan públicos.

### C.1 Aplicación de Access (correo + código)

1. **Zero Trust → Settings → Authentication → Login methods:** verifica que **One-time PIN** esté agregado.
2. **Zero Trust → Access controls → Applications → Create new application → Self-hosted and private → Add public hostname** (en el panel antiguo: *Access → Applications → Add an application → Self-hosted*).
   - Nombre: `SOC Bot (Wazuh + Shuffle)`
   - Public hostnames: `wazuh.example.com` y `shuffle.example.com`
   - Session duration: **8 h**, igual que la sesión absoluta de makaha
3. Política:

| Campo | Valor |
|---|---|
| Policy name | `Analistas SOC` |
| Action | **Allow** |
| Include → Emails | tu correo (y, el día de la demo, el de los revisores si van a entrar ellos) |
| Require (opcional) | Country → Peru |

Con One-time PIN, quien no está en la lista **ni siquiera recibe el código**. Además, Access registra cada ingreso (**Zero Trust → Logs → Access**), que sirve de evidencia de trazabilidad.

### C.2 Túnel `soc-tunnel` en srv-soc

1. **Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared**, nombre `soc-tunnel`.
2. Elige **Debian** y ejecuta en **srv-soc** los comandos del panel (terminan en `sudo cloudflared service install <TOKEN>`).
3. **Public hostnames** (dos entradas):

| Subdomain | Domain | Service | Additional settings → TLS |
|---|---|---|---|
| `wazuh` | `example.com` | `HTTPS` → `localhost:443` | Origin Server Name = `wazuh.example.com` |
| `shuffle` | `example.com` | `HTTPS` → `localhost:443` | Origin Server Name = `shuffle.example.com` |

**No actives "No TLS Verify":** Cloudflare valida el certificado de Let's Encrypt del origen; el cifrado es de extremo a extremo y verificado.

### C.3 Comprobación del modo presentación

Desde el celular con **datos móviles** (o sin la línea del archivo hosts en tu laptop):

1. `https://wazuh.example.com` → pantalla de Cloudflare Access → ingresas tu correo → llega el código → entras → login de Wazuh.
2. Igual con `https://shuffle.example.com`.
3. Con un correo **no** autorizado: no llega código y no se ve el panel.

> Si tu laptop tiene la línea del archivo hosts, irá directo por la LAN y no pasará por Access. Para probar el camino de internet, coméntala o usa el celular.

📸 **Evidencia:** pantalla de Access, el panel abierto desde datos móviles y el registro en *Logs → Access*.

### C.4 Volver al modo empresa (después de la demostración)

```bash
sudo systemctl disable --now cloudflared      # en srv-soc (no en srv-web)
```

Y en Zero Trust, elimina los *public hostnames* de `soc-tunnel` (o el túnel completo). Los paneles siguen funcionando con HTTPS en la LAN.

---

## PARTE D — Mapa de cifrado de toda la solución

Con esta guía aplicada, **todas** las comunicaciones de la solución van cifradas:

| Flujo | Protección |
|---|---|
| Usuario → Cloudflare (makaha) | HTTPS, TLS ≥ 1.2, *Always Use HTTPS* |
| Cloudflare → srv-web | Túnel saliente cifrado + HTTPS a Apache con *Origin Certificate*, modo **Full (strict)** |
| Analista → Wazuh / Shuffle (LAN) | HTTPS con certificado de Let's Encrypt para `example.com` (nginx) |
| Revisor externo → Wazuh / Shuffle (solo demo) | HTTPS + Cloudflare Access (identidad por correo/OTP) + túnel |
| Agente srv-web → manager | Protocolo de Wazuh cifrado (AES, clave por agente); registro por TLS (1515) |
| Manager ↔ indexer ↔ dashboard | TLS con certificados internos (`generate-indexer-certs`) |
| Wazuh → Shuffle (webhook) | HTTPS por la LAN |
| Shuffle → API de Cloudflare / Telegram | HTTPS |
| Administración | SSH (sin root, `MaxAuthTries 4`, solo LAN) |

Resumen: *"Ninguna plataforma de control está publicada en internet. Los paneles del SOC solo se alcanzan desde la red de la empresa, por HTTPS con certificado del dominio. Para una demostración se pueden publicar de forma temporal, tras un control de identidad de Cloudflare Access, sin abrir ningún puerto."*

---

## PARTE E — ¿Hay CAPTCHA contra múltiples intentos? (preguntas frecuentes)

### E.1 Estado actual (lo que ya está configurado en la Parte 3 del manual)

| Control | Estado | Qué hace |
|---|---|---|
| **Turnstile** (el CAPTCHA de Cloudflare) | **Configurado.** Activo en producción; solo se apaga durante las pruebas de la Parte 6 y se reactiva en 6.6 | Cada POST a `/login` debe traer un token de Turnstile válido, verificado en el servidor (`siteverify`). Sin token o con token inválido → **403** y evento `login_blocked_turnstile`. Si la API no responde, falla cerrado. |
| **Rate limiting** | Activo | 5 POST a `/login` en 10 s por IP → **Block** (429) durante 10 s |
| **Bot Fight Mode** | On | Desafía o frena bots conocidos |
| **Free Managed Ruleset** | Enabled | Firmas de ataques web comunes |
| **Wazuh + Shuffle** | Activo | Cuenta los fallos en ventanas largas (60 s y 10 min) y bloquea la IP en Cloudflare de forma persistente |

**Respuesta corta:** *"Sí. Uso Turnstile, que es el CAPTCHA de Cloudflare, pero no solo después de varios intentos: lo exijo en **todos** los intentos de login. Es más estricto, y Turnstile casi no molesta a una persona porque suele resolverse solo. El conteo de intentos fallidos no lo hace el CAPTCHA: lo hace el borde en el corto plazo y Wazuh en el largo plazo."*

### E.2 Por qué no "CAPTCHA tras N intentos fallidos" en el propio Cloudflare

En el plan gratuito, la regla de rate limiting tiene estas limitaciones según la documentación de Cloudflare: una sola regla, que cuenta solo por IP, con periodo de 10 s y bloqueo de 10 s, sin expresión de conteo personalizada; además, el código de respuesta no está disponible en el plan Free. Es decir, Cloudflare Free **no puede saber si un intento falló** (401) ni contar fallos en ventanas largas. El patrón "mostrar desafío después de X logins fallidos" usa una expresión de conteo con `http.response.code in {401 403}`, y esos ejemplos requieren plan Business o superior.

Ese es exactamente el hueco que cubre tu solución: **Wazuh sí ve el 401** en el `access.log` y cuenta los fallos por IP (regla 100100 → 100101 / 100102), y Shuffle aplica el bloqueo persistente. Es un buen argumento para una auditoría o entrevista: lo que el borde gratuito no puede hacer lo hace la capa de detección.

Dato útil: con Turnstile activo, un script recibe **403** en cada intento, y la regla 100100 cuenta `401` **y** `403`. Así, un bot que insiste sin pasar Turnstile también termina bloqueado en Cloudflare por Wazuh + Shuffle.

### E.3 Verifica que Turnstile esté activo ahora

```bash
grep TURNSTILE_ENABLED /var/www/makaha/.env       # debe decir true
```

Y la prueba de la Parte 3.4 del manual (POST sin token → `403`). En una demostración puedes mostrar: el widget en el login, el `curl` sin token devolviendo 403 y el evento `login_blocked_turnstile` en `app.log` y en Wazuh.

### E.4 Refuerzo opcional (gratuito): desafío previo para tráfico de fuera del país

Si te piden "algo más" en el borde, puedes agregar una **regla personalizada** del WAF (el plan Free las incluye). No reemplaza nada, solo añade un desafío antes de mostrar el formulario a quien llega desde fuera de Perú:

**Security → Security rules → Create rule → Custom rules** (antiguo: *Security → WAF → Custom rules*):

| Campo | Valor |
|---|---|
| Rule name | `Desafio previo al login fuera de Peru` |
| Expresión | `(http.host eq "makaha.example.com" and http.request.uri.path eq "/login" and http.request.method eq "GET" and ip.src.country ne "PE")` |
| Action | **Managed Challenge** |

- Se aplica al **GET** (cargar la página), no al POST: los desafíos están pensados para la navegación, y el POST ya está protegido por Turnstile.
- Si la empresa tiene clientes en otros países, agrega sus códigos (por ejemplo `ip.src.country not in {"PE" "CL"}`) o no actives esta regla. Para ellos es un desafío, no un bloqueo.
- No afecta a tus pruebas desde datos móviles en Perú.

📸 **Evidencia:** la regla creada y su disparo en **Security → Analytics → Events**.

---

## Verificación final de esta guía

- [ ] `certbot certificates` muestra `soc-example` y `certbot renew --dry-run` termina sin errores.
- [ ] `ss -tlnp`: 5601, 9200, 55000, 3001 y 5001 solo en `127.0.0.1`.
- [ ] Desde la LAN, `https://wazuh.example.com` y `https://shuffle.example.com` con candado de Let's Encrypt.
- [ ] La integración usa `https://shuffle.example.com/...` y las 4 pruebas de la Parte 5.7 siguen su rama.
- [ ] La contraseña por defecto de Wazuh está cambiada.
- [ ] (Demo) Desde datos móviles aparece Access y solo un correo autorizado recibe el código.
- [ ] `TURNSTILE_ENABLED=true` y POST sin token = 403.
- [ ] (Después de la demo) `cloudflared` deshabilitado en srv-soc.
