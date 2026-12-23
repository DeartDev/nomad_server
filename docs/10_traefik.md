# 10 — Traefik

> El repartidor interno: recibe todo el tráfico y lo entrega al contenedor que corresponda, sin que
> haya que tocar su configuración cada vez que se añade un proyecto.

---

## 1. Objetivo

Al terminar tendrás Traefik enrutando por nombre de subdominio, descubriendo los contenedores
automáticamente a través de un intermediario de solo lectura del socket de Docker, con cabeceras de
seguridad aplicadas a todo el tráfico público, y su panel accesible únicamente desde tu red privada.

---

## 2. Requisitos previos

**Capítulos previos:** [09 — Docker](09_docker.md), con la red `${DOCKER_RED_PROXY}` creada.

**Necesitas a mano:**

- `docker ps` funcionando sin `sudo`.
- La IP de Tailscale del servidor ya persistida en `TS_IP` (capítulo [08](08_tailscale.md) paso 10),
  si quieres acceder al panel desde el móvil.

**Preparar la sesión.**

```bash
# [servidor]
cd ~/nomad_server
source scripts/lib/entorno.sh
echo "datos=${DATOS_RAIZ} red=${DOCKER_RED_PROXY} socket=${DOCKER_RED_SOCKET}"
echo "panel en ${TRAEFIK_BIND_INTERNA}:${TRAEFIK_PUERTO_INTERNA} · host ${TRAEFIK_DASHBOARD_HOST}"
```

Salida esperada, con los valores de ejemplo:

```
datos=/srv red=proxy socket=socket
panel en 127.0.0.1:8080 · host traefik.nomad.lan
```

> **Comprobación que evita el fallo más frecuente de este capítulo.** Docker se niega a arrancar un
> contenedor que intente atarse a una dirección que no existe en el sistema, con un mensaje
> (`cannot assign requested address`) que no dice cuál es el problema. Compruébalo antes:
>
> ```bash
> # [servidor]
> ip -br addr | grep -q "${TRAEFIK_BIND_INTERNA}" && echo "DIRECCION VALIDA" \
>   || echo "PARA: ${TRAEFIK_BIND_INTERNA} no existe en este servidor"
> ```
>
> Criterio de aceptación: `DIRECCION VALIDA`. Si elegiste la IP de Tailscale y falla, la VPN no está
> levantada o `TS_IP` cambió: revisa el capítulo [08](08_tailscale.md) paso 10.

**Tiempo estimado:** 40 minutos.

---

## 3. Decisiones y por qué

### 3.1 Traefik con descubrimiento automático

**Decisión: Traefik v3 con el proveedor de Docker.**

Traefik lee las etiquetas de los contenedores en marcha y construye sus rutas solo. Publicar un
proyecto nuevo se reduce a añadir cuatro líneas a su fichero compose:

```yaml
labels:
  - "traefik.enable=true"
  - "traefik.http.routers.mi-app.rule=Host(`mi-app.midominio.com`)"
  - "traefik.http.routers.mi-app.entrypoints=web"
  - "traefik.http.services.mi-app.loadbalancer.server.port=3000"
```

**No hay que tocar la configuración de Traefik ni reiniciarlo.** Esa es toda la diferencia frente a
las alternativas.

| Alternativa descartada | Por qué |
|---|---|
| Caddy | Configuración más legible, pero cada proyecto obliga a editar el Caddyfile y recargar |
| Nginx Proxy Manager | Interfaz web cómoda, pero su estado vive en SQLite: no se versiona ni se reconstruye desde el repositorio |
| Nginx a mano | Máximo control, máximo mantenimiento. Un archivo por proyecto y un `nginx -t` en cada cambio |
| Declarar cada ruta en `cloudflared` | Cada proyecto nuevo obliga a reiniciar el túnel, afectando a todos los demás |

### 3.2 Intermediario del socket: por qué `:ro` no basta

**Decisión: Traefik no habla con `/var/run/docker.sock`, sino con un intermediario que solo permite
consultas.**

Traefik necesita preguntar a Docker qué contenedores hay. La forma habitual es montarle el socket:

```yaml
volumes:
  - /var/run/docker.sock:/var/run/docker.sock:ro
```

Y aquí está el malentendido más extendido de todo este montaje: **`:ro` no convierte la API de
Docker en solo lectura**. Impide *escribir en el archivo del socket*, que es una operación que nadie
hace. Las peticiones a la API —incluida `POST /containers/create`— siguen funcionando exactamente
igual.

Con acceso a esa API se puede arrancar un contenedor privilegiado que monte `/` del host. Es decir:
**quien controle Traefik controla el servidor entero**. Y Traefik es, por diseño, el proceso que más
expuesto está al tráfico de internet.

La solución es un intermediario —`docker-socket-proxy`— que se sitúa entre ambos y solo deja pasar
los puntos de la API que Traefik necesita:

```
Traefik ──▶ socket-proxy ──▶ /var/run/docker.sock
            (solo GET /containers)
```

El intermediario vive además en una red marcada como `internal: true`, sin salida a internet: aunque
alguien lo tomara, no podría hablar con el exterior.

Cuesta un contenedor de 4 MB. Es la mejor relación coste/beneficio de todo el capítulo.

### 3.3 El punto de entrada público no se publica

**Decisión: el puerto 80 de Traefik existe solo dentro de la red de contenedores.**

`cloudflared` y Traefik están en la misma red `${DOCKER_RED_PROXY}`, así que `cloudflared` alcanza
`http://traefik:80` por el DNS interno de Docker. Ese puerto **no existe en el host**: `ss -tulpn`
no lo muestra y un escaneo desde la LAN no lo encuentra.

