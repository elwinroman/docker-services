#!/usr/bin/env bash
# Coherencia de los límites del otel-collector con el memory_limiter, las
# reglas de alerta y la documentación.
#
# Existe porque cambiar mem_limit sin actualizar lo que depende de él deja
# cifras obsoletas: pasó al subir de 256m a 512m, y dejó una alerta
# CollectorMemoriaAlta disparándose en falso con un umbral del límite anterior.
#
# Comprueba:
#   1. mem_limit del otel-collector en compose.yml.
#   2. El tope duro y el blando que el memory_limiter deriva de ese límite.
#   3. Que GOMEMLIMIT quede por debajo del blando.
#   4. Que la tabla de límites del README declare el mismo valor.
#   5. Que no queden cifras del límite anterior en el comentario del collector.
#   6. Que la alerta de memoria use el umbral proporcional al límite actual.
#
# Uso: ./tests/verify-resource-limits.sh
set -euo pipefail
cd "$(dirname "$0")/.."

fallo=0
err() { echo "FALLA: $*"; fallo=1; }

# --- 1. Límite del contenedor ---
limite=$(awk '/^  otel-collector:/{f=1} f && /^    mem_limit:/{gsub(/[^0-9]/, "", $2); print $2; exit}' compose.yml)
[ "$limite" = "512" ] || err "compose.yml: mem_limit del otel-collector es '${limite}m', se esperaba 512m"

# --- 2. Umbrales derivados del límite (75 % duro, 20 % de spike sobre el total) ---
[ -n "${limite:-}" ] || { echo "FALLA: no se pudo leer mem_limit"; exit 1; }
duro=$(( limite * 75 / 100 ))
blando=$(( duro - limite * 20 / 100 ))
[ "$duro" = "384" ] || err "tope duro calculado ${duro} MiB, se esperaban 384"
[ "$blando" = "282" ] || err "blando calculado ${blando} MiB, se esperaban 282"

# --- 3. GOMEMLIMIT por debajo del blando ---
gomem=$(grep -oE 'GOMEMLIMIT: *"[0-9]+MiB"' compose.yml | grep -oE '[0-9]+' | head -1)
if [ -z "${gomem:-}" ]; then
    err "compose.yml: falta GOMEMLIMIT en el entorno del otel-collector"
elif [ "$gomem" -ge "$blando" ]; then
    err "GOMEMLIMIT ${gomem}MiB no queda por debajo del blando ${blando} MiB"
fi

# --- 4. Tabla de límites del README ---
grep -qE '^\| OTel Collector \| `0\.50` \| `512m` \| `128m` \|' README.md \
    || err "README.md: la tabla de límites no declara 0.50 / 512m / 128m para el OTel Collector"

# --- 5. Comentario del collector sin cifras del límite anterior ---
if grep -qE '\(256m ->' config/otel-collector-config.yml; then
    err "config/otel-collector-config.yml: el comentario del memory_limiter sigue citando 256m"
fi

# --- 6. Alerta de memoria proporcional al límite ---
rss=$(( limite * 92 / 100 ))
grep -qE "otelcol_process_memory_rss > ${rss} \* 1024 \* 1024" config/prometheus-rules.yml \
    || err "config/prometheus-rules.yml: CollectorMemoriaAlta no usa el umbral ${rss} MiB (92 % de ${limite}m)"
if grep -qE '235 \* 1024 \* 1024|menos de 21 MiB' config/prometheus-rules.yml; then
    err "config/prometheus-rules.yml: quedan cifras del límite anterior en CollectorMemoriaAlta"
fi

# --- 7. Retención del tablero: Prometheus en vivo, el resto espejo de config ---
python - <<'PY' || fallo=1
import json, re, sys
def grab(path, pat):
    m = re.search(pat, open(path, encoding='utf-8').read())
    return m.group(1) if m else None
vm_months = int(grab('compose.yml', r'-retentionPeriod=\$\{VICTORIAMETRICS_RETENTION:-(\d+)\}') or 12)
loki_h = int(grab('config/loki-config.yml', r'retention_period:\s*(\d+)h') or 720)
tempo_h = int(grab('config/tempo.yml', r'block_retention:\s*(\d+)h') or 168)
esperado = {'victoriametrics': round(vm_months * 365 / 12), 'loki': loki_h // 24, 'tempo': tempo_h // 24}
d = json.load(open('config/grafana/provisioning/dashboards/stack/infra-health.json', encoding='utf-8'))
expr = next(t['expr'] for p in d['panels'] if p.get('id') == 2 for t in p['targets'] if t.get('refId') == 'D')
if 'prometheus_tsdb_retention_limit_seconds' not in expr:
    print('FALLA: la retención de Prometheus en el tablero no se lee en vivo'); sys.exit(1)
for job, dias in esperado.items():
    if f'vector({dias}), "job", "{job}"' not in expr:
        print(f'FALLA: retención de {job} en el tablero no coincide con su config ({dias} d)'); sys.exit(1)
print('OK: retención del tablero coherente (Prometheus en vivo; VM/Loki/Tempo espejo de config)')
PY

if [ "$fallo" -eq 0 ]; then
    echo "OK: límites, memory_limiter, alerta y documentación coherentes (${limite}m, duro ${duro}, blando ${blando}, GOMEMLIMIT ${gomem}MiB, alerta ${rss}MiB)"
fi
exit "$fallo"
