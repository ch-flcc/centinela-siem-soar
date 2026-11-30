# Capa de borde — Cloudflare (plan gratuito)

| Control | Configuración |
|---|---|
| **TLS** | Modo *Full (strict)* · *Always Use HTTPS* · TLS ≥ 1.2 · certificado de origen en Apache |
| **Publicación** | Cloudflare Tunnel (`cloudflared`) saliente: **ningún puerto abierto** en el router (funciona detrás de CGNAT) |
| **Rate limiting** | Ver la regla de abajo |
| **Turnstile** | Exigido en **todos** los `POST /login`, validado en el servidor (`siteverify`). Sin token → `403` y evento `login_blocked_turnstile`. Si la API no responde, falla cerrado |
| **Bot Fight Mode** | Activado |
| **WAF** | *Cloudflare Free Managed Ruleset* activado |
| **IP Access Rules** | Las crea Shuffle por API cuando Wazuh confirma un ataque |

## Regla de rate limiting del login

```
(http.host eq "makaha.example.com"
 and http.request.uri.path eq "/login"
 and http.request.method eq "POST")
```

| Característica | Umbral | Acción |
|---|---|---|
| IP | 5 peticiones / 10 s | Block 10 s (`429`) |

## Por qué el borde no basta

El plan gratuito permite **una** regla de rate limiting, que cuenta por IP en ventanas de 10 s y **no ve el código de respuesta**. Por eso no distingue un login fallido (`401`) de uno correcto, ni detecta:

- una fuerza bruta **lenta** (menos de 5 intentos cada 10 s), ni
- un **login exitoso con una contraseña robada**.

Eso lo cubre la capa de detección: Wazuh sí ve el `401` en el `access.log`, cuenta los fallos en ventanas de 1 y 10 minutos, y Shuffle aplica un bloqueo **persistente** en este mismo borde.

## Acceso a los paneles del SOC (opcional, para demostraciones)

Wazuh y Shuffle solo se usan desde la LAN, por HTTPS con certificado de Let's Encrypt (desafío DNS-01) detrás de nginx. Para una demostración se pueden publicar temporalmente con un túnel propio de `srv-soc` y **Cloudflare Access** delante (código OTP solo para correos autorizados). Detalle en [`../docs/02-https-access-captcha.md`](../docs/02-https-access-captcha.md).
