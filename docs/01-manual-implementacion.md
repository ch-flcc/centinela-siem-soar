# Manual de implementación — Proyecto CENTINELA (SIEM + SOAR para makaha.com)

**Qué es este documento.** Es la guía completa para construir, desde cero, la solución de seguridad: dos servidores Debian, la plataforma web makaha, y las tres capas de protección (Cloudflare en el borde, Wazuh para detección y Shuffle para respuesta). Está ordenado en el orden real en que se ejecuta, y **toda la configuración ya incluye las correcciones** encontradas durante la implementación: no hay "notas de ajuste", lo que está escrito es lo que funciona.

**Cómo leerlo.** Las partes van en orden; cada una termina con una verificación. No saltes partes: cada capa depende de la anterior. El símbolo 📸 marca las capturas que sirven de evidencia de cada paso.

**Entorno real sobre el que está escrito todo el manual:**

| Dato | Valor |
|---|---|
| Servidor del SIEM/SOAR | **srv-soc** · Debian 13 · `192.168.18.50` · 4 vCPU · 12 GB RAM · 100 GB · Docker |
| Servidor web | **srv-web** · Debian 13 · `192.168.18.51` · 2 vCPU · 4 GB RAM · 30 GB |
| Red | `192.168.18.0/24` · máscara `255.255.255.0` · gateway `192.168.18.1` |
| Dominio | `example.com` (DNS gestionado en Cloudflare, plan gratuito) |
| Web | `https://makaha.example.com` |
| Publicación | **Cloudflare Tunnel** (`cloudflared`), sin puertos abiertos a internet |
| Wazuh | **4.14.10** (manager en Docker en srv-soc; agente en srv-web) |
| SOAR | **Shuffle** (Docker en srv-soc) |
| Zona horaria | `America/Lima` (UTC−05), en los servidores y en los contenedores |

---

## PARTE 0 — La lógica de la solución

El problema no es "el login no bloquea la fuerza bruta". Cloudflare, en el borde, ya puede frenar los ataques masivos. El problema real es que **detrás del borde no hay visibilidad ni respuesta**: nadie ve lo que pasa en el servidor y en la aplicación, y la contención es manual (118 min por incidente).

La solución es **defensa en capas**:

| Capa | Herramienta | Qué resuelve |
|---|---|---|
| **Borde (prevención)** | Cloudflare nativo: rate limiting, Turnstile, Bot Fight Mode, WAF | Ataques masivos y bots |
| **Detección** | Wazuh (SIEM): logs centralizados, accesos anómalos, FIM, CVE, trazabilidad | Lo que pasa el borde: fuerza bruta lenta, login con credenciales robadas, cambios en archivos, vulnerabilidades |
| **Respuesta** | Shuffle (SOAR): clasifica, bloquea en Cloudflare y avisa por Telegram | Contención automática y persistente, con criterio |

El argumento técnico que sostiene el proyecto: el plan gratuito de Cloudflare da **una** regla de rate limiting con ventana y bloqueo de 10 s. Un ataque más lento que 5 intentos cada 10 s, o un login exitoso con una contraseña robada, **pasan el borde sin ser detectados**. Wazuh los detecta con ventanas de varios minutos y Shuffle aplica un bloqueo persistente. Las dos capas se complementan, no se duplican.

**Flujo completo:**

```
Usuario ─► Cloudflare (borde) ─► Cloudflare Tunnel ─► srv-web (Apache + makaha)
                                                           │ logs (Apache + app.log)
                                                           ▼
                                                      srv-soc: agente ─► Wazuh (detección)
                                                                              │ alerta nivel ≥10
                                                                              ▼
                                                                         Shuffle (respuesta)
                                                                          ├─► Cloudflare: bloquea la IP
                                                                          └─► Telegram: avisa al analista
```

**Orden de construcción (las partes de este manual):**
1. Los dos servidores y sus servicios base (Wazuh, Shuffle, Apache).
2. La plataforma web makaha (contrato de seguridad que todo lo demás necesita).
3. El borde: controles de Cloudflare.
4. La detección: reglas de Wazuh.
5. La respuesta: workflow de Shuffle.
6. El tablero del SOC y las pruebas de ataque.

---

# PARTE 1 — Servidores base (srv-soc y srv-web)

## 1.1 Preparación de las dos máquinas

- Crea dos VM con **Debian 13** (sin entorno gráfico; en la selección de programas marca solo *servidor SSH* y *utilidades estándar*).
- La red de cada VM debe estar en **modo puente (bridged)**, no NAT, para que queden en `192.168.18.0/24`.
- Verifica que `.50` y `.51` estén **fuera del rango DHCP** del router.

### IP fija (en ambos; en srv-web usa `.51`)

Averigua el nombre de la interfaz con `ip -br a` (ej. `enp0s3`). Edita `/etc/network/interfaces`:

```
auto lo
iface lo inet loopback

allow-hotplug enp0s3
iface enp0s3 inet static
    address 192.168.18.50/24
    gateway 192.168.18.1
    dns-nameservers 1.1.1.1 8.8.8.8
```

```bash
sudo systemctl restart networking
ip -br a && ping -c2 192.168.18.1 && ping -c2 deb.debian.org
```

### Nombre, hora y hosts (en ambos)

La hora correcta y **la misma zona horaria** son críticas: las reglas de Wazuh que dependen del horario y la correlación de eventos se basan en ella. Todo el proyecto usa `America/Lima`.

```bash
sudo hostnamectl set-hostname srv-soc        # en el otro: srv-web
sudo timedatectl set-timezone America/Lima
sudo apt update && sudo apt install -y systemd-timesyncd
sudo timedatectl set-ntp true && timedatectl
```

Agrega en `/etc/hosts` de **ambos**:

```
192.168.18.50  srv-soc
192.168.18.51  srv-web
```

Paquetes base y actualización (en ambos):

```bash
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y curl wget gnupg ca-certificates git vim htop ufw net-tools jq
```

---

## 1.2 srv-soc: Docker

```bash
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo $VERSION_CODENAME) stable" | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker $USER      # cierra sesión y vuelve a entrar
docker version && docker compose version
```

Ajuste del kernel que necesitan OpenSearch (Wazuh y Shuffle):

```bash
printf "vm.max_map_count=262144\nvm.swappiness=1\n" | sudo tee /etc/sysctl.d/99-opensearch.conf
sudo sysctl --system
```

---

## 1.3 srv-soc: Wazuh 4.14.10 en Docker

```bash
cd /opt
sudo git clone https://github.com/wazuh/wazuh-docker.git -b v4.14.10
sudo chown -R $USER:$USER wazuh-docker
cd wazuh-docker/single-node
```

