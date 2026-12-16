# Servicio SonarQube

Este servicio ejecuta SonarQube Community Build fijado en la versión `26.12.0.136340-community`, con PostgreSQL `16.15-alpine` como base de datos. Sigue la convención del repositorio: una carpeta por servicio con `docker-compose.yml`, `.env.example` y scripts numerados.

## Arranque rápido

```bash
bash 00_init.sh
bash 02_launch_sonarqube.sh
```

`00_init.sh` crea `.env` a partir de `.env.example` solo si `.env` no existe, así que una configuración local previa no se sobrescribe. La primera ejecución de `up` construye la imagen local desde el `Dockerfile` de forma automática; si edita el `Dockerfile`, reconstruya con `docker compose build`.

En Windows sin bash disponible, ejecute los pasos equivalentes a mano:

```powershell
Copy-Item .env.example .env   # solo si .env no existe
docker compose up sonarqube -d
```

## Requisitos previos

- `vm.max_map_count=262144` en el host (lo exige el Elasticsearch embebido). El valor se pierde al reiniciar la máquina virtual de Docker en algunos equipos, así que compruébelo antes de levantar el stack.

  Docker Desktop en Windows:

  ```bash
  wsl -d docker-desktop -e sysctl -w vm.max_map_count=262144
  ```

  Si ese comando falla en versiones recientes de Docker Desktop, use un contenedor privilegiado. El sysctl es global del kernel de la VM y todos los contenedores comparten ese kernel:

  ```bash
  docker run --rm --privileged alpine sysctl -w vm.max_map_count=262144
  ```

  Para comprobar el valor actual, en cualquier equipo:

  ```bash
  docker run --rm alpine sysctl vm.max_map_count
  ```

  Linux (temporal):

  ```bash
  sudo sysctl -w vm.max_map_count=262144
  ```

  Linux (persistente, en `/etc/sysctl.d/99-sonarqube.conf`):

  ```bash
  vm.max_map_count=262144
  ```

- Asigne unos 4 GB de RAM a la máquina virtual de Docker. SonarQube más PostgreSQL necesitan ese margen para arrancar con fiabilidad.
- Cambie `SONAR_DB_PASSWORD` en `.env` antes del primer arranque. El valor de ejemplo `P@ssword123` es un marcador de posición, no una contraseña real.

## Primeros pasos en la interfaz (una sola vez)

1. Abra `http://localhost:9000` e inicie sesión con `admin` / `admin`. El sistema le exige cambiar la contraseña en el primer inicio de sesión.
2. Cree un token de usuario en My Account > Security > Generate Tokens. El token autentica el escáner contra el servidor: es uno por usuario y sirve para todos sus proyectos. Tráteselo como una contraseña: no lo comparta ni lo suba al repositorio.
3. Cree un proyecto por repositorio en Projects > Create new project > Manually, con una clave única (por ejemplo `clacreditos`).

## Cómo analizar un repositorio

El análisis es de empuje: un escáner corre sobre una copia local del código y sube el reporte al servidor; el servidor nunca va a buscar el código. El escáner lee los archivos tal como están en el directorio de trabajo, cambios sin commitear incluidos. Escanee una copia limpia y actualizada del estado que quiera registrar.

Ramas: en Community Build cada análisis queda registrado contra la rama principal del proyecto. Los parámetros `sonar.branch.name` y `sonar.pullrequest.*` se rechazan en esta edición y el análisis falla con "Developer Edition or above is required", así que no los pase. Cada análisis reemplaza la instantánea de la rama principal; escanee la rama por defecto salvo que quiera registrar deliberadamente otro estado.

### Python (3.11 o superior)

El escáner es el SonarScanner CLI. Se instala localmente: no requiere Docker ni permisos de administrador, y trae su propio JRE (no hay que instalar Java).

#### Instalar el escáner (una vez por máquina)

1. Descargue el zip de su sistema desde la documentación oficial, que tiene los enlaces de descarga para Windows, Linux y macOS (versión actual de referencia: 8.5):
   `https://docs.sonarsource.com/sonarqube-community-build/analyzing-source-code/scanners/sonarscanner/`
2. Extraiga el zip en una carpeta fija, por ejemplo `C:\Herramientas\sonar-scanner`.
3. Agregue al `PATH` del usuario la carpeta `bin` que contiene `sonar-scanner.bat`.
4. Abra una terminal nueva y compruebe que responde:

   ```bat
   sonar-scanner -h
   ```

#### Escanear el proyecto

1. Cree el proyecto en la interfaz y genere su token; véase Primeros pasos en la interfaz.
2. En la raíz del repositorio, cree un archivo `sonar-project.properties`:

```properties
sonar.projectKey=mi-servicio-python
sonar.sources=src
sonar.sourceEncoding=UTF-8
sonar.python.version=3.11
```

3. Desde la raíz del proyecto, ejecute el escáner con la URL del servidor y su token:

```powershell
$env:SONAR_HOST_URL = "http://servidor:9000"
$env:SONAR_TOKEN = "<su-token>"
sonar-scanner
```

