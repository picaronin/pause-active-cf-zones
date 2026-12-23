# Pausar/reanudar zonas de Cloudflare

---

**Motivo:**

Los fines de semana en España se emiten partidos de futbol de la liga profesional (Laliga).\
**Por orden judicial** las operadoras españolas (Movistar, Vodafone, Orange, Digi, etc.) aplican bloqueos masivos de direcciones IP de Cloudflare para combatir la piratería de LaLiga. 

Estos bloqueos dejan a miles de webs bloqueadas dejandolas inaccesibles mientras se emiten los partidos de futbol, por lo que todos los usuarios en España que intenten entrar a estas webs desde fibra o datos móviles de una operadora nacional se quedan sin acceso temporalmente.

---

**Objetivo:**

Proporcionar una herramienta para que los administradores de servidores, puedan **pausar** las zonas de sus dominios en Cloudflare, de forma desatendida, mientras las ips de Cloudflare estan bloqueadas.

De esta forma las webs seguiran siendo accesibles, pero teniendo en cuenta, que mientras se emita futbol, **_las IPs del servidor quedaran expuestas._**

Una vez que los bloqueos desaparezcan, el script volverá a **activar** las zonas que puso en pausa.

---

**Requisitos:**

1. Servidor bajo entorno `Linux` _(Chequeado con usuario `root` en Debian 12)_
2. Acceso con poderes root o sudo al servidor mediante `SSH` (PuTTy).
3. Requerido: `bash, curl, jq, python3, flock, mktemp, date.`
4. Obtener el `CF_API_TOKEN` y los `CF_ZONES` de/los dominio/s en el panel de control de Cloudflare.
4. El script `(pause-active-cf-zones.sh)` debe de correr mediante `cron`.
4. El listado de IPs bloqueadas en Cloudflare se obtiene en tiempo real desde [https://hayahora.futbol/](https://hayahora.futbol/)

# Modo de Simulación 
`DRY_RUN="true"` modo simulacion.\
`DRY_RUN="false"` modo producción.

Para realizar pruebas, se puede añadir de forma local un archivo `txt` con ips en `LOCAL_BLOCKED_FILE` (opcional) para que solo cuando `DRY_RUN="true"` y el archivo local exista (y no sea un symlink), el script use ese archivo en lugar de descargar `MONITOR_URL`.\
Si `DRY_RUN="false"` o el archivo no existe, seguirá descargando desde `MONITOR_URL`.

# Variables

```bash
Variables obligatorias:
    CF_API_TOKEN  Token API de Cloudflare con Zone:Read y Zone:Edit (Zone Write)
    CF_ZONES      Lista de zonas (separadas por coma, espacio o salto de línea),
                  p. ej. "z1,z2,z3,z4" o "ejemplo.com:z1,otro.es:z2"
                  (Compatible con CF_ZONE_ID para una sola zona)

  Variables opcionales:
    MONITOR_URL         URL del listado de IP bloqueadas
    LOCAL_BLOCKED_FILE  Archivo local de IP/CIDR; solo se usa si DRY_RUN=true y existe
    STATE_DIR           Directorio de estados persistentes por zona
    LOG_FILE            Archivo de registro
    DRY_RUN             true (predeterminado) o false
    COOLDOWN_MINUTES    Minutos mínimos antes de reanudar
    DOH_ENDPOINT        Endpoint DNS-over-HTTPS
    MAX_ZONES           Límite de zonas (predeterminado: 4; 0 = sin límite)
    IPV4_PREFIX         Prefijo IPv4 para coincidencia Anycast (predeterminado: 24)
    IPV6_PREFIX         Prefijo IPv6 para coincidencia Anycast (predeterminado: 64)
    VERIFY_ATTEMPTS     Reintentos de verificación tras PATCH (predeterminado: 5)
    VERIFY_DELAY        Segundos entre reintentos de verificación (predeterminado: 3)
```

### 1. Crear el archivo de entorno protegido (Ejemplo de prueba)
Todas las variables son configurables desde un archivo env
```bash
sudo mkdir -p /etc/pause-active-cf-zones
sudo tee /etc/pause-active-cf-zones/env >/dev/null <<'EOF'
CF_API_TOKEN="token_con_zone_read_y_zone_edit"
CF_ZONES="dominio1.com:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,dominio2.com:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb,dominio3.com:cccccccccccccccccccccccccccccccc,dominio4.com:dddddddddddddddddddddddddddddddd"
DRY_RUN="true"
COOLDOWN_MINUTES="15"
IPV4_PREFIX="24"
IPV6_PREFIX="64"
STATE_DIR="/var/lib/pause-active-cf-zones"
LOG_FILE="/var/log/pause-active-cf-zones.log"
EOF

sudo chown root:root /etc/pause-active-cf-zones/env
sudo chmod 600 /etc/pause-active-cf-zones/env
```

### 2. Añadir la tarea a `crontab`

Segun el usuario a utilizar (`sudo crontab -e` o `crontab -e`)\
_Importante: Definir un `PATH` explícito para que `cron` encuentre `jq, python3, curl y flock`._

```cron
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Cada 5 minutos
*/5 * * * * set -a && . /etc/pause-active-cf-zones/env && set +a && /usr/local/bin/pause-active-cf-zones.sh >/dev/null 2>&1
```

* Si **no** se ejecuta `cron` como `root` (por ejemplo, con un usuario de servicio), hacer que ese usuario sea el propietario del archivo (`chown usuario:grupo`) y mantener `chmod 600`.
* Evitar poner `LOCAL_BLOCKED_FILE` en el archivo definitivo de producción si solo se quiere para pruebas puntuales.

* Ejecución desde consola idéntica a `cron`:
  ```bash
  sudo env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'set -a && . /etc/pause-active-cf-zones/env && set +a && exec /usr/local/bin/pause-active-cf-zones.sh'
  ```
  
# Rotacion del archivo de log 

Para evitar que `/var/log/pause-active-cf-zones.log` crezca sin límite, como `root` configurar **`logrotate`** (rotación diaria o por tamaño, compresión y retención limitada).

### 1. Configurar `logrotate` para `/var/log/pause-active-cf-zones.log`

```bash
cat <<'EOF' > /etc/logrotate.d/pause-active-cf-zones
/var/log/pause-active-cf-zones.log {
    daily
    rotate 14
    maxsize 20M
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0600 root root
}
EOF
```

* **`daily` + `maxsize 20M`**: rota cada día o antes si supera 20 MB.
* **`rotate 14`**: conserva como máximo 14 archivos rotados.
* **`copytruncate`**: copia el contenido y trunca el archivo en sitio, evitando que una ejecución activa de `cron` escriba en un descriptor antiguo tras rotar.
* **`notifempty` / `missingok`**: no rota si está vacío ni falla si aún no existe.

### 2. Verificar la configuración

```bash
logrotate -d /etc/logrotate.d/pause-active-cf-zones
```

*Verification:* Revisa la salida en modo simulación (`-d`) para confirmar que no hay errores de sintaxis y que apunta a `/var/log/pause-active-cf-zones.log`.

Para forzar una rotación inmediata de prueba.
```bash
logrotate -f /etc/logrotate.d/pause-active-cf-zones
```
## License
[GNU General Public License v2](http://opensource.org/licenses/GPL-2.0)
