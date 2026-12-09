# 19 — Sincronización entre workstations

> El servidor como puente siempre encendido entre tus equipos de trabajo: guarda lo que sincronizan
> sin poder leerlo y recibe una copia de cada `git push`.

---

## 1. Objetivo

Al terminar, el servidor tendrá:

- **Syncthing** en un contenedor, escuchando **solo** en la IP de Tailscale, que recibe las carpetas
  de las workstations **cifradas** (dispositivo *no confiable*) y se las reparte entre sí. Las dos
  workstations no necesitan coincidir encendidas.
- Un directorio de **repositorios git desnudos** (`${GIT_REPOS_DIR}`), segundo destino de los `git push`.
- Ambos dentro de `${DATOS_RAIZ}`, así que el respaldo del capítulo 14 los recoge sin cambios.

El lado de las workstations (qué carpetas, ignores, comando diario) vive en el repositorio
`nomad_workstation`, en `docs/SYNC.md`.

---

## 2. Requisitos previos

**Capítulos previos:** [08 — Tailscale](08_tailscale.md) (`TS_IP` rellena), [09 — Docker](09_docker.md)
(tu usuario en el grupo `docker`) y [14 — Respaldos](14_respaldos_restic.md).

**Necesitas a mano:**

- El ID de dispositivo de cada workstation: `syncthing device-id` en ella.
- Su clave pública SSH en `~/.ssh/authorized_keys` del administrador (capítulo 05), para los repos git.

**Preparar la sesión.**

```bash
# [servidor]
cd ~/nomad_server
source scripts/lib/entorno.sh
echo "ts=${TS_IP} imagen=${SYNC_IMAGEN} puerto=${SYNC_PUERTO} gui=${SYNC_GUI} git=${GIT_REPOS_DIR}"
```

Criterio de aceptación: ningún valor vacío.

---

## 3. Decisiones y por qué

### 3.1 Syncthing y no Nextcloud, Seafile o rsync

| Opción | Por qué no |
|---|---|
| Nextcloud / Seafile | Una aplicación web con base de datos que mantener para algo que no necesita interfaz. |
| `rsync` programado | Unidireccional y sin resolución de conflictos: con dos equipos activos, uno pisa al otro. |
| Solo git | No sirve para documentos, imágenes ni el estado de las aplicaciones. |

Syncthing es bidireccional, funciona sin servidor central y ya se usa con el móvil. Aquí el servidor
es un nodo más, el único que está siempre encendido.

### 3.2 Dispositivo no confiable (*untrusted*)

El disco del servidor **no va cifrado** (capítulo 00 § 3.3). Las workstations comparten cada carpeta
con el servidor dándole una contraseña que se queda en ellas. El servidor guarda nombres y contenidos
cifrados (`*.syncthing-enc`) y puede reenviarlos a otra workstation con esa misma contraseña, que los
descifra. Un robo del servidor o de su respaldo no expone nada.

Consecuencia: **el servidor no puede restaurar en claro**. Para recuperar datos desde el respaldo,
restaura `datos/` y conecta una workstation con la contraseña de carpetas.

### 3.3 Red del host y solo Tailscale

`network_mode: host` en lugar de publicar puertos:

- El protocolo escucha en `${TS_IP}:${SYNC_PUERTO}`. El cortafuegos del capítulo 06 ya acepta todo
  lo que entra por `tailscale0`, así que **no hay regla nueva**.
- Publicar con Docker en `${TS_IP}` haría que el contenedor no arrancara si Tailscale aún no levantó
  la interfaz. Syncthing, en cambio, reintenta el socket.
- La interfaz web queda en `${SYNC_GUI}` (loopback). Se llega con un túnel SSH, nunca por Traefik ni
  Cloudflare.

Se apagan el descubrimiento global y local, los relés y NAT: las direcciones se conocen y nada sale
hacia los servidores públicos de Syncthing.

### 3.4 Repositorios desnudos por SSH, sin Gitea ni Forgejo

Los remotos `ssh://<servidor>${GIT_REPOS_DIR}/<repo>.git` no necesitan contenedor, base de datos ni
cuentas: los protege el mismo SSH con llaves del capítulo 05. GitHub sigue siendo el origen. El
servidor es la copia propia, independiente de la facturación o de la disponibilidad de GitHub, y aloja
los repos que no tienen remoto.

---

## 4. Variables usadas

### 4.1 De `config/servidor.env`