**Antes de levantar, fija la zona horaria de los contenedores a Lima.** Esto elimina toda ambigüedad en la regla de horario de la Parte 4: el manager trabajará en hora de Perú. Edita `docker-compose.yml` y añade, en el bloque `environment:` de `wazuh.manager` y de `wazuh.dashboard`:

```yaml
      - TZ=America/Lima
```

Genera los certificados internos y levanta:

```bash
docker compose -f generate-indexer-certs.yml run --rm generator
docker compose up -d
docker compose ps
```

Los tres contenedores (`wazuh.manager`, `wazuh.indexer`, `wazuh.dashboard`) deben quedar en **Up**.

📸 **Evidencia:** `docker compose ps` con los tres servicios Up.

**Comprobación:** abre `https://192.168.18.50` (acepta el certificado autofirmado de la red interna), usuario `admin`, contraseña `SecretPassword` (está en `docker-compose.yml`; cámbiala para producción).

---

## 1.4 srv-soc: Shuffle en Docker

Shuffle también publica OpenSearch en el **puerto 9200**, que ya ocupa el indexador de Wazuh. Hay que cambiarlo o Shuffle no arranca.

```bash
cd /opt
sudo git clone https://github.com/Shuffle/Shuffle
sudo chown -R $USER:$USER Shuffle
cd Shuffle
mkdir -p shuffle-database shuffle-apps shuffle-files
sudo chown -R 1000:1000 shuffle-database
```

En `docker-compose.yml`, servicio `opensearch`, corrige el puerto y baja la memoria para la VM:

```yaml
    environment:
      - "OPENSEARCH_JAVA_OPTS=-Xms1024m -Xmx1024m"   # antes 3072m
    ports:
      - "127.0.0.1:9201:9200"                        # antes 9200:9200 (conflicto con Wazuh)
```

En `.env`:

```
TZ=America/Lima
SHUFFLE_OPENSEARCH_PASSWORD="<CLAVE_OPENSEARCH>"
OPENSEARCH_INITIAL_ADMIN_PASSWORD="<CLAVE_OPENSEARCH>"
```

(Las dos claves iguales.) Levanta:

```bash
docker compose up -d
docker compose ps
```

**Comprobación:** abre `http://192.168.18.50:3001`, crea la cuenta de administrador (el primer registro queda como admin). Guarda esta URL: desde aquí se construye el workflow en la Parte 5.

> srv-soc **no abre ningún puerto a internet**: el panel de Wazuh y Shuffle se usan solo desde la LAN.

---

## 1.5 srv-web: pila LAMP

```bash
sudo apt install -y apache2 mariadb-server \
  php libapache2-mod-php php-mysql php-mbstring php-xml php-curl php-zip
sudo a2enmod ssl headers rewrite remoteip
sudo systemctl enable --now apache2 mariadb
```

Asegura MariaDB y crea la base de datos de makaha:

```bash
sudo mariadb-secure-installation
sudo mariadb -e "CREATE DATABASE makaha CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'makaha_app'@'localhost' IDENTIFIED BY '<CLAVE_APP>';
GRANT SELECT,INSERT,UPDATE,DELETE ON makaha.* TO 'makaha_app'@'localhost'; FLUSH PRIVILEGES;"
```

El usuario de la aplicación tiene solo los permisos mínimos (sin DROP ni ALTER).

### Estructura de carpetas y rutas de logs

```bash
sudo mkdir -p /var/www/makaha/{public,config,src,storage/logs,storage/uploads,database}
echo '<?php http_response_code(200); echo "makaha OK";' | sudo tee /var/www/makaha/public/index.php
sudo touch /var/www/makaha/.env /var/www/makaha/storage/logs/app.log
sudo chown -R www-data:www-data /var/www/makaha
sudo chmod 640 /var/www/makaha/.env
sudo chmod -R 750 /var/www/makaha/storage
```

`storage/` y `.env` están **fuera** de `public/`: no se pueden descargar desde la web.

---

## 1.6 srv-web: publicación con Cloudflare Tunnel

La conexión está detrás de **CGNAT** (sin IP pública), así que la web se publica con un túnel saliente: srv-web abre la conexión hacia Cloudflare y no se abre ningún puerto en el router.

### Certificado de origen

En el panel de Cloudflare: **SSL/TLS → Origin Server → Create Certificate** (clave RSA 2048, hostnames `example.com` y `*.example.com`, 15 años). Guarda:

```bash
sudo mkdir -p /etc/ssl/cloudflare
sudo nano /etc/ssl/cloudflare/makaha.pem      # certificado
sudo nano /etc/ssl/cloudflare/makaha.key      # clave privada
sudo chmod 600 /etc/ssl/cloudflare/makaha.key
```

En **SSL/TLS → Overview**, modo **Full (strict)**.

### VirtualHost

`/etc/apache2/sites-available/makaha.conf`:

```apache
<VirtualHost *:80>
    ServerName makaha.example.com
    Redirect permanent / https://makaha.example.com/
</VirtualHost>

<VirtualHost *:443>
    ServerName makaha.example.com
    DocumentRoot /var/www/makaha/public

    SSLEngine on
    SSLCertificateFile    /etc/ssl/cloudflare/makaha.pem
    SSLCertificateKeyFile /etc/ssl/cloudflare/makaha.key

    <Directory /var/www/makaha/public>
        AllowOverride All
        Require all granted
        Options -Indexes
    </Directory>

    ErrorLog  ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined

    Header always set X-Content-Type-Options "nosniff"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"
</VirtualHost>
```

```bash
sudo a2dissite 000-default && sudo a2ensite makaha
sudo sed -i 's/^ServerTokens .*/ServerTokens Prod/; s/^ServerSignature .*/ServerSignature Off/' /etc/apache2/conf-available/security.conf
sudo apache2ctl configtest && sudo systemctl reload apache2
```

### mod_remoteip para registrar la IP real

Con el túnel, las peticiones llegan desde el propio servidor, así que la IP real viene en la cabecera `CF-Connecting-IP` y el proxy de confianza es local:

```bash
printf "RemoteIPHeader CF-Connecting-IP\nRemoteIPInternalProxy 127.0.0.1 ::1\n" | sudo tee /etc/apache2/conf-available/remoteip.conf
sudo a2enconf remoteip
```

En `/etc/apache2/apache2.conf`, cambia `%h` por `%a` en el LogFormat `combined`:

```apache
LogFormat "%a %l %u %t \"%r\" %>s %O \"%{Referer}i\" \"%{User-Agent}i\"" combined
```

```bash
sudo apache2ctl configtest && sudo systemctl reload apache2
```

### El túnel

