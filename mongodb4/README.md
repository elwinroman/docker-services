# MongoDB 4.4.14 single-node replica set

This service runs MongoDB `4.4.14` with replica set name `losandesRSCert`, keyfile authentication, and the existing named volumes. The procedure below converts an existing standalone instance without deleting its data.

## Outcome and prerequisites

The result is a **single-member** replica set advertised at `10.4.88.10:27017`. It provides transaction and replica-set driver compatibility, but **does not provide high availability**: this member remains a single point of failure.

Before starting:

- Replace the example credentials before the first launch; `.env.example` values are generic examples, not production credentials. For an existing volume, the values used by Compose must match the persisted admin account.
- Confirm the existing admin username and password. The `.env` root credentials must still match that persisted admin account because the Compose healthcheck uses them, although they do not rotate the stored account.
- Confirm that the configured `MONGODB_PORT` is `27017`. This must match the advertised endpoint's published host port.
- Confirm that `10.4.88.10:27017` is reachable from the MongoDB member and from every intended external client. Do this before `rs.initiate`.
- Do not use `docker compose down -v`; the named volumes must be preserved.

## Safe migration path

### 1. Create and verify the rollback checkpoint first

This stopped-volume backup is the actual data rollback point. Reverting only the Compose command after replica-set metadata has been written is **not** a data rollback.

Run these commands on the Linux host, from this service directory. They stop the service, archive both persisted MongoDB volumes through the existing Compose container, and verify concrete WiredTiger files. The backup is deliberately outside the Git worktree:

```bash
set -euo pipefail
umask 077
REPO_ROOT="$(realpath "$(git rev-parse --show-toplevel)")"
BACKUP_ROOT="${HOME}/mongodb-backups"
mkdir -p -m 0700 "$BACKUP_ROOT"
chmod 700 "$BACKUP_ROOT"
BACKUP_DIR="$(realpath -m "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)")"
case "$BACKUP_DIR" in
  "$REPO_ROOT"|"$REPO_ROOT"/*) echo 'Refusing to write a backup inside the repository' >&2; exit 1 ;;
esac
mkdir -m 0700 "$BACKUP_DIR"
docker compose stop mongodb
ARCHIVE="$BACKUP_DIR/mongodb-volumes.tgz"
CHECKSUM="$BACKUP_DIR/mongodb-volumes.tgz.sha256"
docker run --rm --volumes-from "$(docker compose ps -aq mongodb)" alpine:3.20 \
  sh -c 'tar --numeric-owner -czf - -C /data db configdb' > "$ARCHIVE"
chmod 600 "$ARCHIVE"
test -s "$ARCHIVE"
tar -tzf "$ARCHIVE" > "$BACKUP_DIR/contents.txt"
chmod 600 "$BACKUP_DIR/contents.txt"
grep -q '^db/WiredTiger$' "$BACKUP_DIR/contents.txt"
grep -q '^db/WiredTiger\.wt$' "$BACKUP_DIR/contents.txt"
grep -q '^db/WiredTiger\.turtle$' "$BACKUP_DIR/contents.txt"
grep -q '^db/_mdb_catalog\.wt$' "$BACKUP_DIR/contents.txt"
grep -q '^configdb/$' "$BACKUP_DIR/contents.txt"
(cd "$BACKUP_DIR" && sha256sum "$(basename "$ARCHIVE")" > "$(basename "$CHECKSUM")")
chmod 600 "$CHECKSUM"
(cd "$BACKUP_DIR" && sha256sum -c "$(basename "$CHECKSUM")")
```

`/data/db` is MongoDB's `dbPath` and must contain the concrete WiredTiger files. `/data/configdb` is mounted for the service but may legitimately contain only its directory entry for an ordinary standalone or replica-set `mongod`; it must still be included in the archive. Do not continue if any check fails. These checks do **not** prove recoverability; a tested restore is the strongest verification.

### 2. Create and protect the keyfile