| Variable | Uso | Dónde acaba |
|---|---|---|
| `SYNC_IMAGEN` | Imagen de Syncthing con versión fija | `docker-compose.yml` |
| `SYNC_PUERTO` | Puerto del protocolo | Opciones de Syncthing (API) |
| `SYNC_GUI` | Interfaz web y API REST, en la loopback | `STGUIADDRESS` del compose |
| `SYNC_PUID`, `SYNC_PGID` | Dueño de los datos (el administrador) | `PUID`/`PGID` del compose |
| `GIT_REPOS_DIR` | Directorio de los repos desnudos | Rutas de los remotos `nomad` |
| `TS_IP` | Única dirección donde escucha el protocolo | Opciones de Syncthing (API) |
| `DATOS_RAIZ` | Raíz de `sincronizacion/` | Volumen del compose |

```bash
# [servidor]
scripts/variables.sh --fijar SYNC_PUID="$(id -u)"
scripts/variables.sh --fijar SYNC_PGID="$(id -g)"
```

### 4.2 Valores que viven solo en Syncthing

| Valor | Dónde vive |
|---|---|
| Claves del dispositivo (su ID) | `${DATOS_RAIZ}/sincronizacion/datos/config/` |
| Workstations dadas de alta y carpetas aceptadas | `config.xml` en ese mismo directorio |
| Contraseña de las carpetas | **En ninguna parte del servidor.** Está en las workstations y en tu gestor de contraseñas |

---

## 5. Procedimiento

### Paso 1 — Directorios y compose

```bash
# [servidor] — SIN sudo
mkdir -p ${DATOS_RAIZ}/sincronizacion/datos ${GIT_REPOS_DIR}
nomad_plantilla compose/sincronizacion/docker-compose.yml \
    > ${DATOS_RAIZ}/sincronizacion/docker-compose.yml
grep -n '^[^#]*\${' ${DATOS_RAIZ}/sincronizacion/docker-compose.yml && echo REVISAR || echo CORRECTO
```

### Paso 2 — Levantar Syncthing

```bash
# [servidor]
cd ${DATOS_RAIZ}/sincronizacion && docker compose up -d
docker inspect syncthing --format '{{.State.Health.Status}}'
```

Criterio de aceptación: `healthy` (tarda unos 10 s).

### Paso 3 — Opciones de red por la API

```bash
# [servidor]
CLAVE=$(sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' ${DATOS_RAIZ}/sincronizacion/datos/config/config.xml)
curl -fsS -X PATCH -H "X-API-Key: ${CLAVE}" http://${SYNC_GUI}/rest/config/options -d "{
  \"listenAddresses\": [\"tcp://${TS_IP}:${SYNC_PUERTO}\"],
  \"globalAnnounceEnabled\": false, \"localAnnounceEnabled\": false,
  \"relaysEnabled\": false, \"natEnabled\": false,
  \"urAccepted\": -1, \"crashReportingEnabled\": false, \"startBrowser\": false }"
curl -fsS -X PATCH -H "X-API-Key: ${CLAVE}" http://${SYNC_GUI}/rest/config/defaults/folder \
    -d '{"path":"/var/syncthing/carpetas"}'
```

El socket por defecto (`*:22000`) se cierra unos segundos **después**, no en el momento.

### Paso 4 — Dar de alta una workstation

```bash
# [servidor]
./scripts/19_sincronizacion.sh --dispositivo Nomad=XXXXXXX-XXXXXXX-XXXXXXX-XXXXXXX-XXXXXXX-XXXXXXX-XXXXXXX-XXXXXXX
```

Se da de alta con `autoAcceptFolders`: cada carpeta que la workstation comparta con contraseña
aparece sola como `receiveencrypted`. Normalmente no hace falta ejecutarlo a mano: el módulo
`85-sync.sh` de `nomad_workstation` lo invoca por SSH.

### Paso 5 — ID del servidor para las workstations

```bash
# [servidor]
./scripts/19_sincronizacion.sh --id
```

Va en `system/sync/servidor.env` de `nomad_workstation`. No es un secreto: identifica, no autoriza.

---

## 6. Script asociado

### 6.1 Vía A — con el script

`scripts/19_sincronizacion.sh` hace los pasos 1 a 4 y comprueba la exposición.

```bash
# [servidor] — SIN sudo
cd ~/nomad_server
./scripts/19_sincronizacion.sh --help
./scripts/19_sincronizacion.sh --check
./scripts/19_sincronizacion.sh [--dispositivo NOMBRE=ID]...
```

Comportamiento destacable:

- Idempotente: compara las opciones y los dispositivos con la API antes de escribir. Una segunda
  ejecución termina en «El sistema ya estaba en el estado deseado».
- Espera hasta 30 s a que Syncthing cierre el socket por defecto antes de juzgar la exposición.

### 6.2 Vía B — a mano

Los pasos 1 a 4 de la sección 5, en ese orden.

---

## 7. Validación

```bash
# [servidor]
docker inspect syncthing --format '{{.State.Health.Status}}'      # healthy
ss -Hltn 'sport = :22000'                                         # solo ${TS_IP}:22000
ss -Hltn 'sport = :8384'                                          # solo 127.0.0.1:8384
ls "${DATOS_RAIZ}/sincronizacion/datos/carpetas/"*/ | head        # *.syncthing-enc: cifrado
```

Desde una workstation con el módulo `sync` aplicado:

```bash
# [workstation]
nomad-sync status          # «conectado» y cada carpeta al 100 % en el servidor
git -C ~/Proyectos/Personal/nomad_workstation ls-remote nomad HEAD   # coincide con GitHub
```

**Criterio de aceptación:**

1. Con la segunda workstation **apagada**, un archivo creado en la primera llega al servidor. Al
   encender la segunda, le llega a ella.
2. En `carpetas/` no aparece ningún nombre de archivo legible.
3. `restic snapshots` del día siguiente incluye `${DATOS_RAIZ}/sincronizacion` y `${GIT_REPOS_DIR}`.

---

## 8. Reversión

```bash
# [servidor] — parar Syncthing (los datos se conservan)
cd ${DATOS_RAIZ}/sincronizacion && docker compose down
```

```bash
# [servidor] — eliminarlo todo, incluidos los datos cifrados y los repos desnudos
cd ${DATOS_RAIZ}/sincronizacion && docker compose down
rm -rf ${DATOS_RAIZ}/sincronizacion ${GIT_REPOS_DIR}
```

En las workstations, quita el servidor de cada carpeta (o ejecuta `git remote remove nomad` y
`git remote set-url --delete --push origin <url-nomad>` en cada repo). Los datos de las
workstations no se tocan.

---

## 9. Errores frecuentes

| Síntoma | Causa probable | Solución | Documentación |
|---|---|---|---|
| Carpeta nueva atascada: `pull: no such file` o `file is invalid` en `docker logs syncthing` | Syncthing 2.1.7 no sirve los bloques cifrados de una carpeta compartida en caliente hasta que se rehace la conexión | `docker restart syncthing`, o pausar y reanudar el dispositivo en la workstation (`85-sync.sh` ya lo hace) | `nomad_workstation/docs/SYNC.md` |
| `El puerto 22000 escucha en: … *:22000` | Primer arranque: el socket por defecto aún no se cerró | Vuelve a ejecutar el script. Ahora espera a que se asiente | § 6.1 |
| La workstation no conecta | Tailscale caído en alguno de los dos extremos, o dirección mal escrita | `tailscale status`. La dirección debe ser `tcp://${TS_IP}:${SYNC_PUERTO}` | Capítulo [08](08_tailscale.md) |
| `Syncthing aún no se ha iniciado` con `--id` | No existe `config.xml` todavía | Ejecuta antes el script sin `--id` | § 5 paso 2 |
| `Dispositivo mal formado` | El ID no tiene 8 bloques de 7 caracteres | Cópialo de `syncthing device-id` | § 5 paso 4 |
| Permiso denegado en `datos/` | `SYNC_PUID`/`SYNC_PGID` no son los del administrador | Corrige las variables, `chown -R` y vuelve a ejecutar | § 4.1 |
| `git push` a GitHub va bien pero falla el segundo destino | Sin SSH al servidor (llave no cargada o Tailscale caído) | `ssh-add`. GitHub ya recibió el push; repítelo cuando vuelva el servidor | § 3.4 |

---

## 10. Referencias

- Syncthing — [dispositivos no confiables (cifrado)](https://docs.syncthing.net/users/untrusted.html)
- Syncthing — [API REST de configuración](https://docs.syncthing.net/rest/config.html)
- Syncthing — [imagen Docker oficial](https://github.com/syncthing/syncthing/blob/main/README-Docker.md)
- Git — [git-init --bare y protocolo SSH](https://git-scm.com/book/en/v2/Git-on-the-Server-Getting-Git-on-a-Server)
- Capítulos relacionados: [06](06_red_y_firewall.md), [08](08_tailscale.md), [14](14_respaldos_restic.md)