1. Cloudflare → **Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared**, nombre `makaha-tunnel`.
2. Elige **Debian** y ejecuta en srv-web los comandos que muestra el panel (terminan en `sudo cloudflared service install <TOKEN>`).
3. En **Public hostname**: subdomain `makaha`, domain `example.com`, service `HTTPS → localhost:443`. En *Additional settings → TLS*, pon **Origin Server Name** = `makaha.example.com`. El registro DNS se crea solo.

### Firewall (solo LAN)

```bash
sudo ufw default deny incoming && sudo ufw default allow outgoing
sudo ufw allow from 192.168.18.0/24 to any port 22 proto tcp
sudo ufw allow from 192.168.18.0/24 to any port 443 proto tcp
sudo ufw enable
```

Endurece SSH en **ambos** servidores:

```bash
sudo sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/; s/^#\?MaxAuthTries.*/MaxAuthTries 4/' /etc/ssh/sshd_config
sudo sshd -t && sudo systemctl reload ssh
```

**Comprobación:** desde datos móviles (fuera de tu red), `https://makaha.example.com` debe mostrar "makaha OK" con candado, y la última línea de `/var/log/apache2/access.log` debe empezar con la IP pública del celular, no con una de Cloudflare.

📸 **Evidencia:** `access.log` con la IP real.

---

## 1.7 srv-web: agente de Wazuh 4.14.10

La versión del agente debe ser **igual** a la del manager:

```bash
curl -s https://packages.wazuh.com/key/GPG-KEY-WAZUH | sudo gpg --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import
sudo chmod 644 /usr/share/keyrings/wazuh.gpg
echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" | sudo tee /etc/apt/sources.list.d/wazuh.list
sudo apt update
sudo WAZUH_MANAGER="192.168.18.50" WAZUH_AGENT_NAME="srv-web" apt install -y wazuh-agent=4.14.10-1
sudo apt-mark hold wazuh-agent
sudo systemctl daemon-reload && sudo systemctl enable --now wazuh-agent
```

**Comprobación:** en el panel, **Agents management → Summary**, `srv-web` debe aparecer **Active**.

📸 **Evidencia:** el agente `srv-web` activo.

La recolección de logs y el FIM se configuran en la Parte 4 (van juntos con las reglas que los consumen).

**Verificación de la Parte 1:** los 3 contenedores de Wazuh y los de Shuffle en Up; `https://192.168.18.50` abre el panel; `http://192.168.18.50:3001` abre Shuffle; `https://makaha.example.com` responde desde internet; el agente `srv-web` activo.

---

# PARTE 2 — La plataforma web makaha

Esta parte es la **especificación** con la que se construye la web (se desarrolló con asistencia de IA). Es el "contrato de seguridad" del que dependen las reglas de Wazuh, el rate limiting y las pruebas. Lo marcado **OBLIGATORIO** no se cambia.

## 2.1 Objetivo y roles

makaha es la plataforma interna de gestión y seguimiento de proyectos de la empresa: los colaboradores organizan tareas y suben avances; los clientes supervisan y comentan.

| Rol | Quiénes | Cantidad | Puede |
|---|---|---|---|
| **Administrador** | Jefe de TI | 1–2 | Todo. **Único** que crea usuarios, asigna roles, crea proyectos y asigna miembros |
| **Colaborador interno** | Desarrolladores, diseño, analistas, comercial | 8–10 | En sus proyectos: crear/editar tareas, estados, subir archivos, comentar |
| **Cliente** | Clientes y su personal | ~200 | Solo en sus proyectos: ver, descargar y **comentar** |

**Reglas de acceso (OBLIGATORIO):**
- **No hay registro público ni "olvidé mi contraseña" de autoservicio.** Solo el admin crea cuentas, a partir del correo, con un enlace de activación de un solo uso válido 48 h (en la BD se guarda solo el hash SHA-256 del token).
- Todo se filtra por pertenencia al proyecto: un cliente que cambia el ID en la URL para ver un proyecto ajeno recibe **403** y se registra `access_denied`.
- Un usuario desactivado no inicia sesión y sus sesiones se invalidan en la siguiente petición. Debe quedar siempre al menos un admin activo.

## 2.2 Contrato de seguridad (OBLIGATORIO)

### Rutas y códigos de respuesta

Las reglas de Wazuh **100100–100104** dependen exactamente de estos códigos:

| Ruta | Método | Caso | Respuesta |
|---|---|---|---|
| `/login` | GET | — | **200** con formulario |
| `/login` | POST | Credenciales inválidas, usuario inexistente/pendiente/desactivado | **401**, mensaje genérico *"Correo o contraseña incorrectos."* |
| `/login` | POST | Turnstile inválido/ausente (con Turnstile activo) | **403** |
| `/login` | POST | Token CSRF inválido | **403** |
| `/login` | POST | Credenciales válidas | **302** → `/dashboard` |
| `/logout` | POST | — | **302** → `/login` |
| Ruta protegida | — | Sin sesión | **302** → `/login` |
| Recurso ajeno | — | Sin permiso | **403** + evento `access_denied` |

- La ruta del login es **exactamente `/login`** (el rate limiting y la regla de Wazuh filtran por ella).
- **No implementar bloqueo de cuentas por intentos fallidos:** permitiría a un atacante bloquear cuentas legítimas. Cada fallo responde 401 de forma consistente; la contención la hacen Cloudflare y Wazuh+Shuffle.

### Log de auditoría `app.log` (OBLIGATORIO)

- **Ruta:** `/var/www/makaha/storage/logs/app.log`. **Formato:** una línea **JSON** por evento (JSON Lines), con `file_put_contents(..., FILE_APPEND | LOCK_EX)`.
- **Campos fijos:** `timestamp` (ISO 8601 con zona), `app` (`makaha`), `event`, `user`, `user_id`, `role`, `srcip` (siempre `$_SERVER['REMOTE_ADDR']`, que ya es la IP real por mod_remoteip), `user_agent`, `method`, `path`, `status`, `session_id_hash` (12 primeros caracteres del SHA-256 del ID de sesión, nunca el real).
- **Nunca** se registran contraseñas, tokens, cookies ni el contenido de comentarios o archivos.

Catálogo de eventos: `login_failed` (con `reason`: `bad_password`/`unknown_user`/`inactive`/`pending`), `login_blocked_turnstile`, `login_success`, `logout`, `session_expired`, `access_denied`, `account_activated`, `password_changed`, `user_created`/`user_updated`/`user_disabled`/`user_enabled`/`activation_link_generated`, `role_changed`, `project_created`/`project_updated`, `member_added`/`member_removed`, `task_created`/`task_updated`/`task_archived`, `task_status_changed`, `comment_added`/`comment_edited`/`comment_deleted`, `file_uploaded`, `file_downloaded`.