```bash
set -euo pipefail
umask 077
KEYFILE="$PWD/mongodb-keyfile"
if [ -e "$KEYFILE" ] || [ -L "$KEYFILE" ]; then
  echo 'Refusing to overwrite an existing keyfile or symlink' >&2
  exit 1
fi
TMP_KEYFILE="$(mktemp "$PWD/.mongodb-keyfile.XXXXXX")"
trap 'rm -f -- "$TMP_KEYFILE"' EXIT
openssl rand -base64 756 > "$TMP_KEYFILE"
chmod 600 "$TMP_KEYFILE"
sudo chown 999:999 "$TMP_KEYFILE"
sudo chmod 400 "$TMP_KEYFILE"
mv -T -n -- "$TMP_KEYFILE" "$KEYFILE"
if [ -e "$TMP_KEYFILE" ]; then
  echo 'Keyfile target appeared during creation; refusing to replace it' >&2
  exit 1
fi
trap - EXIT
stat -c '%U:%G %a %n' "$KEYFILE"
```

The expected mode is `400` and owner is UID/GID `999:999`. The file is bind-mounted read-only and ignored by Git. Do not commit or share it.

### 3. Recreate without removing volumes

```bash
docker compose down
docker compose up -d
```

`docker compose down` removes the container but preserves named volumes. The service starts `mongod` with `--replSet losandesRSCert`, `--keyFile /etc/mongodb-keyfile`, and `--bind_ip_all`.

### 4. Check readiness and replica-set state

These are **host-shell commands**. `docker compose exec mongodb` uses the Compose service name and does not depend on the configured container name. The following opens MongoDB's interactive shell; because no password is supplied on the command line, `mongo` prompts for it:

```bash
docker compose exec -it mongodb mongo \
  --host '10.4.88.10:27017' \
  --username '<ADMIN_USER>' \
  --authenticationDatabase admin
```

Inside the `mongo` shell, paste this **JavaScript** (not a host-shell command):

```javascript
var expectedSet = 'losandesRSCert';
var expectedHost = '10.4.88.10:27017';
var ping = db.adminCommand({ping: 1});
if (ping.ok !== 1) throw new Error('MongoDB is not ready');

try {
  var status = rs.status();
  var config = rs.conf();
  var member = config.members[0];
  if (status.set !== expectedSet || member.host !== expectedHost) {
    print('INITIALIZED_WITH_WRONG_REPLICA_SET_OR_ENDPOINT: inspect rs.conf(); do not rerun rs.initiate');
  } else if (status.members.length === 1 && status.members[0].health === 1 && status.members[0].stateStr === 'PRIMARY') {
    print('ALREADY_INITIALIZED_CORRECTLY');
  } else {
    print('INITIALIZED_BUT_NOT_READY: inspect rs.status(); do not rerun rs.initiate');
  }
} catch (error) {
  if (error.code === 94) {
    print('UNINITIALIZED_AND_READY_TO_INIT');
  } else {
    throw error;
  }
}
```

Proceed only when the result is `UNINITIALIZED_AND_READY_TO_INIT`. If it is already initialized, inspect the reported state and configuration instead of blindly rerunning `rs.initiate`.

### 5. Initialize only when uninitialized

Still inside the authenticated `mongo` shell, run this **JavaScript** once, and only after the endpoint checks above pass:

```javascript
rs.initiate({_id: 'losandesRSCert', members: [{_id: 0, host: '10.4.88.10:27017'}]});
```

The endpoint must match both the host port published by Compose (`${MONGODB_PORT}:27017`, with `MONGODB_PORT=27017` for this deployment) and the address reachable from the member and external clients. Do not advertise an internal Docker hostname.

## Verification

PRIMARY election may take a few seconds after `rs.initiate`. From the same authenticated `mongo` shell, run this **JavaScript** for a bounded two-minute poll; it does not contain or print a password:

```javascript
var deadline = new Date().getTime() + 120000;
var ready = false;
while (new Date().getTime() < deadline) {
  try {
    var status = rs.status();
    var member = status.members[0];
    if (status.myState === 1 && member.health === 1 && member.name === '10.4.88.10:27017' && db.adminCommand({ping: 1}).ok === 1) {
      printjson({state: status.myState, health: member.health, ok: 1, host: member.name});
      ready = true;
      break;
    }
  } catch (error) {
    // The member may still be electing PRIMARY.
  }
  sleep(5000);
}
if (!ready) throw new Error('PRIMARY/health check did not succeed within 120 seconds');
```