El único puerto publicado es el **interno**, y va atado a `${TRAEFIK_BIND_INTERNA}`, nunca a
`0.0.0.0`:

| Valor | Quién llega | Cómo se accede |
|---|---|---|
| `127.0.0.1` | Solo el propio servidor | `ssh -L 8080:127.0.0.1:8080 nomad` y luego `http://localhost:8080/dashboard/` |
| IP de Tailscale (`100.x.y.z`) | Cualquier dispositivo de tu tailnet | `http://100.x.y.z:8080/dashboard/` directamente, también desde el móvil |

Empieza con `127.0.0.1` y cámbialo a la IP de Tailscale cuando quieras la comodidad. Ambas opciones
son privadas; la segunda además es cómoda.

#### La trampa de enlazar la IP de Tailscale

**Antes de elegir la segunda fila de esa tabla, o de activar las dos a la vez, hay que entender
esto, porque cuesta el servidor entero en el siguiente reinicio.**

La IP de Tailscale no pertenece al sistema: la pone `tailscaled` en `tailscale0` cuando la VPN se
autentica, unos segundos después de arrancar. Docker, mientras tanto, levanta los contenedores con
`restart: unless-stopped` en cuanto el demonio está listo. Las dos cosas pasan a la vez y no hay
nada que las ordene, así que en cada arranque hay una carrera. Docker suele ganarla:

```text
dockerd: Failed to allocate port  error="failed to bind host port 100.75.40.17:8080/tcp:
                                        cannot assign requested address"
dockerd: failed to start container  container=cf50dd80 error="failed to set up container
         networking: driver failed programming external connectivity on endpoint traefik"
```

Y aquí viene lo que lo convierte en un problema grave en lugar de una molestia:

```console
$ docker inspect traefik --format '{{.State.ExitCode}} {{.RestartCount}} {{.HostConfig.RestartPolicy.Name}}'
255 0 unless-stopped
```

**`RestartCount: 0` con `unless-stopped`.** La política de reinicio de Docker cubre a los
contenedores que llegaron a arrancar y luego se cayeron; **no** cubre los que fallan mientras Docker
les monta la red. Traefik no se reintenta nunca. Y con Traefik caído no hay nada publicado —tampoco
hacia internet, porque `cloudflared` entrega el tráfico a Traefik y sin él responde `502`—, así que
un reinicio a las tres de la mañana deja el servidor fuera hasta que alguien entre por SSH y lo
levante a mano.

No sirve arreglarlo con una unidad de systemd que levante Traefik cuando la tailnet esté lista: eso
repararía el acceso interno, pero dejaría el **sitio público** dependiendo de que Tailscale
conecte, y si no conecta, no vuelve nunca. Lo que hay que romper es la dependencia, no compensarla.

**La forma correcta es permitir enlazar direcciones que todavía no existen:**

```bash
# [servidor] — como root
printf '# Traefik publica su punto de entrada interno en la IP de Tailscale, que
# la pone tailscaled despues del arranque. Sin esto, Docker no puede
# enlazar el puerto y Traefik no arranca. Ver docs/10_traefik.md § 3.3
net.ipv4.ip_nonlocal_bind = 1
'     | sudo tee /etc/sysctl.d/61-nomad-enlace-diferido.conf
sudo sysctl --system >/dev/null
sysctl -n net.ipv4.ip_nonlocal_bind
```

Criterio de aceptación: devuelve `1`.

**Qué cuesta.** `ip_nonlocal_bind` permite a cualquier proceso local enlazar una dirección que no
está en el equipo. Es un ajuste habitual en sistemas de alta disponibilidad y el riesgo práctico
aquí es bajo —en este servidor solo hay `root`, tu usuario y Docker—, pero es un aflojamiento
global y contradice el espíritu del capítulo [07](07_endurecimiento_del_sistema.md). Si no te
convence, la respuesta correcta es quedarte en `127.0.0.1` y usar el túnel SSH: no es menos
seguro, es menos cómodo.

El script del capítulo 10 **se niega a continuar** si le pides enlazar una dirección que no es la
loopback y este ajuste no está puesto. Es deliberado: la alternativa es que el servidor no vuelva
después del siguiente reinicio, sin avisar.

#### Las dos vías a la vez

Con el ajuste anterior puesto, se pueden tener ambas: el túnel SSH cuando administras desde el
portátil de trabajo, y el acceso directo cuando miras algo desde el móvil.

```bash
# [servidor]
./scripts/variables.sh --fijar TRAEFIK_ACCESO_TAILNET=si
source scripts/lib/entorno.sh
./scripts/10_traefik.sh
```

Hace falta un archivo aparte porque **una entrada de `ports` publica en una sola dirección**. La
segunda vive en `${DATOS_RAIZ}/traefik/docker-compose.override.yml`, un nombre que Docker Compose
carga por su cuenta al encontrarlo junto al compose principal, fusionando las dos listas de
`ports`. No hay que pasarle `-f` a nada, y desactivar el acceso es borrar el archivo — que es
justo lo que hace el script si vuelves a poner `TRAEFIK_ACCESO_TAILNET=no`.

El script se niega a crearlo si `TS_IP` está vacía, si vale `0.0.0.0` o si coincide con
`TRAEFIK_BIND_INTERNA`: Docker no puede publicar dos veces el mismo puerto en la misma dirección, y
el error que da en ese caso no ayuda nada a entender qué pasó.

### 3.4 Middlewares definidos una vez, aplicados en todas partes

**Decisión: definir los middlewares en un archivo y referenciarlos con `@file`.**

Los middlewares transforman las peticiones: añaden cabeceras, comprimen, limitan la frecuencia.
Definirlos en cada proyecto significaría copiar y pegar la misma configuración, y que cada uno
acabara con una versión distinta.