Ejemplo:

```json
{"timestamp":"2026-11-20T10:15:03-05:00","app":"makaha","event":"login_failed","user":"jperez@example.com","user_id":null,"role":null,"srcip":"181.65.10.22","user_agent":"Mozilla/5.0","method":"POST","path":"/login","status":401,"session_id_hash":null,"reason":"bad_password"}
```

### Turnstile

Interruptor `TURNSTILE_ENABLED=true|false` en `.env` (se desactiva para las pruebas de fuerza bruta de la Parte 6), más `TURNSTILE_SITE_KEY` y `TURNSTILE_SECRET_KEY`. Frontend con el script de Cloudflare; backend que valida el token en `siteverify` antes de las credenciales y, si falla, responde 403 y registra `login_blocked_turnstile`. Si la API no responde, **falla cerrado** (403).

### Archivos críticos para el FIM

Wazuh vigila `config/` y `.env`, y **excluye** `storage/uploads/`. Por eso la aplicación **nunca escribe** en `config/` ni en `.env` en ejecución.

## 2.3 Seguridad de la aplicación (OBLIGATORIO)

| Tema | Requisito |
|---|---|
| Contraseñas | `password_hash()` con `PASSWORD_ARGON2ID`; `password_needs_rehash()` en el login |
| Sesiones | Cookie `__Host-makaha`, `Secure`, `HttpOnly`, `SameSite=Lax`; `session_regenerate_id(true)` al iniciar sesión; inactividad 30 min, absoluta 8 h |
| CSRF | Token por sesión en todos los POST, validado con `hash_equals` |
| SQL | Solo PDO con sentencias preparadas; `ATTR_EMULATE_PREPARES=false` |
| XSS | `htmlspecialchars(…, ENT_QUOTES, 'UTF-8')` en toda la salida; comentarios en texto plano |
| Autorización | Verificar rol y pertenencia al proyecto en **cada** controlador |
| Archivos | Máx. 20 MB; extensiones permitidas validadas con `finfo` (MIME real); nombre aleatorio; servir solo por `/files/{id}/download` con `Content-Disposition: attachment` |
| Cabeceras | CSP: `default-src 'self'; script-src 'self' https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; img-src 'self' data:; style-src 'self'; object-src 'none'; base-uri 'self'; form-action 'self'`. Más HSTS y `Permissions-Policy` |
| Redirecciones | El parámetro `next` solo acepta rutas relativas que empiezan con `/` y no con `//` |
| Secretos | Solo en `.env` (640); debe existir `.env.example` sin valores reales |

## 2.4 Modelo de datos (MariaDB, InnoDB, utf8mb4)

`companies` (id, name, ruc_or_tax_id, country, is_internal), `users` (id, company_id, name, email único, password_hash, role ENUM admin/internal/client, status ENUM pending/active/disabled, job_title, last_login_at, last_login_ip, created_by), `activation_tokens` (user_id, token_hash, expires_at, used_at), `projects` (code, name, company_id, status ENUM planning/active/on_hold/completed, due_date), `project_members` (project_id, user_id), `tasks` (project_id, title, description, status ENUM todo/in_progress/in_review/done, priority, assignee_id, due_date, progress, completed_at, archived_at), `task_comments` (task_id, user_id, body, edited_at, deleted_at), `task_files` (task_id, uploaded_by, original_name, stored_name, mime, size_bytes, sha256), `activity` (historial visible; el log oficial es `app.log`).

Avance del proyecto = promedio de `progress` de sus tareas no archivadas (las `done` cuentan 100).

## 2.5 Diseño y estructura del código

**PHP 8.4 sin framework**, MVC ligero con front controller. Paleta coherente con los diagramas del proyecto: `--brand-900 #1B3A5C`, `--brand-700 #2F6690`, `--accent #14A3A0`, `--success #1E9E6A`, `--warning #F4A01C`, `--danger #E8505B`, `--info #8E6FD8`, `--ink #25313D`, `--bg #F5F7FA`. Tipografía **Inter** autoalojada (nada de CDN, salvo el script de Turnstile, por la CSP). Responsive (los clientes entran desde el celular). Pantallas: login, activar cuenta, panel por rol con indicadores, proyectos, detalle de proyecto con **Kanban** (Por hacer / En progreso / En revisión / Completada) y pestañas (Tareas, Entregables, Actividad, Miembros), detalle de tarea con comentarios, administración (usuarios, empresas, proyectos), perfil, y páginas 403/404/500.

Estructura: `config/`, `public/` (index.php, .htaccess, assets), `src/` (Core, Controllers, Models, Middleware, Services — incluido `AuditLogger` y `Turnstile`, Views), `storage/` (logs, uploads), `database/` (schema.sql, seed.sql), `bin/` (`create-admin.php`, `seed-demo.php`), `deploy/` (install.sh, logrotate, php-makaha.ini, README-deploy.md).

## 2.6 Despliegue

```bash
sudo bash ~/makaha-build/deploy/install.sh
sudo -u www-data php /var/www/makaha/bin/create-admin.php      # crea el administrador e imprime el enlace de activación
sudo -u www-data php /var/www/makaha/bin/seed-demo.php         # opcional: datos demo
```

`install.sh` copia los archivos sin tocar `.env`, ajusta permisos (`www-data`, `.env` 640, `storage` 750), instala el logrotate y carga `schema.sql`.

**Verificación de la Parte 2 (con `curl -i`):** `POST /login` con contraseña errónea → 401 y `login_failed` en `app.log`; con la correcta → 302 a `/dashboard` y `login_success`. Un cliente que abre un proyecto ajeno → 403 y `access_denied`. `jq . app.log` sin errores.

---

# PARTE 3 — Borde: controles de Cloudflare

Se activa **antes** de las reglas de Wazuh: así, cuando el FIM vigile `.env` (Parte 4), las claves de Turnstile ya estarán puestas y no generarán alertas. Las rutas son las del **panel nuevo** de Cloudflare (entre paréntesis, el antiguo).

## 3.1 TLS y HTTPS

En `example.com`: **SSL/TLS → Overview** en **Full (strict)**; **SSL/TLS → Edge Certificates** con *Always Use HTTPS* On, *Minimum TLS Version* 1.2 y *Automatic HTTPS Rewrites* On.

```bash
curl -sI http://makaha.example.com/login | head -3     # 301 a https
curl -sI https://makaha.example.com/login | head -1    # HTTP/2 200
```

## 3.2 Rate limiting del login

**Security → Security rules → Create rule → Rate limiting rules** (antiguo: *Security → WAF → Rate limiting rules*):

