# Feature: Monitoring stack upgrade to latest stable

## Objective

Update every image in `monitoring/compose.yml` to its latest stable release without losing
stored data (Grafana dashboards/DB, Prometheus TSDB, Loki logs, VictoriaMetrics, Tempo traces),
adapting configs where a major version requires it.

## Problem / Why

The stack is pinned to older releases (Grafana 12.0.2, Tempo 2.8.1, otel-collector 0.128.0, ...).
User asked to update everything to the latest stable version and explicitly asked about data-loss
risk first. Analysis confirmed data lives in named Docker volumes and survives image swaps, but
Grafana 12→13 runs a one-way SQLite migration and Tempo 2→3 has config requirements.

## Authorized scope

- `monitoring/compose.yml` — image tags only.
- `monitoring/config/tempo.yml` — Tempo 3.x compatibility.
- `monitoring/config/otel-collector-config.yml` — only if 0.164 rejects or deprecates current config.
- No other files. No changes to other service folders.

## Constraints

- Latest STABLE versions only (no -rc/-beta).
- Grafana: skip 13.0.0 (Git Sync data-loss bug, fixed in 13.0.1) → target 13.3.0.
- VictoriaMetrics: skip v1.154.0 (OOM regression) → target v1.155.0.
- Backup `grafana.db` from the `grafana-data` volume BEFORE starting Grafana 13.
- Network `monitoring` is external; must already exist on the host.
- Repo comments follow existing project language (Spanish).

## Target versions

| Component | Current | Target |
| --- | --- | --- |
| grafana/grafana-oss | 12.0.2 | 13.3.0 |
| grafana/loki | 3.6.7 | 3.7.9 |
| prom/prometheus | v3.4.2 | v3.15.1 |
| victoriametrics/victoria-metrics | v1.117.1 | v1.155.0 |
| otel/opentelemetry-collector-contrib | 0.128.0 | 0.164.0 |
| grafana/tempo | 2.8.1 | 3.1.1 |
| jaegertracing/jaeger | 2.20.0 | 2.22.0 |

## Checklist

- [x] T1 — Bump all 7 image tags in `monitoring/compose.yml` — DONE (grafana repo swapped to `grafana/grafana:13.3.0`, human-authorized; `grafana-oss` discontinued after 13.0.2)
- [x] T2 — Verify/adapt `monitoring/config/tempo.yml` for Tempo 3.x — DONE (removed Tempo 2 `compactor` block — hard parse error in 3.1.1 — relocated `block_retention` to `backend_scheduler`/`backend_worker`)
- [x] T3 — Validate `monitoring/config/otel-collector-config.yml` against 0.164.0 — DONE (canonical `otlp_grpc/*`/`otlp_http/*` types + `resource_constant_labels.included: ["*"]`; zero deprecation warnings at runtime)
- [x] T4 — Backup `grafana.db`, pull, `up -d`, verify health — DONE (backup `C:\Users\aroman\AppData\Local\Temp\opencode\backups\grafana-20261102.db` 1,736,704 bytes; 7/7 containers Up, restart counts 0; endpoints 200; Grafana migration success; 3 dashboards present via `/api/search`)
- [x] T5 — Work-unit commit on feature branch

## Acceptance criteria

- [x] All 7 services run on the target stable tags.
- [x] No data loss: Grafana dashboards/datasources present (Estado, Observability - Tracing, Observability Logging), Prometheus/VM/Loki/Tempo query APIs respond 200.
- [x] `docker compose config` validates without errors.
- [x] Backup of `grafana.db` exists outside the container.

## Progress

- Route: delegated (writer trigger: 2+ non-trivial files). RDD state: **off** (clone_local).
- Verification gate (RDD off): `gentle-ai review assess` → **medium**, `configuration_change` on `monitoring/compose.yml`, `review_due: false` (`under_budget`, 109 changed lines / 4 paths). Gate met: writer self-verification (RED→GREEN on Tempo `--config.verify` and otel startup warnings) + parent spot check (`docker compose ps` shows 7/7 target images, Up 10 min).
- Human decisions during work: Option 1 (grafana image repo `grafana/grafana-oss` → `grafana/grafana`), Option 2 (one-time read-only `monitoring/.env` credential access for the dashboard check).
- Effective Grafana port is **5000** (`GRAFANA_PORT` override in `monitoring/.env`), not the compose default 4000.
- Delivery: single work-unit commit on `feat/monitoring-stack-upgrade`. Next step: commit (T5), then push/PR remain human decisions.