| Middleware | Qué hace | Dónde se aplica |
|---|---|---|
| `seguridad` | Cabeceras: `nosniff`, `frameDeny`, `Referrer-Policy`, `Permissions-Policy` (HSTS no, ver abajo) | Automático en todo el tráfico público |
| `compresion` | Comprime respuestas, saltando lo ya comprimido | Automático en todo el tráfico público |
| `limite-peticiones` | 100 peticiones por minuto y visitante, según `Cf-Connecting-Ip` | Por proyecto, cuando tenga sentido |
| `limite-estricto` | 10 por minuto, para formularios de acceso | Por proyecto |
| `solo-privada` | Solo desde LAN, Tailscale o la red de contenedores | Panel y herramientas de operación |
| `publico` / `interno` | Cadenas que combinan las anteriores | Atajos |

#### El panel le robaba `/api` a todo lo demás

La regla del router del panel permite llegar por nombre o por ruta:

```
Host(`${TRAEFIK_DASHBOARD_HOST}`) || PathPrefix(`/dashboard`) || PathPrefix(`/api`)
```

La segunda mitad es cómoda la primera vez, cuando aún no hay DNS interno configurado. Pero esos
`PathPrefix` **no están atados a ningún host**: casan con `/dashboard` y `/api` de *cualquier*
nombre que llegue al punto de entrada interno. Y Traefik, cuando no se le dice otra cosa, ordena
los routers por **longitud de la regla**: esta es larga y le gana a un `Host(`logs.ejemplo.lan`)`
cualquiera.

El resultado se ve así, y engaña porque la interfaz sí carga:

```console
$ curl -sSi -H "Host: logs.nomadservernw.lan" http://127.0.0.1:8080/api/events/stream | head -3
HTTP/1.1 404 Not Found
Content-Type: text/plain; charset=utf-8
X-Content-Type-Options: nosniff
```

Fíjate en lo que **no** hay en esa respuesta: ni `X-Frame-Options` ni `Permissions-Policy`, que sí
salen en cualquier respuesta que pase por `interno@file`. Esa petición no llegó a Dozzle; la
atendió la API de Traefik. Dozzle sirve su interfaz desde `/`, así que carga, y luego todas sus
llamadas a `/api/…` mueren en un 404: la pantalla se queda en *«se agotó el tiempo de espera al
conectarse a la API»*.

Lo mismo le pasa a Uptime Kuma, que recibe sus avisos por `/api/push/<id>` — y ahí el fallo es peor,
porque un aviso que no llega no se nota hasta el día que hacía falta.

**La solución es una prioridad explícita**, en las etiquetas del compose:

```yaml
- "traefik.http.routers.panel.priority=1"
```

Con prioridad 1 el panel pasa a ser el último recurso: cualquier router que case por nombre de host
gana, y el acceso por ruta sigue funcionando para los nombres que no tienen router propio. Es una
línea, pero sin ella el punto de entrada interno solo sirve bien un servicio: el panel.

**Y una consecuencia que hay que tener presente:** llamar a un servicio interno **por IP** no casa
con ningún `Host(…)`, así que acaba en el panel igualmente. Las direcciones internas se usan
siempre por nombre, con la entrada correspondiente en `/etc/hosts` (capítulo
[13](13_observabilidad.md) § 5 paso 4).

**Sobre HSTS hay que decir algo incómodo: la configuración está puesta y no hace nada.**

El middleware lleva `stsSeconds: 31536000`, pero Traefik solo emite `Strict-Transport-Security`
cuando considera que la petición le llegó por TLS. En este servidor no es el caso: el TLS termina
en el borde de Cloudflare y a Traefik le llega HTTP en claro por el túnel (§ 3.5). Comprobado
midiendo, no deduciendo:

```console
$ docker run --rm --network ${DOCKER_RED_PROXY} curlimages/curl:8.11.1 -sSI \
      -H "Host: miproyecto.${DOMINIO_PUBLICO}" -H "X-Forwarded-Proto: https" \
      http://traefik:80/ | grep -iE 'x-frame|permissions-policy|strict-transport'
Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=()
X-Frame-Options: DENY
```

Las demás cabeceras del middleware sí salen; la de HSTS no, ni con `X-Forwarded-Proto: https`.

**Dónde se activa entonces.** En el panel de Cloudflare, que es quien habla TLS con el navegador:
*SSL/TLS → Edge Certificates → HSTS*. Ahí sí llega al visitante.

La línea se conserva en la plantilla porque sería correcta si este punto de entrada llegara a
servir TLS directamente, pero con un comentario que avisa de que hoy es inerte. Vale la pena
saberlo: una cabecera de seguridad que se da por puesta y no está es peor que no haberla
configurado, porque nadie vuelve a mirarla.

**Y el aviso que sigue vigente, actives HSTS donde lo actives:** un año de HSTS **es difícil de
revertir**. Si un subdominio tuviera que servirse por HTTP, el navegador se negaría durante todo
ese tiempo. Por eso `includeSubDomains` queda desactivado: no arrastra a subdominios que aún no
existen.

### 3.5 TLS lo hace Cloudflare

**Decisión: Traefik habla HTTP en claro; no gestiona certificados.**

```
visitante ══HTTPS══▶ Cloudflare ══túnel cifrado══▶ cloudflared ──HTTP──▶ Traefik ──HTTP──▶ app
```

El tramo HTTP en claro va **dentro de la red de contenedores del propio servidor**: no sale de la
máquina. Los dos tramos que sí viajan por internet están cifrados.