| Campo | Valor |
|---|---|
| Rule name | `Proteccion del login de makaha` |
| Expresión | `(http.host eq "makaha.example.com" and http.request.uri.path eq "/login" and http.request.method eq "POST")` |
| Characteristics | IP |
| When rate exceeds | **5** requests / **10 seconds** |
| Action | **Block** · duración 10 s |

📸 **Evidencia:** la regla creada con su expresión.

## 3.3 Bot Fight Mode y WAF

- **Security → Settings → filtro Bot traffic → Bot fight mode: On** (antiguo: *Security → Bots*).
- **Security → Settings → filtro Web application exploits:** verifica que el **Cloudflare Free Managed Ruleset** esté *Enabled*.

> Bot Fight Mode puede desafiar a `curl` en las pruebas. Si en la Parte 6 un ataque con script recibe un 403/desafío en vez de llegar a la app, desactívalo un momento y reactívalo al terminar.

## 3.4 Turnstile

1. **Turnstile → Add widget**: nombre `makaha-login`, hostname `makaha.example.com`, modo **Managed**. Copia *Site key* y *Secret key*.
2. En srv-web, `/var/www/makaha/.env`:

```
TURNSTILE_ENABLED=true
TURNSTILE_SITE_KEY=0x4AAAAAAA...
TURNSTILE_SECRET_KEY=0x4AAAAAAA...
```

```bash
sudo chown www-data:www-data /var/www/makaha/.env && sudo chmod 640 /var/www/makaha/.env
sudo systemctl reload apache2
```

**Comprobación:** el login muestra el widget. Un POST sin token da 403:

```bash
J=$(mktemp)
TOKEN=$(curl -s -c $J https://makaha.example.com/login | grep -oP 'name="_csrf" value="\K[^"]+')
curl -s -o /dev/null -w "%{http_code}\n" -b $J -X POST https://makaha.example.com/login \
  --data-urlencode "_csrf=$TOKEN" --data-urlencode "email=x@x.com" --data-urlencode "password=x"   # 403
```

📸 **Evidencia:** login con Turnstile.

## 3.5 Probar el rate limiting

```bash
for i in $(seq 1 12); do
  curl -s -o /dev/null -w "%{http_code} " -X POST https://makaha.example.com/login -d "email=x@x.com&password=x"
done; echo
```

Los primeros dan `403`; luego Cloudflare corta con `429` por 10 s.

📸 **Evidencia:** la secuencia `403…429` y **Security → Analytics → Events** con la regla disparada.

**Verificación de la Parte 3:** redirección a HTTPS, regla de rate limiting desplegada, ráfaga cortada con 429, Bot Fight Mode On, Turnstile visible y POST sin token = 403.

---

# PARTE 4 — Detección: reglas de Wazuh

## 4.1 Lógica de las reglas

En el ruleset oficial de Wazuh 4.14.10: la regla base **31101** agrupa las respuestas **4xx** (el login fallido 401 y los bloqueos 403), y la **31108** agrupa las **2xx/3xx** (el login exitoso 302). Por eso las reglas propias cuelgan de esas dos, no de la base 31100.

| Grupo | Reglas | Detectan |
|---|---|---|
| Login (Apache) | 100100–100104 | Fallo, fuerza bruta rápida, lenta, login exitoso, login tras fallos |
| Trazabilidad (`app.log`) | 100200–100206 | Login, fuera de horario, cuenta desde varias IP, accesos denegados, enumeración, acciones del admin |
| Integridad (FIM) | 100300 | Cambios en archivos críticos de makaha |

## 4.2 Agente (srv-web): logs y FIM

En `/var/ossec/etc/ossec.conf`, los `localfile` (el log de la app va en **JSON**):

```xml
<localfile><log_format>apache</log_format><location>/var/log/apache2/access.log</location></localfile>
<localfile><log_format>apache</log_format><location>/var/log/apache2/error.log</location></localfile>
<localfile><log_format>json</log_format><location>/var/www/makaha/storage/logs/app.log</location></localfile>
```

Dentro de `<syscheck>`, antes de `</syscheck>`:

```xml
    <directories realtime="yes" check_all="yes" report_changes="yes">/var/www/makaha/config</directories>
    <directories realtime="yes" check_all="yes" recursion_level="0" restrict="\.env$">/var/www/makaha</directories>
    <directories realtime="yes" check_all="yes">/var/www/makaha/src,/var/www/makaha/public</directories>
    <directories realtime="yes" check_all="yes" report_changes="yes">/etc/apache2</directories>
    <directories realtime="yes" check_all="yes" report_changes="yes">/etc/ssh/sshd_config</directories>
    <ignore>/var/www/makaha/storage</ignore>
```

`.env` se vigila **sin** `report_changes` (no se envían sus secretos al SIEM); `storage/` se excluye (cambia por uso normal). Verifica que el bloque `syscollector` tenga `<packages>yes</packages>` (para las CVE). Aplica:

```bash
sudo /var/ossec/bin/wazuh-control restart
sudo grep "Real-time file integrity" /var/ossec/logs/ossec.log | tail -n 1
```

📸 **Evidencia:** los bloques `localfile` y `syscheck`.

## 4.3 Manager (srv-soc): reglas personalizadas

En el panel: **☰ → Server management → Rules → Manage rules files → Custom rules → `local_rules.xml`**. Reemplaza todo por:

```xml
<!-- makaha.example.com · Reglas personalizadas · Wazuh 4.14.10 -->

<group name="makaha,web,">
  <rule id="100100" level="5">
    <if_sid>31101</if_sid>
    <url>^/login</url>
    <id>^401|^403</id>
    <description>makaha: intento fallido de inicio de sesión desde $(srcip)</description>
    <group>authentication_failed,</group>
  </rule>

  <rule id="100101" level="10" frequency="8" timeframe="60">
    <if_matched_sid>100100</if_matched_sid>
    <same_source_ip />
    <description>makaha: fuerza bruta contra el login desde $(srcip)</description>
    <mitre><id>T1110</id></mitre>
    <group>authentication_failures,</group>
  </rule>

  <rule id="100102" level="10" frequency="5" timeframe="600">
    <if_matched_sid>100100</if_matched_sid>
    <same_source_ip />
    <description>makaha: fuerza bruta lenta contra el login desde $(srcip)</description>
    <mitre><id>T1110</id></mitre>
    <group>authentication_failures,</group>
  </rule>

  <rule id="100103" level="3">
    <if_sid>31108</if_sid>
    <url>^/login</url>
    <id>^302</id>
    <description>makaha: inicio de sesión exitoso desde $(srcip)</description>
    <group>authentication_success,</group>
  </rule>

  <rule id="100104" level="12" timeframe="600">
    <if_sid>100103</if_sid>
    <if_matched_group>authentication_failures</if_matched_group>
    <same_source_ip />
    <description>makaha: login exitoso tras múltiples fallos desde $(srcip)</description>
    <mitre><id>T1110</id><id>T1078</id></mitre>
  </rule>
</group>

<group name="makaha,app,">
  <rule id="100200" level="0">
    <decoded_as>json</decoded_as>
    <field name="app">^makaha$</field>
    <description>makaha: evento de la aplicación</description>
  </rule>

  <rule id="100201" level="3">
    <if_sid>100200</if_sid>
    <field name="event">^login_success$</field>
    <description>makaha: $(user) inició sesión desde $(srcip)</description>
    <group>makaha_login,</group>
  </rule>

  <!-- Fuera del horario de oficina (08:00-20:00): la regla dispara entre 20:00 y 08:00, hora de Lima -->
  <rule id="100202" level="8">
    <if_sid>100201</if_sid>
    <time>8 pm - 8 am</time>
    <description>makaha: inicio de sesión fuera de horario de $(user) desde $(srcip)</description>
    <group>makaha_login,</group>
  </rule>

  <rule id="100203" level="10" frequency="2" timeframe="3600">
    <if_matched_sid>100201</if_matched_sid>
    <same_field>user</same_field>
    <different_srcip />
    <description>makaha: la cuenta $(user) inició sesión desde IP distintas en menos de 1 h</description>
    <mitre><id>T1078</id></mitre>
    <group>makaha_login,</group>
  </rule>

  <rule id="100204" level="7">
    <if_sid>100200</if_sid>
    <field name="event">^access_denied$</field>
    <description>makaha: acceso denegado a $(user) sobre un recurso ajeno (desde $(srcip))</description>
    <group>makaha_authz,</group>
  </rule>

  <rule id="100205" level="10" frequency="5" timeframe="600">
    <if_matched_sid>100204</if_matched_sid>
    <same_field>data.user</same_field>
    <description>makaha: posible enumeración de proyectos por la cuenta $(user)</description>
    <mitre><id>T1083</id></mitre>
    <group>makaha_authz,</group>
  </rule>

  <rule id="100206" level="6">
    <if_sid>100200</if_sid>
    <field name="event">^user_created$|^user_disabled$|^user_enabled$|^role_changed$|^activation_link_generated$</field>
    <description>makaha: acción administrativa $(event) realizada por $(user)</description>
    <group>makaha_admin,</group>
  </rule>
</group>

<group name="makaha,syscheck,">
  <rule id="100300" level="10">
    <if_sid>550,553,554</if_sid>
    <field name="file">^/var/www/makaha/</field>
    <description>makaha: cambio en archivo crítico de la plataforma ($(file))</description>
    <mitre><id>T1565.001</id></mitre>
    <group>makaha_fim,</group>
  </rule>
</group>
```

Notas de la configuración ya aplicadas:
- **100202** usa `8 pm - 8 am` porque el horario de oficina es 08:00–20:00 y el manager corre en hora de Lima (fijada con `TZ=America/Lima` en la Parte 1.3). No hay que convertir a UTC.
- **100205** usa `same_field` con **`data.user`** (el campo del JSON decodificado); esta es la forma que funciona.

Guarda y acepta **Restart** desde el panel. Las reglas de nivel ≥ 10 (100101, 100102, 100104, 100203, 100205, 100300) son las que irán a Shuffle en la Parte 5.

📸 **Evidencia:** el editor con `local_rules.xml`.

## 4.4 Validación con wazuh-logtest

```bash
cd /opt/wazuh-docker/single-node
docker compose exec -it wazuh.manager /var/ossec/bin/wazuh-logtest
```

- **100100:** pega una línea de Apache `"POST /login HTTP/1.1" 401` → `id: 100100`.
- **100102:** la misma 5 veces → en la 5.ª, `id: 100102`.
- **100104:** después, una línea `"POST /login HTTP/1.1" 302` → `id: 100104`.
- **100101:** sesión nueva, la línea 401 ocho veces → `id: 100101`.
- **Trazabilidad:** pega líneas JSON de `login_success` y `access_denied` → 100201/100202, 100204, 100203.

## 4.5 Detección de vulnerabilidades (CVE)

Viene activa por defecto en 4.14.10. En el panel: **☰ → Threat intelligence → Vulnerability Detection**, filtra por `srv-web`. El primer inventario puede tardar hasta 1 h.

📸 **Evidencia:** inventario de vulnerabilidades de srv-web.

**Verificación de la Parte 4:** FIM activo; `local_rules.xml` sin errores; las reglas disparan en logtest; en pruebas reales desde el navegador, 5 fallos + login correcto generan 100102 y 100104, y un proyecto ajeno con un cliente genera 100204.

---

# PARTE 5 — Respuesta: workflow de Shuffle

## 5.1 Qué se construye

| Alerta | Reglas | Respuesta |
|---|---|---|
| **Ataque al login** (atribuible a una IP) | 100101, 100102, 100104 | Si la IP **no** está en excepciones: bloqueo persistente en Cloudflare + Telegram. Si **sí**: solo Telegram |
| **Para revisión** (usuarios autenticados o FIM) | 100203, 100205, 100300 | Solo Telegram |

Las alertas de revisión no se bloquean a ciegas porque vienen de usuarios autenticados o de cambios en el servidor: las decide el analista.

**Esquema (el webhook solo puede conectarse a un nodo, por eso el nodo `Clasificar alerta` reparte):**

```
                                          ┌─[A]─► Bloquear IPv4 ─► Telegram bloqueo v4
Alerta Wazuh ─► Clasificar alerta ────────┼─[B]─► Bloquear IPv6 ─► Telegram bloqueo v6
 (Webhook)      (Shuffle Tools,           ├─[C]─► Telegram excepcion
                 nodo de inicio)          └─[D]─► Telegram revision
```

La integración de Wazuh envía la alerta completa; en Shuffle se leen así: regla `$exec.rule_id`, IP `$exec.all_fields.data.srcip`, agente `$exec.all_fields.agent.name`, archivo `$exec.all_fields.syscheck.path`, descripción `$exec.title`, hora `$exec.timestamp`.

## 5.2 Bot de Telegram

1. **@BotFather → `/newbot`** (nombre `SOC Bot`, usuario terminado en `bot`). Copia el token.
2. Crea un **grupo**, agrega el bot y escríbele un mensaje mencionándolo.
3. Obtén el chat_id (negativo):

```bash
TG_TOKEN="123456789:AA..."
curl -s "https://api.telegram.org/bot$TG_TOKEN/getUpdates" | jq '.result[].message.chat | {id, title}'
```