Si el escáner corre en la misma máquina que el stack, la URL es `http://localhost:9000`. Las variables definidas con `$env:` valen solo para esa terminal: el token no queda guardado en el archivo de propiedades ni en el repositorio.

Opcional: la autoconfiguración (`sonar.scanner.autoconfig.enabled=true`, ajuste del proyecto) deduce fuentes y tests desde `pyproject.toml` e ignora `sonar.sources` y `sonar.tests` manuales mientras esté activa. La cobertura de `coverage.py` se importa con `sonar.python.coverage.reportPaths`.

#### Variante con Docker (solo si tiene Docker disponible)

```bash
docker run --rm \
  -e SONAR_HOST_URL="http://host.docker.internal:9000" \
  -e SONAR_TOKEN="<su-token>" \
  -v "<ruta-al-proyecto>:/usr/src" \
  sonarsource/sonar-scanner-cli:12.2.0.4256_8.1.0
```

`host.docker.internal` resuelve al host desde dentro del contenedor en Docker Desktop; en Linux, agregue `--add-host=host.docker.internal:host-gateway`. La imagen analiza `/usr/src`, así que monte el proyecto ahí. El patrón del tag es `<versión-de-imagen>_<versión-del-cli-embebido>`.

### C# (.NET 8 o superior, proyectos SDK-style)

C# no se puede analizar con el escáner CLI genérico. Use el SonarScanner for .NET, que analiza durante la compilación y exige un build exitoso:

```bash
dotnet tool install --global dotnet-sonarscanner --version 12.1.0.12898

dotnet sonarscanner begin /k:"<clave-de-proyecto>" /d:sonar.host.url="http://localhost:9000" /d:sonar.token="<su-token>"
dotnet build
dotnet sonarscanner end /d:sonar.token="<su-token>"
```

No hace falta `sonar-project.properties`; el escáner lee la solución. Java no es necesario en la máquina porque el escáner descarga su JRE solo. Cobertura opcional: corra los tests con coverlet y pase el reporte con `/d:sonar.coverage.opencover.xmlReportPaths=<ruta>` en el paso `begin`.

### C# WinForms (.NET Framework 4.8)

Las soluciones legadas compilan con MSBuild clásico en Windows (Visual Studio 2022 o Build Tools):

1. Descargue `sonar-scanner-12.1.0.12898-net-framework.zip` de las releases del SonarScanner for .NET. Desbloquee el zip (Propiedades > Desbloquear), extráigalo y agregue su carpeta al `PATH`.
2. Desde la carpeta de la solución:

```bat
SonarScanner.MSBuild.exe begin /k:"<clave-de-proyecto>" /d:sonar.host.url="http://localhost:9000" /d:sonar.token="<su-token>"
MSBuild.exe <solucion>.sln /t:Rebuild
SonarScanner.MSBuild.exe end /d:sonar.token="<su-token>"
```

La variante del escáner (global tool o zip net-framework) es independiente de la versión de .NET del proyecto. Lo que decide es la herramienta que compila la solución: `dotnet build` o `MSBuild.exe`.

### Reglas

Las reglas viven en el servidor, en los Quality Profiles (Administration > Quality Profiles). Los escáneres las descargan al analizar, así que un perfil ajustado una vez aplica para todos los analistas y todos los proyectos que lo usen. Desde la versión 26.10 cada lenguaje trae tres perfiles predefinidos: Sonar way core, Sonar way extended y Sonar way comprehensive. Cópielos, ajuste reglas y severidades, y defina uno como predeterminado.

Escribir reglas propias dentro del motor de SonarQube requiere una edición comercial. Las reglas propias sí son posibles gratis mediante issues externos: cualquier analizador Roslyn referenciado en los proyectos de C# se ejecuta durante el build y el escáner sube sus hallazgos; en Python, los reportes de Pylint, Ruff, Bandit, Flake8 o Mypy se importan con `sonar.python.*.reportPaths`. Los issues externos cuentan para el quality gate, pero sus reglas no se gestionan desde la página de Rules ni en los perfiles.

## Variables de entorno

| Variable | Valor de ejemplo | Descripción |
|----------|-----------------|-------------|
| `SONAR_CONTAINER_NAME` | `sonarqube_instance` | Nombre del contenedor de SonarQube. |
| `SONAR_WEB_PORT` | `9000` | Puerto del host para la interfaz web y la API. El listener del contenedor queda fijo en `9000`; véase Puertos. |
| `SONAR_DATA_VOLUME` | `sonarqube_data` | Volumen nombrado para los datos de SonarQube. |
| `SONAR_EXTENSIONS_VOLUME` | `sonarqube_extensions` | Volumen nombrado para los plugins instalados. |
| `SONAR_LOGS_VOLUME` | `sonarqube_logs` | Volumen nombrado para los logs de SonarQube. |
| `SONAR_DB_CONTAINER_NAME` | `sonarqube_db_instance` | Nombre del contenedor de PostgreSQL. |
| `POSTGRES_VERSION` | `16.15-alpine` | Tag de la imagen de PostgreSQL (SonarQube soporta PostgreSQL 14-18). |
| `SONAR_DB_USER` | `sonar` | Usuario de PostgreSQL creado para SonarQube. |
| `SONAR_DB_PASSWORD` | `P@ssword123` | Contraseña de PostgreSQL. Cámbiela antes del primer arranque. |
| `SONAR_DB_NAME` | `sonarqube` | Nombre de la base de datos para SonarQube. |
| `SONAR_DB_VOLUME` | `sonarqube_db_data` | Volumen nombrado para los datos de PostgreSQL. |