| Alternativa descartada | Por qué |
|---|---|
| Let's Encrypt en Traefik con desafío HTTP | Requiere el puerto 80 abierto desde internet. Es justo lo que evita todo este diseño |
| Let's Encrypt con desafío DNS | Funcionaría sin abrir puertos, pero añade credenciales de API de Cloudflare en el servidor y un almacén de certificados que renovar y respaldar, para cifrar un tramo que no sale de la máquina |

Ventaja concreta: **no hay ningún certificado que renovar**. Una fuente clásica de caídas a los 90
días desaparece.

### 3.6 Versiones fijadas, nunca `latest`

**Decisión: `traefik:v3.7`, no `traefik:latest` ni `traefik:v3`.**

`latest` significa que un `docker compose pull` puede traer una versión mayor con cambios
incompatibles, y descubrirlo cuando el proxy que sirve todos tus proyectos no arranca.

Fijar la **línea menor** (`v3.7`) da el equilibrio correcto: se reciben parches de seguridad y
correcciones automáticamente, pero nunca un salto de versión mayor. La actualización a `v3.8` o a
`v4` se hace a mano, leyendo antes las notas de publicación (capítulo 15).

### 3.7 Registro de accesos filtrado

**Decisión: registrar solo errores (400–599) y peticiones que tarden más de un segundo.**

Un registro completo de accesos en un servidor con tráfico real llena el disco y, sobre todo, hace
imposible encontrar lo importante. Filtrando, cada línea del registro es un problema que merece
atención.

Se descartan además casi todas las cabeceras, conservando `User-Agent`, `X-Forwarded-For` y
`Cf-Connecting-Ip`: las tres que sirven para saber quién hizo una petición fallida.

---

## 4. Variables usadas

### 4.1 De `config/servidor.env`

| Variable | Uso | Archivo donde acaba |
|---|---|---|
| `DATOS_RAIZ` | Directorio donde vive la configuración de Traefik | Rutas de todos los comandos |
| `DOCKER_RED_PROXY` | Red por la que Traefik alcanza los contenedores | `traefik.yml`, `docker-compose.yml` |
| `DOCKER_RED_SOCKET` | Red aislada del intermediario del socket | `docker-compose.yml` |
| `DOCKER_RED_PROXY_SUBRED` | IPs de confianza para las cabeceras reenviadas | `traefik.yml`, `middlewares.yml` |
| `TRAEFIK_BIND_INTERNA` | Dirección donde se publica el punto de entrada interno | `docker-compose.yml` |
| `TRAEFIK_PUERTO_INTERNA` | Puerto de ese punto de entrada en el host | `docker-compose.yml` |
| `TRAEFIK_DASHBOARD_HOST` | Nombre para llegar al panel | `docker-compose.yml` |
| `LAN_CIDR`, `TS_CIDR` | Redes permitidas en el middleware `solo-privada` | `middlewares.yml` |

Cargar y comprobar:

```bash
# [servidor]
cd ~/nomad_server && source scripts/lib/entorno.sh
echo "${TRAEFIK_BIND_INTERNA}:${TRAEFIK_PUERTO_INTERNA} → ${DOCKER_RED_PROXY} / ${DOCKER_RED_SOCKET}"
```

> **`TRAEFIK_BIND_INTERNA` nunca debe ser `0.0.0.0`.** Eso publicaría el panel de administración en
> toda la red local. El script se niega a continuar si lo detecta; a mano, la comprobación es tuya:
>
> ```bash
> # [servidor]
> [ "${TRAEFIK_BIND_INTERNA}" = "0.0.0.0" ] \
>   && echo "PARA: expondrías el panel a toda la LAN" || echo "ok"
> ```

### 4.2 Variables que puede que tengas que ACTUALIZAR aquí

| Variable | Cuándo cambiarla | Cómo |
|---|---|---|
| `TRAEFIK_BIND_INTERNA` | Si empezaste con `127.0.0.1` y ahora quieres el panel accesible desde el móvil. **Exige `ip_nonlocal_bind` primero** (§ 3.3) | `./scripts/variables.sh --fijar TRAEFIK_BIND_INTERNA="$(tailscale ip -4)"` |
| `TRAEFIK_PUERTO_INTERNA` | Si usas la IP de Tailscale, puedes poner `80` y quitar el puerto de las direcciones | `./scripts/variables.sh --fijar TRAEFIK_PUERTO_INTERNA=80` |

Tras cambiar cualquiera de las dos:

```bash
# [servidor]
source scripts/lib/entorno.sh
cd ${DATOS_RAIZ}/traefik && docker compose up -d --force-recreate traefik
```

El `--force-recreate` es necesario: Docker no recrea un contenedor solo porque cambie una variable
que ya no está en su fichero compose renderizado.

### 4.3 Variables temporales de esta sesión

Ninguna, salvo el nombre del contenedor de prueba del paso 8, que va literal.

---

## 5. Procedimiento

### Paso 0 — Prepara la sesión

```bash
# [servidor]
cd ~/nomad_server
source scripts/lib/entorno.sh
```

Cuatro comprobaciones previas, todas de un segundo, que cubren los cuatro motivos por los que este
capítulo suele fallar:

```bash
# [servidor]
echo "1. redes:"    ; docker network inspect "${DOCKER_RED_PROXY}" "${DOCKER_RED_SOCKET}" --format '   {{.Name}} (internal={{.Internal}})'
echo "2. bind:"     ; ip -br addr | grep -q "${TRAEFIK_BIND_INTERNA}" && echo "   ${TRAEFIK_BIND_INTERNA} existe" || echo "   PARA: no existe"
echo "3. no 0.0.0.0:"; [ "${TRAEFIK_BIND_INTERNA}" != "0.0.0.0" ] && echo "   ok" || echo "   PARA: expondría el panel a la LAN"
echo "4. docker:"   ; docker ps >/dev/null 2>&1 && echo "   accesible sin sudo" || echo "   PARA: falta el grupo docker"
```