## 5.3 Token de Cloudflare (mínimo privilegio)

**My Profile → API Tokens → Create Custom Token**: permiso `Zone → Firewall Services → Edit`, recurso `Specific zone → example.com`. Copia el token y el **Zone ID** (example.com → Overview). Pruébalo:

```bash
CF_TOKEN="xxxx"; CF_ZONE="yyyy"
curl -s "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/firewall/access_rules/rules" \
  -H "Authorization: Bearer $CF_TOKEN" | jq '{success}'
```

## 5.4 Lista de excepciones (variable del workflow)

En Shuffle, crea una **variable del workflow** llamada `exceptions` con las IP de confianza separadas por coma (sin barras; los puntos no se escapan). Se referencia como **`$exceptions`**:

```
127.0.0.1,192.168.18.,IP_PUBLICA_OFICINA
```

Las IP internas y la de la oficina nunca se bloquean. Por eso **las pruebas de ataque reales se hacen desde datos móviles**, cuya IP no está en la lista.

## 5.5 Nodos (8) y configuración

| Nodo | App | Acción |
|---|---|---|
| `Alerta Wazuh` | Webhook (trigger) | — |
| `Clasificar alerta` | **Shuffle Tools** | Repeat back to me (`call` = `$exec`), marcado como **nodo de inicio** (bandera) |
| `Bloquear IPv4` / `Bloquear IPv6` | **HTTP** | POST |
| `Telegram bloqueo v4` / `v6`, `Telegram excepcion`, `Telegram revision` | **Telegram** | Send message |

**Bloquear IPv4 (HTTP):**

```
url:     https://api.cloudflare.com/client/v4/zones/CF_ZONE/firewall/access_rules/rules
headers: Content-Type: application/json
         Authorization: Bearer CF_TOKEN
body:    {"mode": "block", "configuration": {"target": "ip", "value": "$exec.all_fields.data.srcip"}, "notes": "Wazuh $exec.rule_id - SOAR Shuffle - $exec.timestamp"}
```

Bloquear IPv6 es igual con `"target": "ip6"`. Las cabeceras van una por línea; en el cuerpo **no uses** `true`/`false`/`null` (la app HTTP de Shuffle los interpreta con reglas de Python). Hay dos nodos porque con datos móviles el celular suele salir por IPv6, y Cloudflare usa `ip6` para esas direcciones.

**Nodos de Telegram (app Telegram):** autentica la app una vez con el token del bot (quita el borde rojo) y en cada nodo pon el `chat_id` (el ID negativo del grupo) y el `text`. Textos: 🚫 bloqueo (regla, IP, agente, hora), ⚠️ IP de confianza, 🔎 revisión (con archivo si lo hay).

## 5.6 Conexiones y condiciones

7 flechas: `Alerta Wazuh → Clasificar alerta` (sin condición); de `Clasificar alerta` salen A, B, C, D; y `Bloquear IPv4/IPv6 → su Telegram` (sin condición).

Las condiciones se ponen con **"contains any of"** (más robusto que regex en Shuffle):

| Rama | Condiciones (todas deben cumplirse) |
|---|---|
| **[A]** Bloquear IPv4 | `$exec.rule_id` *contains any of* `100101,100102,100104` · `$exec.all_fields.data.srcip` **NOT** *contains any of* `$exceptions` · `$exec.all_fields.data.srcip` **NOT** *contains* `:` |
| **[B]** Bloquear IPv6 | `$exec.rule_id` *contains any of* `100101,100102,100104` · `$exec.all_fields.data.srcip` *contains* `:` |
| **[C]** Telegram excepcion | `$exec.rule_id` *contains any of* `100101,100102,100104` · `$exec.all_fields.data.srcip` *contains any of* `$exceptions` |
| **[D]** Telegram revision | `$exec.rule_id` *contains any of* `100203,100205,100300` |

Guarda y confirma que el webhook esté iniciado.

📸 **Evidencia:** el lienzo con los 8 nodos (sin tokens visibles).

## 5.7 Prueba del workflow (sin Wazuh)

Con IP de documentación (no son de nadie):

```bash
HOOK="http://192.168.18.50:3001/api/v1/hooks/webhook_XXXXXXXX"
# A) IPv4 externa -> bloqueo + Telegram
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: fuerza bruta lenta","rule_id":"100102","timestamp":"2026-11-20T10:00:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"203.0.113.50"}}}'
# B) IPv6 -> bloqueo ip6
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: login tras fallos","rule_id":"100104","timestamp":"2026-11-20T10:01:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"2001:db8::50"}}}'
# C) LAN (excepción) -> solo Telegram
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: fuerza bruta","rule_id":"100101","timestamp":"2026-11-20T10:02:00-0500","all_fields":{"agent":{"name":"srv-web"},"data":{"srcip":"192.168.18.10"}}}'
# D) FIM -> Telegram de revisión
curl -s -X POST "$HOOK" -H "Content-Type: application/json" -d '{"severity":3,"title":"makaha: cambio en archivo critico","rule_id":"100300","timestamp":"2026-11-20T10:03:00-0500","all_fields":{"agent":{"name":"srv-web"},"syscheck":{"path":"/var/www/makaha/config/app.php"}}}'
```

A y B deben crear reglas en Cloudflare y avisar; C y D solo avisan. Borra las reglas de prueba con `cf-unblock` (sección 5.9).

## 5.8 Integración Wazuh → Shuffle

Edita `config/wazuh_cluster/wazuh_manager.conf` (el contenedor lo copia a su `ossec.conf` al arrancar) y antes de `</ossec_config>` añade:

```xml
  <integration>
    <name>shuffle</name>
    <hook_url>http://192.168.18.50:3001/api/v1/hooks/webhook_XXXXXXXX</hook_url>
    <rule_id>100101,100102,100104,100203,100205,100300</rule_id>
    <alert_format>json</alert_format>
  </integration>
```

**Aplica el cambio recreando el contenedor** (un `restart` no vuelve a leer el archivo montado; esto es lo que funciona):

```bash
cd /opt/wazuh-docker/single-node
docker compose up -d --force-recreate wazuh.manager
sleep 90
docker compose exec wazuh.manager grep -i "integrat" /var/ossec/logs/ossec.log | tail -n 3   # "Enabling integration for: 'shuffle'"
```

📸 **Evidencia:** el bloque `<integration>`.

## 5.9 Desbloqueo de IP