Expected values are `state: 1`, `health: 1`, `ok: 1`, and host `10.4.88.10:27017`. With one member, `Could not find member to sync from` is expected and does not indicate a missing secondary.

## Connection and network exposure

Use placeholders for credentials:

```text
mongodb://USER:PASSWORD@10.4.88.10:27017/SI_BDConfigInteropCCE?replicaSet=losandesRSCert&authSource=admin
```

The current Compose mapping `${MONGODB_PORT}:27017` publishes MongoDB on all host interfaces, while `--bind_ip_all` makes the daemon listen on all container interfaces. Authentication does not make public exposure safe. Keep this portable configuration, but enforce host firewall rules and network ACLs so port `27017` is reachable only by approved clients; do not expose it directly to the Internet.

## Troubleshooting and rollback warnings

- **MongoDB does not start:** verify the keyfile is a regular file owned by `999:999` with mode `0400`. A missing bind source can be created as a directory by Docker and will not work as a keyfile.
- **Authentication or healthcheck fails:** use the admin account stored in the existing volume and make the `.env` root credential values match it. `MONGO_INITDB_ROOT_*` only initializes an empty `/data/db`; it does not change an existing account.
- **Endpoint check fails:** verify `MONGODB_PORT=27017`, host firewall rules, and reachability of `10.4.88.10:27017` from both the member and clients before initialization.

### Incident rollback from the checkpoint

This procedure **overwrites current volumes**. First validate the checkpoint completely; do not stop, delete, or restore anything until every preflight check passes.

1. Set `CHECKPOINT_DIR` to the exact external checkpoint directory from step 1 and run this **non-destructive preflight**:

   ```bash
   set -euo pipefail
   umask 077
   REPO_ROOT="$(realpath "$(git rev-parse --show-toplevel)")"
   CHECKPOINT_DIR="${HOME}/mongodb-backups/PASTE_CONFIRMED_CHECKPOINT_DIRECTORY"
   CHECKPOINT_DIR="$(realpath "$CHECKPOINT_DIR")"
   case "$CHECKPOINT_DIR" in
     "$REPO_ROOT"|"$REPO_ROOT"/*) echo 'Refusing a checkpoint inside the repository' >&2; exit 1 ;;
   esac
   ARCHIVE="$CHECKPOINT_DIR/mongodb-volumes.tgz"
   CHECKSUM="$CHECKPOINT_DIR/mongodb-volumes.tgz.sha256"
   test -d "$CHECKPOINT_DIR" && test -r "$CHECKPOINT_DIR"
   test ! -L "$ARCHIVE" && test -f "$ARCHIVE" && test -r "$ARCHIVE"
   test ! -L "$CHECKSUM" && test -f "$CHECKSUM" && test -r "$CHECKSUM"
   exec 3< "$ARCHIVE"
   exec 4< "$CHECKSUM"
   EXPECTED_SHA256="$(awk '
     NR == 1 {
       if (NF != 2 || $2 != "mongodb-volumes.tgz" || length($1) != 64 || $1 !~ /^[[:xdigit:]]+$/) exit 1
       value = tolower($1)
       next
     }
     { exit 1 }
     END { if (NR != 1) exit 1; print value }
   ' /proc/self/fd/4)"
   ACTUAL_SHA256="$(sha256sum /proc/self/fd/3 | awk '{print tolower($1)}')"
   test "$ACTUAL_SHA256" = "$EXPECTED_SHA256"
   exec 4<&-
   LISTING="$(mktemp)"
   trap 'rm -f -- "$LISTING"' EXIT
   tar -tzf /proc/self/fd/3 > "$LISTING"
   grep -q '^db/WiredTiger$' "$LISTING"
   grep -q '^db/WiredTiger\.wt$' "$LISTING"
   grep -q '^db/WiredTiger\.turtle$' "$LISTING"
   grep -q '^db/_mdb_catalog\.wt$' "$LISTING"
   grep -q '^configdb/$' "$LISTING"
   ```

   Checksum parsing requires exactly one standard `sha256sum` line for `mongodb-volumes.tgz`. The checksum and tar listing read independent handles for the already-open archive descriptor 3. Keep this shell open with descriptor 3 until restore; this prevents later pathname replacement from changing the inode used. This is a practical pathname-race boundary, not protection against root or a same-owner process deliberately mutating the already-open file. These checks prove the selected checkpoint is readable and structurally expected, not that a restore has been tested.