Criterio de aceptación: las cuatro líneas positivas. Este capítulo **no se ejecuta con `sudo`**: usa
tu usuario, que pertenece al grupo `docker` y es el dueño de `${DATOS_RAIZ}`.

### Paso 1 — Prepara el directorio

```bash
# [servidor]
mkdir -p ${DATOS_RAIZ}/traefik/config/dinamica
ls -ld ${DATOS_RAIZ}/traefik
```

Criterio de aceptación: el directorio existe bajo `${DATOS_RAIZ}` —no bajo `/`— y su propietario
eres tú. Si `DATOS_RAIZ` estuviera vacía, esto habría creado `/traefik`: bórralo y carga el entorno.

### Paso 2 — Configuración estática

Los tres archivos de configuración de Traefik salen de plantillas. Este es el comando que instala la
primera:

```bash
# [servidor]
nomad_plantilla compose/traefik/traefik.yml > ${DATOS_RAIZ}/traefik/config/traefik.yml
```

Y así se revisa antes de levantarlo:

```bash
# [servidor]
grep -nE '\$\{|^\s*(address|endpoint|network):' ${DATOS_RAIZ}/traefik/config/traefik.yml
```

Criterio de aceptación: aparecen `:80`, `:8080`, `tcp://socket-proxy:2375` y el nombre real de tu
red, **sin ningún `${…}` sin sustituir**.

El contenido completo está en `templates/compose/traefik/traefik.yml`. Los puntos clave:

```yaml
entryPoints:
  web:                      # tráfico público, NO publicado en el host
    address: ":80"
    http:
      middlewares:
        - seguridad@file
        - compresion@file
  interna:                  # panel y herramientas, publicado en dirección privada
    address: ":8080"

providers:
  docker:
    endpoint: "tcp://socket-proxy:2375"   # nunca el socket directo
    exposedByDefault: false               # nada se publica sin pedirlo
    network: "proxy"
  file:
    directory: "/etc/traefik/dinamica"
    watch: true

api:
  dashboard: true
  insecure: false
```

`exposedByDefault: false` merece un momento: sin él, **cualquier contenedor nuevo quedaría publicado
automáticamente**, incluidos los que arranques para una prueba rápida. Con él, solo se enruta lo que
lleva `traefik.enable=true`.

### Paso 3 — Middlewares

```bash
# [servidor]
nomad_plantilla compose/traefik/dinamica/middlewares.yml \
    > ${DATOS_RAIZ}/traefik/config/dinamica/middlewares.yml
```

El contenido está en `templates/compose/traefik/dinamica/middlewares.yml`. Este archivo se recarga
solo al guardarlo: no hace falta reiniciar Traefik.

Comprueba que las redes privadas del middleware `solo-privada` han quedado con tus valores. Es la
segunda barrera que protege el panel y las herramientas del capítulo 13:

```bash
# [servidor]
grep -A6 'solo-privada:' ${DATOS_RAIZ}/traefik/config/dinamica/middlewares.yml
```

Salida esperada, con los valores de ejemplo:

```
    solo-privada:
      ipAllowList:
        sourceRange:
          - "127.0.0.1/32"
          - "192.168.1.0/24"
          - "100.64.0.0/10"
          - "172.20.0.0/16"
```

Criterio de aceptación: cuatro rangos con direcciones reales. **Una lista vacía o con `${LAN_CIDR}`
literal haría que Traefik rechazara el archivo entero** —y con él todos los middlewares, incluidas
las cabeceras de seguridad— sin más aviso que una línea en su registro.

### Paso 4 — Fichero compose

```bash
# [servidor]
nomad_plantilla compose/traefik/docker-compose.yml > ${DATOS_RAIZ}/traefik/docker-compose.yml
```

El contenido está en `templates/compose/traefik/docker-compose.yml`. Fíjate en tres cosas:

1. El servicio `traefik` **no publica el puerto 80**.
2. El único `ports:` está atado a `${TRAEFIK_BIND_INTERNA}`.
3. `socket-proxy` está en una red `internal: true`, sin salida a internet.

Valida el fichero **antes** de levantarlo. `docker compose config` resuelve las variables, comprueba
la sintaxis y muestra el resultado final:

```bash
# [servidor]
cd ${DATOS_RAIZ}/traefik
docker compose config | grep -E 'published|name:|external'
```

Salida esperada, con los valores de ejemplo:

```
        published: "8080"
        host_ip: 127.0.0.1
    name: proxy
    external: true
    name: socket
    external: true
```

Criterio de aceptación: `host_ip` es tu dirección privada —**nunca `0.0.0.0`**— y las dos redes
aparecen con su nombre real y como externas.

### Paso 5 — Levanta

```bash
# [servidor]
cd ${DATOS_RAIZ}/traefik
docker compose up -d
docker compose ps
```

Criterio de aceptación: los dos contenedores en estado `running` y, tras unos segundos, `healthy`.

```bash
# [servidor]
docker compose logs traefik | tail -30
```

Busca líneas `Configuration loaded from file` y ninguna de nivel `ERR`.

### Paso 6 — Comprueba que no se ha expuesto nada

```bash
# [servidor]
docker ps --format 'table {{.Names}}\t{{.Ports}}'
sudo ss -tulpn | grep LISTEN
```