```bash
sudo tee /usr/local/bin/cf-unblock >/dev/null <<'EOF'
#!/usr/bin/env bash
CF_TOKEN="xxxx"; CF_ZONE="yyyy"; IP="$1"
[ -z "$IP" ] && { echo "Uso: cf-unblock <IP>"; exit 1; }
IDS=$(curl -s "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/firewall/access_rules/rules?configuration.value=$IP" -H "Authorization: Bearer $CF_TOKEN" | jq -r '.result[].id')
for id in $IDS; do
  curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/firewall/access_rules/rules/$id" -H "Authorization: Bearer $CF_TOKEN" | jq -c '{success, id: .result.id}'
done
EOF
sudo chmod 700 /usr/local/bin/cf-unblock
```

**Verificación de la Parte 5:** las 4 pruebas siguen la rama correcta; la integración dice "Enabling integration for: 'shuffle'"; una prueba real desde el celular (5 fallos) produce 100102 → bloqueo en Cloudflare → Telegram → página de bloqueo. Anota las horas para la Parte 6.

---

# PARTE 6 — Tablero del SOC y pruebas de ataque

**Regla de oro:** los ataques se lanzan **desde datos móviles** (nunca desde la LAN ni la IP de oficina, que están en `$exceptions`).

## 6.1 Tablero del SOC (importar el .ndjson)

El dashboard se entrega como archivo **`SOC-makaha-dashboard.ndjson`** (Apéndice A). Para importarlo:

1. **☰ → Dashboards Management → Saved objects → Import**.
2. Selecciona el archivo, marca *Automatically overwrite conflicts* e **Import**.
3. Si pide resolver una referencia de index pattern, elige **`wazuh-alerts-*`**.
4. Abre **☰ → Dashboard → SOC - makaha**.

Trae 8 paneles sobre `wazuh-alerts-*`: alertas de makaha (24 h), IP atacantes detectadas, accesos al login (éxito vs. fallo), alertas por regla, línea de tiempo por nivel, top de IP de origen, integridad de archivos (FIM) y técnicas MITRE ATT&CK. Tómalo al final, con las pruebas ya ejecutadas, para que los paneles tengan datos.

📸 **Evidencia:** el dashboard `SOC - makaha`.

## 6.2 Preparar las pruebas

Para que los intentos lleguen como fallo de credenciales (401) y no como bloqueo de Turnstile (403), **desactiva Turnstile temporalmente** en srv-web:

```bash
sudo sed -i 's/^TURNSTILE_ENABLED=.*/TURNSTILE_ENABLED=false/' /var/www/makaha/.env
sudo systemctl reload apache2
```

(Este cambio del `.env` disparará el FIM/100300: es esperado, lo verás en Telegram.) El script de ataque pide el token CSRF antes de cada intento, igual que tendría que hacer un atacante real:

```bash
cat > ataque_makaha.sh <<'EOF'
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
EOF
chmod +x ataque_makaha.sh
```

## 6.3 Las tres pruebas

- **Fuerza bruta lenta → 100102:** `./ataque_makaha.sh 5 120` (5 intentos en 10 min, por debajo del rate limiting). 5 × 401 → alerta 100102 → bloqueo → Telegram. Anota la hora del 5.º intento y la del mensaje. Desbloquéate (`sudo cf-unblock <tu_IP>`) antes de la siguiente.
- **Login exitoso tras fallos → 100104** (credencial robada): `./ataque_makaha.sh 3 5 cliente1@cliente.example ClaveMala` e inmediatamente `./ataque_makaha.sh 1 1 cliente1@cliente.example "ClaveCorrecta"`. 3 × 401 + 302 → alerta 100104. Es la que demuestra lo que Cloudflare solo no ve.
- **Fuerza bruta rápida → borde (429):** `./ataque_makaha.sh 15 0`. Los primeros dan 401 y luego Cloudflare corta con 429. Evidencia de que el borde frena lo masivo.

📸 **Evidencia (4.3, 4.4):** las terminales con los códigos HTTP, la regla de bloqueo en Cloudflare y el mensaje de Telegram.

## 6.4 Depuración de la regla 100205

En `wazuh-logtest`, pega 5 veces una línea JSON de `access_denied` de la misma cuenta: en la 5.ª debe dar `id: 100205`. (La regla ya usa `same_field` con `data.user`, que es la versión que funciona.) Luego, prueba real: inicia sesión con un cliente demo y pide 5 veces un proyecto ajeno cambiando el id en la URL → llega la alerta 🔎 de revisión por Telegram.

## 6.5 Medición de tiempos

| Evento | Prueba lenta | Prueba login tras fallos |
|---|---|---|
| Último intento | | |
| Alerta en Wazuh | | |
| Mensaje de Telegram | | |
| Regla en Cloudflare | | |
| **Detección + contención (seg.)** | | |

La detección y el bloqueo automáticos tardan **segundos**, frente a los **118 min** del proceso manual. El analista sigue revisando, validando y documentando (las tareas que mantienen el método mejorado en unos 40 min por incidente): la máquina gana tiempo en la detección y el bloqueo, no en el análisis.

## 6.6 Limpieza final

```bash
sudo sed -i 's/^TURNSTILE_ENABLED=.*/TURNSTILE_ENABLED=true/' /var/www/makaha/.env   # reactivar Turnstile
sudo systemctl reload apache2
sudo cf-unblock <tu_IP_movil>                                                         # y las IP de documentación
```

Verifica que no queden reglas de prueba en Cloudflare y que Wazuh y Shuffle sigan en Up.

---

# APÉNDICE A — Dashboard SOC - makaha (archivo .ndjson)

El dashboard se entrega como archivo aparte, **`SOC-makaha-dashboard.ndjson`**, listo para importar (ver Parte 6.1). Contiene 8 visualizaciones y el dashboard, todas sobre el index pattern `wazuh-alerts-*`. Se cambió el panel de CVE por el de MITRE ATT&CK porque las vulnerabilidades viven en otro índice (`wazuh-states-vulnerabilities-*`); para verlas se usa el módulo nativo **Threat intelligence → Vulnerability Detection**.

---

# APÉNDICE B — Orden de dependencias (resumen)

1. **Servidores** (Parte 1): sin esto no hay dónde instalar nada.
2. **Web makaha** (Parte 2): define los códigos 401/403/302 y el `app.log` en JSON de los que dependen las reglas.
3. **Borde Cloudflare** (Parte 3): antes de las reglas, para que el FIM no alerte por las claves de Turnstile.
4. **Reglas de Wazuh** (Parte 4): necesitan la web generando logs y el agente activo.
5. **Shuffle** (Parte 5): necesita las reglas disparando (nivel ≥ 10) para recibir alertas.
6. **Tablero y pruebas** (Parte 6): necesita todo lo anterior para generar y visualizar datos.

Estado final: borde que frena lo masivo, detección de lo que lo pasa, respuesta automática con criterio y un tablero único de visibilidad.
