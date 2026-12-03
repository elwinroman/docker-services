# SonarQube service

This service runs SonarQube Community Build pinned to `sonarqube:26.9.0.129388-community` with PostgreSQL pinned to `postgres:16.15-alpine` as its database. It follows the repository service-per-folder convention: `docker-compose.yml`, `.env.example`, and numbered shell scripts.

## Quick path

```bash
bash 00_init.sh
bash 02_launch_sonarqube.sh
```

`00_init.sh` creates `.env` from `.env.example` only when `.env` is missing, so existing local configuration is not overwritten on re-runs. The first `up` builds the local image from the `Dockerfile` automatically; after editing the `Dockerfile`, rebuild with `docker compose build`.

## Prerequisites

- `vm.max_map_count=262144` on the host (required by the embedded Elasticsearch). The repository has no Compose-level sysctls precedent, so this must be set on the host before starting the stack.

  Docker Desktop on Windows:

  ```bash
  wsl -d docker-desktop -e sysctl -w vm.max_map_count=262144
  ```

  Linux (runtime):

  ```bash
  sudo sysctl -w vm.max_map_count=262144
  ```

  Linux (persist across reboots, in `/etc/sysctl.d/99-sonarqube.conf`):

  ```bash
  vm.max_map_count=262144
  ```

- Allocate about 4GB of RAM to the Docker VM; SonarQube plus PostgreSQL needs the headroom to start reliably.
- Replace `SONAR_DB_PASSWORD` in `.env` with a real password before the first launch. The example value `P@ssword123` is a placeholder, not a secret.

## Files

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Runs SonarQube and PostgreSQL with pinned images, healthchecks, resource limits, and named volumes. |
| `.env.example` | Provides safe example values for local configuration. |
| `Dockerfile` | Thin wrapper that pins `sonarqube:26.9.0.129388-community` with OCI labels declared locally. |
| `00_init.sh` | Creates `.env` from `.env.example` when needed. |
| `02_launch_sonarqube.sh` | Starts the SonarQube service (and its database) with Docker Compose. |

## Environment variables

| Variable | Default example | Description |
|----------|-----------------|-------------|
| `SONAR_CONTAINER_NAME` | `sonarqube_instance` | SonarQube container name. |
| `SONAR_WEB_PORT` | `9000` | Host port mapped to the SonarQube web UI and API. The container listener stays on `9000`; see Listeners. |
| `SONAR_DATA_VOLUME` | `sonarqube_data` | Named volume for SonarQube data. |
| `SONAR_EXTENSIONS_VOLUME` | `sonarqube_extensions` | Named volume for installed plugins. |
| `SONAR_LOGS_VOLUME` | `sonarqube_logs` | Named volume for SonarQube logs. |
| `SONAR_DB_CONTAINER_NAME` | `sonarqube_db_instance` | PostgreSQL container name. |
| `POSTGRES_VERSION` | `16.15-alpine` | PostgreSQL image tag (SonarQube supports PostgreSQL 14-18). |
| `SONAR_DB_USER` | `sonar` | PostgreSQL user created for SonarQube. |
| `SONAR_DB_PASSWORD` | `P@ssword123` | PostgreSQL password. Replace before first launch. |
| `SONAR_DB_NAME` | `sonarqube` | PostgreSQL database name for SonarQube. |
| `SONAR_DB_VOLUME` | `sonarqube_db_data` | Named volume for PostgreSQL data. |

SonarQube translates environment variables into `sonar.*` system properties by exact name and gives them precedence over `sonar.properties`. Any `SONAR_*` key added to `.env` can therefore reconfigure the server, so values that must stay local to Compose are pinned in the service `environment` block instead.

## Listeners

| Service | Host binding | Container port | Published on host |
|---------|--------------|----------------|-------------------|
| SonarQube web/API | `${SONAR_WEB_PORT}` (default `9000`) | `9000` | Yes |
| PostgreSQL | none | `5432` | No |

PostgreSQL is not published on the host. The two containers share the default Compose bridge network, and SonarQube reaches the database via the service name `postgres` (`jdbc:postgresql://postgres:5432/sonarqube`).

The SonarQube container always listens on `9000`; `SONAR_WEB_PORT` only selects the published host port. See Environment variables for why that pin is required.

## Persistence

| Service | Container path | Compose volume | Default Docker volume name |
|---------|----------------|----------------|----------------------------|
| SonarQube | `/opt/sonarqube/data` | `sonarqube_data` | `sonarqube_data` |
| SonarQube | `/opt/sonarqube/extensions` | `sonarqube_extensions` | `sonarqube_extensions` |
| SonarQube | `/opt/sonarqube/logs` | `sonarqube_logs` | `sonarqube_logs` |
| PostgreSQL | `/var/lib/postgresql/data` | `sonarqube_db_data` | `sonarqube_db_data` |

The upstream image also declares `/opt/sonarqube/temp` as a volume, so Docker creates an anonymous volume for it even though this Compose file gives it no named volume. It holds only transient Elasticsearch scratch data, and `docker compose down -v` removes it along with the named volumes above.

## Healthcheck

SonarQube startup is slow (schema migration plus embedded Elasticsearch), so the healthcheck uses a 120s `start_period` before failures are counted. The SonarQube healthcheck polls the system status API and expects `UP`:

```bash
curl -sf http://localhost:9000/api/system/status | grep -q '"status":"UP"'
```

The PostgreSQL healthcheck verifies that the server is ready to accept connections:

```bash
pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"
```

## Connecting the scanner

Open the UI at `http://localhost:9000`. The default login is `admin`/`admin`, and it must be changed on first login. After changing it, generate a user token in the UI (My Account > Security) and pass it to the scanner as `SONAR_TOKEN`.

The scanner image analyzes `/usr/src` by default, so mount the project there and keep a `sonar-project.properties` file at the root of the scanned project:

```bash
docker run --rm \
  -e SONAR_HOST_URL="http://host.docker.internal:9000" \
  -e SONAR_TOKEN="<your-token>" \
  -v "<project-path>:/usr/src" \
  sonarsource/sonar-scanner-cli:12.2.0.4256_8.1.0
```

`host.docker.internal` resolves to the host on Docker Desktop. On Linux, add `--add-host=host.docker.internal:host-gateway` or point `SONAR_HOST_URL` at an address the container can reach.

## Troubleshooting

- Elasticsearch refuses to start with `max virtual memory areas vm.max_map_count [65530] is too low, increase to at least [262144]`: apply the `sysctl` command from Prerequisites on the host (or the Docker Desktop WSL VM) and restart the stack. The setting does not persist across Docker Desktop restarts, so re-apply it after a host or Docker Desktop reboot.
- `docker compose down -v` destroys the analysis history: it deletes both SonarQube state (data, extensions, logs) and the PostgreSQL database volumes. Use plain `docker compose down` to stop the stack without losing anything.
- Port 9000 already taken on the host: change `SONAR_WEB_PORT` in `.env`. The container-side port stays `9000` because the `sonarqube` service pins `SONAR_WEB_PORT: "9000"` in its `environment` block: SonarQube reads that variable as the `sonar.web.port` system property, and environment variables override `sonar.properties`. Without that pin, changing the host port would move the container listener as well and leave the port mapping pointing at a dead port.