Criterio de aceptación: el único puerto publicado es `${TRAEFIK_BIND_INTERNA}:${TRAEFIK_PUERTO_INTERNA}`,
y en el host solo escuchan SSH y ese puerto en su dirección privada. **Nada en `0.0.0.0` salvo
SSH.**

### Paso 7 — Abre el panel

**Si `TRAEFIK_BIND_INTERNA` es `127.0.0.1`:**

```bash
# [cliente]
ssh -L 8080:127.0.0.1:8080 nomad
```

Y en el navegador: <http://localhost:8080/dashboard/>

**Si es la IP de Tailscale:**

```bash
# [servidor]
echo "http://${TRAEFIK_BIND_INTERNA}:${TRAEFIK_PUERTO_INTERNA}/dashboard/"
```

Copia esa URL en el navegador de cualquier dispositivo de tu tailnet, incluido el móvil. Si el
comando imprime `http://:8080/dashboard/`, el entorno no está cargado.

> La barra final de `/dashboard/` **es obligatoria**. Sin ella Traefik devuelve un 404 y parece que
> el panel no funciona. Es la confusión número uno con Traefik.

En el panel deberías ver el router `panel`, el punto de entrada `interna` y los middlewares
cargados.

### Paso 8 — Prueba de enrutado

Levanta un contenedor de prueba para comprobar el descubrimiento automático:

```bash
# [servidor]
docker run -d --name prueba-traefik \
    --network ${DOCKER_RED_PROXY} \
    --label traefik.enable=true \
    --label 'traefik.http.routers.prueba.rule=Host(`prueba.local`)' \
    --label traefik.http.routers.prueba.entrypoints=web \
    --label traefik.http.services.prueba.loadbalancer.server.port=80 \
    traefik/whoami:latest
```

Y comprueba desde otro contenedor de la misma red, ya que el puerto 80 no existe en el host:

```bash
# [servidor]
docker run --rm --network ${DOCKER_RED_PROXY} curlimages/curl:latest \
    -s -H 'Host: prueba.local' http://traefik/
```

Criterio de aceptación: responde con la información del contenedor `whoami` (`Hostname`, `IP`,
`RemoteAddr`…).

Comprueba también que las cabeceras de seguridad se están aplicando:

```bash
# [servidor]
docker run --rm --network ${DOCKER_RED_PROXY} curlimages/curl:latest \
    -s -I -H 'Host: prueba.local' http://traefik/ | grep -iE 'x-frame|x-content|referrer'
```

Criterio de aceptación: aparecen `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff` y
`Referrer-Policy`.

Limpia:

```bash
# [servidor]
docker rm -f prueba-traefik
```

---

## 6. Script asociado

### 6.1 Vía A — con el script

`scripts/10_traefik.sh` automatiza los pasos 1 a 6 y ejecuta la prueba del paso 8.

```bash
# [servidor] — SIN sudo
cd ~/nomad_server
./scripts/10_traefik.sh --help
./scripts/10_traefik.sh --check
./scripts/10_traefik.sh
```

> **Sin `sudo`.** Es la diferencia con los capítulos anteriores: este script opera con el grupo
> `docker` y escribe en `${DATOS_RAIZ}`, que pertenece a tu usuario. Ejecutarlo con `sudo` crearía
> los archivos como `root` y después no podrías editarlos.

| Opción | Para qué |
|---|---|
| `--sin-prueba` | Omite la prueba de enrutado del paso 8 |
| `-n, --check` | Muestra las diferencias y valida el compose, sin levantar nada |
| `-y, --si` | No pide confirmación |

Comportamiento destacable:

- **No requiere root**: opera con el grupo `docker` sobre `${DATOS_RAIZ}`.
- Comprueba que la red `${DOCKER_RED_PROXY}` existe antes de nada.
- **Rechaza `TRAEFIK_BIND_INTERNA=0.0.0.0`**, que expondría el panel a toda la red.
- Si la dirección elegida es una IP de Tailscale, comprueba que existe en el sistema: Docker se
  niega a arrancar si intenta atarse a una dirección inexistente.
- Ejecuta la prueba de enrutado de extremo a extremo y falla si no responde.
- Comprueba al terminar que ningún contenedor publica en `0.0.0.0`.

En modo `--check` muestra las diferencias de los tres archivos de configuración y valida el fichero
compose con `docker compose config`, sin levantar nada.

### 6.2 Correspondencia entre el script y los pasos manuales

| Paso de la sección 5 | ¿Lo hace el script? | Nota |
|---|---|---|
| 0 — comprobaciones previas | Sí | Las cuatro: redes, dirección, `0.0.0.0` y grupo `docker` |
| 1 — directorio | Sí | |
| 2 — `traefik.yml` | Sí | Desde `templates/compose/traefik/traefik.yml` |
| 3 — `middlewares.yml` | Sí | Desde `templates/compose/traefik/dinamica/middlewares.yml` |
| 4 — `docker-compose.yml` | Sí | Y lo valida con `docker compose config` |
| 5 — levantar | Sí | Espera a que los contenedores estén sanos |
| 6 — comprobar que no se expone nada | Sí | Falla si algo quedó en `0.0.0.0` |
| 7 — abrir el panel | **No** | Es una comprobación visual |
| 8 — prueba de enrutado | Sí | Se omite con `--sin-prueba` |

### 6.3 Si prefieres la vía manual

Lo que asumes:

- [ ] Renderizar las tres plantillas con `nomad_plantilla` (o sustituir a mano cada `${…}`).
- [ ] Comprobar que ningún archivo ha quedado con variables sin sustituir, en especial
      `middlewares.yml`: un YAML inválido hace que Traefik **ignore el archivo entero**, y con él
      las cabeceras de seguridad, sin dar más señal que una línea en su registro.
