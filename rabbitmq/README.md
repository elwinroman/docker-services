# RabbitMQ

## Qué es

Broker AMQP (RabbitMQ) compartido por otros stacks. Mantiene colas persistentes sobre el volumen nombrado `rabbitmq_data`. Por seguridad, ni el puerto AMQP (5672) ni el panel de administración (15672) se publican al host: el broker solo es alcanzable por los contenedores conectados a la red externa `rabbitmq`.

## Cómo se levanta

Desde esta carpeta, en este orden:

```bash
bash 00_init.sh               # crea .env y valida la contraseña
bash 01_create_environment.sh # crea la red externa "rabbitmq" si no existe
bash 02_launch_rabbitmq.sh    # levanta el broker y muestra el estado
```

`01_create_environment.sh` es idempotente y debe ejecutarse al menos una vez antes de levantar cualquier stack que consuma el broker.

## Cómo lo consume otro stack

Cada stack consumidor debe declarar la red externa `rabbitmq` y conectarse por el nombre de host `rabbitmq`. Agregá esto a su `docker-compose.yml`:

```yaml
services:
  mi-servicio:
    networks:
      - rabbitmq

networks:
  rabbitmq:
    name: rabbitmq
    external: true
```

El consumidor se conecta al host `rabbitmq` en el puerto `5672`, dentro de la red.

La red ya existe (la crea `01_create_environment.sh`); el stack consumidor solo la declara.

## Aislamiento entre sistemas

Cada sistema que use el broker debe tener su propio vhost y su propio usuario. Nunca compartas un vhost entre sistemas: el vhost es la frontera de aislamiento de colas, intercambios y permisos. Un vhost compartido permite que un sistema vea o consuma mensajes de otro.

## Credenciales

`RABBITMQ_DEFAULT_USER`, `RABBITMQ_DEFAULT_PASS` y `RABBITMQ_DEFAULT_VHOST` solo se aplican la primera vez, cuando el volumen está vacío. Cambiar la contraseña en `.env` después NO la actualiza dentro de un volumen existente. Para cambiarla hay que hacerlo dentro del contenedor:

```bash
docker exec <container> rabbitmqctl change_password <usuario> <nueva-password>
```

o recrear el volumen (se pierden los datos).

## Respaldo

El volumen `rabbitmq_data` es responsabilidad de este stack. Además de respaldar el volumen, conviene exportar las definiciones (usuarios, vhosts, colas) para poder recrear la configuración:

```bash
docker exec <container> rabbitmqctl export_definitions /tmp/definitions.json
docker cp <container>:/tmp/definitions.json ./definitions.json
```

Respaldá también el volumen nombrado con la herramienta de tu entorno.

## Diagnóstico

```bash
docker compose logs -f rabbitmq
```

Para saber si hay consumidores conectados, listá las colas del vhost:

```bash
docker exec <container> rabbitmqctl list_queues -p <vhost> name messages_ready messages_unacknowledged consumers
```

Si la columna `consumers` es `0` y `messages_ready` crece, el consumidor está caído y los mensajes se acumulan. Si `messages_unacknowledged` crece, hay consumidores lentos o bloqueados.

## Puerto de administración

El panel (15672) no se publica por defecto. Para habilitarlo de forma temporal y segura, publicalo solo en `127.0.0.1`, usalo y volvé a quitarlo:

```yaml
# ports:
#   - "127.0.0.1:${RABBITMQ_MANAGEMENT_PORT}:15672"
```

El panel no debe quedar expuesto: no lo publiques en `0.0.0.0` ni lo dejes activo de forma permanente.