SonarQube convierte cada variable de entorno `SONAR_*` en la propiedad de sistema `sonar.*` con el mismo nombre y le da precedencia sobre `sonar.properties`. Por eso, cualquier clave `SONAR_*` agregada a `.env` puede reconfigurar el servidor; los valores que deben quedarse solo para Compose van fijados en el bloque `environment` del servicio.

## Archivos

| Archivo | Función |
|---------|---------|
| `docker-compose.yml` | Ejecuta SonarQube y PostgreSQL con imágenes fijadas, healthchecks, límites de recursos y volúmenes nombrados. |
| `.env.example` | Valores de ejemplo seguros para la configuración local. |
| `Dockerfile` | Envoltorio fino que fija `sonarqube:26.12.0.136340-community` con etiquetas OCI declaradas localmente. |
| `00_init.sh` | Crea `.env` a partir de `.env.example` cuando hace falta. |
| `02_launch_sonarqube.sh` | Levanta el servicio de SonarQube y su base de datos con Docker Compose. |

## Puertos

| Servicio | Puerto del contenedor | Publicado en el host |
|----------|----------------------|----------------------|
| SonarQube (web y API) | `9000` | Sí, en `${SONAR_WEB_PORT}` (predeterminado `9000`) |
| PostgreSQL | `5432` | No |

PostgreSQL no se publica en el host. Los dos contenedores comparten la red puente que Compose crea por defecto, y SonarQube llega a la base por el nombre del servicio: `jdbc:postgresql://postgres:5432/sonarqube`.

El contenedor de SonarQube escucha siempre en `9000`; `SONAR_WEB_PORT` solo elige el puerto publicado en el host. Véase Variables de entorno para el motivo de ese pin.

## Persistencia

| Servicio | Ruta en el contenedor | Volumen Compose | Nombre predeterminado |
|----------|------------------------|-----------------|------------------------|
| SonarQube | `/opt/sonarqube/data` | `sonarqube_data` | `sonarqube_data` |
| SonarQube | `/opt/sonarqube/extensions` | `sonarqube_extensions` | `sonarqube_extensions` |
| SonarQube | `/opt/sonarqube/logs` | `sonarqube_logs` | `sonarqube_logs` |
| PostgreSQL | `/var/lib/postgresql/data` | `sonarqube_db_data` | `sonarqube_db_data` |

La imagen original también declara `/opt/sonarqube/temp` como volumen, así que Docker crea un volumen anónimo para esa ruta aunque este Compose no le da uno nombrado. Solo guarda datos transitorios de Elasticsearch y `docker compose down -v` lo elimina junto con los demás.

## Healthchecks

El arranque de SonarQube es lento (migraciones de esquema más Elasticsearch embebido), así que el healthcheck usa un `start_period` de 120 segundos antes de contar fallos. Comprueba la API de estado del sistema y espera `UP`:

```bash
curl -sf http://localhost:9000/api/system/status | grep -q '"status":"UP"'
```

El healthcheck de PostgreSQL verifica que el servidor acepte conexiones:

```bash
pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"
```

## Solución de problemas

- Elasticsearch se niega a arrancar con `max virtual memory areas vm.max_map_count [65530] is too low, increase to at least [262144]`: aplique el sysctl de Requisitos previos en el host y reinicie el stack.
- Tras actualizar la versión de la imagen, el servidor arranca en modo `DB_MIGRATION_NEEDED` y el healthcheck no pasa. La migración del esquema exige confirmación explícita: haga una copia de seguridad de la base y ejecute `POST /api/system/migrate_db` con autenticación, o abra `/setup` en el navegador. Al terminar, el estado pasa a `UP`.
- `docker compose down -v` destruye el historial de análisis: borra los volúmenes de SonarQube (datos, extensiones, logs) y el volumen de PostgreSQL. Para detener el stack sin perder nada, use `docker compose down` a secas.
- Puerto 9000 ocupado en el host: cambie `SONAR_WEB_PORT` en `.env`. El puerto del contenedor sigue fijo en `9000` porque el servicio define `SONAR_WEB_PORT: "9000"` en su bloque `environment`: SonarQube lee esa variable como la propiedad `sonar.web.port`, y las variables de entorno pisan `sonar.properties`. Sin ese pin, cambiar el puerto del host movería también el listener del contenedor y el mapeo apuntaría a un puerto muerto.