- [ ] `docker compose config` antes de `docker compose up -d`.
- [ ] La comprobación de que nada quedó publicado en `0.0.0.0` (paso 6).

Comprobación conjunta de lo anterior:

```bash
# [servidor]
grep -rn '\${' ${DATOS_RAIZ}/traefik/ 2>/dev/null && echo "REVISAR" || echo "CORRECTO"
```

Criterio de aceptación: `CORRECTO`.

---

## 7. Validación

```bash
# [servidor]
cd ${DATOS_RAIZ}/traefik && docker compose ps
```

Criterio de aceptación: `traefik` y `socket-proxy` en estado `running (healthy)`.

```bash
# [servidor] — nada escuchando en TODAS las interfaces salvo SSH
#
# Se mira la columna de la dirección LOCAL (la quinta), no la línea entera:
# 'ss' imprime '0.0.0.0:*' en la columna del PAR REMOTO de todo socket en
# escucha, así que un grep sobre la línea casa siempre y el criterio nunca
# se cumpliría.
ss -tulnH | awk '{print $5}' | grep -E '^(0\.0\.0\.0|\*|\[::\]):' | grep -v ':22$'
```

Criterio de aceptación: aparte de SSH, lo único que debe salir es `0.0.0.0:41641` y `[::]:41641`
—`tailscaled`, que necesita escuchar ahí para las conexiones directas y tiene su regla en el
cortafuegos desde el capítulo [06](06_red_y_firewall.md)—. Escuchar en `127.0.0.1` o en la IP de
Tailscale es normal y ni siquiera aparece en esta lista.

Y lo que de verdad determina si algo está expuesto no es dónde escucha, sino qué abre el
cortafuegos (capítulo [07](07_endurecimiento_del_sistema.md) § 7):

```bash
# [servidor]
sudo nft list chain inet nomad_filter entrada | grep -E 'dport|policy'
```

```bash
# [servidor] — el puerto 80 de Traefik no existe en el host
sudo ss -tlnp | grep -c ':80 ' || echo "0 (correcto)"
```

Criterio de aceptación: `0`.

```bash
# [servidor] — Traefik responde a su comprobación de salud
docker exec traefik traefik healthcheck --ping
```

Criterio de aceptación: `OK: http://:8080/ping`.

```bash
# [servidor] — el intermediario del socket permite consultar contenedores
docker exec traefik wget -qO- http://socket-proxy:2375/containers/json | head -c 100
```

Criterio de aceptación: devuelve JSON.

```bash
# [servidor] — pero NO permite crear contenedores
docker exec traefik wget -qO- --post-data='{}' \
    http://socket-proxy:2375/containers/create 2>&1 | head -2
```

Criterio de aceptación: responde `403 Forbidden`. **Esta es la comprobación que demuestra que el
intermediario está haciendo su trabajo.** Si devolviera otra cosa, revisa las variables de entorno
de `socket-proxy`.

```bash
# [servidor] — los middlewares están cargados
docker exec traefik wget -qO- http://localhost:8080/api/http/middlewares \
    | jq -r '.[].name' 2>/dev/null | sort
```

Criterio de aceptación: aparecen `seguridad@file`, `compresion@file`, `solo-privada@file` y las
cadenas.

```bash
# [servidor] — la red del intermediario no tiene salida a internet
docker network inspect ${DOCKER_RED_SOCKET} --format '{{.Internal}}'
```

Criterio de aceptación: `true`.

```bash
# [servidor] — ningún archivo de configuración quedó con variables sin sustituir
grep -rn '\${' ${DATOS_RAIZ}/traefik/ 2>/dev/null && echo "REVISAR" || echo "CORRECTO"
```

Criterio de aceptación: `CORRECTO`.

```bash
# [servidor] — el middleware de red privada tiene rangos reales
docker exec traefik wget -qO- http://localhost:8080/api/http/middlewares 2>/dev/null \
    | grep -o '"sourceRange":\[[^]]*\]'
```

Criterio de aceptación: aparecen tus rangos (`192.168.…`, `100.64.…`), no una lista vacía.

**Prueba de reinicio:** `sudo reboot` y comprobar que ambos contenedores vuelven solos y el panel
responde.

---

## 8. Reversión

```bash
# [servidor]
cd ${DATOS_RAIZ}/traefik
docker compose down
```

```bash
# [servidor] — eliminar también la configuración
docker compose down -v
cd ~ && rm -rf ${DATOS_RAIZ}/traefik
```

La red `${DOCKER_RED_PROXY}` **no se borra** con `docker compose down` porque está declarada como
externa. Es deliberado: otros proyectos dependen de ella.

**Para volver atrás solo un cambio de configuración:** los archivos que escribe el script tienen
copia en `<archivo>.bak-<fecha>`. Restaura y reinicia:

```bash
# [servidor]
cd ${DATOS_RAIZ}/traefik
cp config/traefik.yml.bak-* config/traefik.yml
docker compose restart traefik
```

---

## 9. Errores frecuentes