2. **EXPLICIT OPERATOR CONFIRMATION REQUIRED — this is the destructive boundary.** Only after the preflight passes, stop MongoDB, preserve the current failed state in a different external directory, and identify the actual volume names:

   ```bash
   # Confirm the failed-state archive is complete before proceeding; repeat step 1
   # with a different external BACKUP_DIR, then continue only after it succeeds.
   docker compose stop mongodb
   CONTAINER_ID="$(docker compose ps -aq mongodb)"
   docker inspect "$CONTAINER_ID" --format '{{range .Mounts}}{{println .Name .Destination}}{{end}}'
   ```

   Record and confirm the names mapped to `/data/db` and `/data/configdb`, then set variables only with those confirmed values:

   ```bash
   DB_VOLUME='PASTE_CONFIRMED_DATA_VOLUME_NAME'
   CONFIG_VOLUME='PASTE_CONFIRMED_CONFIG_VOLUME_NAME'
   ```

3. After the failed-state archive and volume-name confirmation, remove and recreate only those confirmed volumes, then restore both from the checkpoint while preserving numeric ownership:

   ```bash
   docker compose down
   docker volume rm "$DB_VOLUME" "$CONFIG_VOLUME"
   docker volume create "$DB_VOLUME"
   docker volume create "$CONFIG_VOLUME"
   cat <&3 | docker run --rm -i \
     --mount "type=volume,src=$DB_VOLUME,dst=/restore/db" \
     --mount "type=volume,src=$CONFIG_VOLUME,dst=/restore/configdb" \
     alpine:3.20 sh -c \
     'tar --numeric-owner -xpf - -C /restore'
   exec 3<&-
   ```

   The extraction container runs as root by default, restores numeric owners from the archive, and extracts directly under `/restore`, matching its `db/` and `configdb/` entries without staging the uncompressed database in memory. `DB_VOLUME`, `CONFIG_VOLUME`, and `CHECKPOINT_DIR` are operator-confirmed values, not copy-paste defaults. The same open descriptor 3 supplies the restore bytes. `docker volume rm` is destructive; run it only after the complete preflight and current-state archive succeed.

4. Restore the known pre-migration Compose configuration (remove the replica-set command and keyfile bind mount) from the recorded pre-change copy or approved revision. Do not blindly discard unrelated worktree changes. Start the service, authenticate with the persisted admin account, and verify an authenticated `db.adminCommand({ping: 1})` before returning it to clients.

Reverting the Compose command alone does not remove replica-set metadata and is not a data rollback. Never delete named volumes casually.

## Files and persistence

| File | Purpose |
|------|---------|
| `Dockerfile` | Builds the local image pinned to `mongo:4.4.14`. |
| `docker-compose.yml` | Runs the replica-set member with keyfile authentication and named volumes. |
| `.env.example` | Provides safe example values for local configuration. |
| `00_init.sh` | Creates `.env` only when it does not exist. |
| `02_launch_mongodb.sh` | Starts the service with Docker Compose; use the migration commands above for an existing standalone instance. |

MongoDB data remains in named volumes mounted at `/data/db` and `/data/configdb`. `SI_BDConfigInteropCCE` in the connection example is the target application's database for this deployment. `.env.example` uses generic `appdb`; operators must substitute their actual application database. `MONGODB_DATABASE` is informational here and does not create a database; MongoDB creates databases lazily when data is written.