| Síntoma | Causa probable | Solución | Documentación |
|---|---|---|---|
| El panel devuelve 404 | Falta la barra final en `/dashboard/` | Usa `http://…/dashboard/` con barra | [Traefik — Dashboard](https://doc.traefik.io/traefik/operations/dashboard/) |
| Traefik no arranca: «cannot assign requested address» | `TRAEFIK_BIND_INTERNA` (o el acceso por tailnet) apunta a la IP de Tailscale, y en el arranque Docker gana la carrera a `tailscaled`. **No se reintenta**: `unless-stopped` no cubre los fallos al montar la red, así que el sitio público queda en `502` hasta que alguien lo levante | Pon `net.ipv4.ip_nonlocal_bind=1` o vuelve a `127.0.0.1` — § 3.3 |
| Traefik no ve ningún contenedor | El intermediario del socket no responde, o falta `traefik.enable=true` | `docker logs socket-proxy` y `docker exec traefik wget -qO- http://socket-proxy:2375/containers/json` | § 3.2 |
| «Gateway Timeout» al llegar a un proyecto | El contenedor no está en la red `${DOCKER_RED_PROXY}`, o el puerto de la etiqueta es incorrecto | `docker network inspect ${DOCKER_RED_PROXY}` y revisa `loadbalancer.server.port` | [Traefik — Docker](https://doc.traefik.io/traefik/providers/docker/) |
| Un contenedor aparece publicado sin querer | `exposedByDefault` no está en `false` | Revisa la configuración estática (§ 3.2, paso 2) | [Traefik — Docker](https://doc.traefik.io/traefik/providers/docker/) |
| Los registros muestran la IP del túnel, no la del visitante | Falta `forwardedHeaders.trustedIPs` | Añade `${DOCKER_RED_PROXY_SUBRED}` en el punto de entrada `web` | [Traefik — EntryPoints](https://doc.traefik.io/traefik/routing/entrypoints/) |
| Un cambio en `middlewares.yml` no se aplica | Error de sintaxis YAML: Traefik ignora el archivo entero | `docker logs traefik \| grep -i error`. Valida el YAML antes de guardar | [Traefik — Proveedor de archivo](https://doc.traefik.io/traefik/providers/file/) |
| El navegador insiste en HTTPS en un dominio de pruebas | HSTS quedó grabado con un año de duración | Borra la política HSTS del navegador. Por eso `includeSubDomains` está desactivado (§ 3.4) | [MDN — HSTS](https://developer.mozilla.org/docs/Web/HTTP/Headers/Strict-Transport-Security) |
| Tras `docker compose pull` Traefik no arranca | Se usaba `latest` y llegó una versión mayor | Fija la línea menor (`v3.7`) y lee las notas antes de subir | § 3.6 |
| `socket-proxy` responde 403 a todo | Falta `CONTAINERS: 1` entre sus variables de entorno | Revisa el fichero compose | [docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy) |
| El panel es accesible desde toda la LAN | `TRAEFIK_BIND_INTERNA` está en `0.0.0.0` | Cámbialo a `127.0.0.1` o a la IP de Tailscale y recrea el contenedor | § 3.3 |
| Dos routers con el mismo nombre | Dos proyectos usan la misma etiqueta `routers.<nombre>` | Usa nombres únicos por proyecto | [Traefik — Routers](https://doc.traefik.io/traefik/routing/routers/) |
| Los middlewares no aparecen en el panel | `middlewares.yml` tiene YAML inválido, a menudo por una variable sin sustituir | `docker logs traefik \| grep -i error` y revisa el archivo | § 5 paso 3 |
| Las cabeceras de seguridad no llegan a las respuestas | Lo mismo: Traefik ignoró el archivo de middlewares entero | Ídem | § 5 paso 3 |
| Se creó un directorio `/traefik` en la raíz | `${DATOS_RAIZ}` estaba vacía al ejecutar el paso 1 | Bórralo, carga el entorno y repite | § 5 paso 1 |
| Los archivos de `${DATOS_RAIZ}/traefik` pertenecen a root y no puedo editarlos | Se ejecutó el script con `sudo` | `sudo chown -R ${ADMIN_USUARIO}: ${DATOS_RAIZ}/traefik` | § 6.1 |
| Cambié `TRAEFIK_BIND_INTERNA` y el panel sigue donde estaba | El contenedor no se recreó | `docker compose up -d --force-recreate traefik` | § 4.2 |
| Un servicio interno carga la página pero sus llamadas a `/api/…` dan 404 | El router del panel incluye `PathPrefix(/api)` sin atar a un host y gana por longitud de regla | Añade `traefik.http.routers.panel.priority=1` y vuelve a aplicar el capítulo 10 | § 3.4 |
| Llamo a un servicio interno por IP y responde el panel de Traefik | Sin nombre de host no casa ningún `Host(…)`, y el panel recoge `/api` y `/dashboard` | Llámalo por su nombre, con su entrada en `/etc/hosts` | § 3.4 |
| «cannot assign requested address» tras reiniciar | Traefik arrancó antes que Tailscale y la IP aún no existía | `docker compose up -d` de nuevo, o usa `127.0.0.1` | Capítulo [08](08_tailscale.md) |

---

## 10. Referencias

- [Traefik Proxy v3 — Documentación](https://doc.traefik.io/traefik/)
- [Traefik — Proveedor de Docker](https://doc.traefik.io/traefik/providers/docker/)
- [Traefik — Routers y reglas](https://doc.traefik.io/traefik/routing/routers/)
- [Traefik — Middlewares HTTP](https://doc.traefik.io/traefik/middlewares/http/overview/)
- [Traefik — EntryPoints](https://doc.traefik.io/traefik/routing/entrypoints/)
- [Tecnativa — docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy)
- [Docker — Seguridad del socket](https://docs.docker.com/engine/security/#docker-daemon-attack-surface)
- [MDN — Cabeceras de seguridad HTTP](https://developer.mozilla.org/docs/Web/HTTP/Headers)
- [templates/README.md](../templates/README.md) — las tres plantillas de Traefik
- Anexo [98 — Variables, entorno y sesiones](98_variables_y_entorno.md) § 4.3, sobre renderizar plantillas

---

**Anterior:** [09 — Docker](09_docker.md) · **Siguiente:** [11 — Cloudflared y dominio](11_cloudflared_y_dominio.md)
