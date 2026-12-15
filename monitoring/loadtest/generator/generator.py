#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generador de carga de métricas para el collector de OpenTelemetry.

Simula N instancias lógicas de la aplicación de escritorio (service.name
SolIntEls, deployment.environment development) dentro de UN solo proceso:
cada instancia lleva su propio MeterProvider y su propio service.instance.id
(uuid4). Este es el requisito de diseño central de la prueba: la hipótesis
bajo estudio es que transform/metricas borra service.instance.id ANTES de
cumulative_to_delta, de modo que muchas instancias con etiquetas idénticas
colisionan en el estado interno del procesador y corrompen los acumulados.
Con una sola instancia eso es invisible; con N instancias lógicas, no.

Importante: cada réplica del servicio loadgen es un proceso distinto, y cada
proceso crea sus propias N instancias lógicas. Un proceso que emite N veces
más volumen NO sirve: las instancias tienen que ser lógicamente distintas.

Importante: cada réplica del servicio loadgen es un proceso distinto, y cada
proceso crea sus propias N instancias lógicas. Un proceso que emite N veces
más volumen NO sirve: las instancias tienen que ser lógicamente distintas.

Señales. Por defecto la prueba es solo de métricas: no emite trazas ni logs.
Con SIGNALS_ENABLED (lista separada por comas de metrics, traces, logs) o con
EMIT_TRACES=1 / EMIT_LOGS=1 se activan las señales faltantes. Las trazas
reproducen el árbol observado en Tempo: un span raíz por evento de interfaz
(ui.<evento> <forma>) y un span hijo por llamada a procedimiento, con ~10 %
de raíces fallidas. Los logs reproducen el error registrado en Loki
(severity Error, exception_stacktrace, correlation con trace_id/span_id del
span fallido). Proporciones del perfil de 7 días medido: 1 span raíz por cada
10 llamadas a procedimientos y 1 log por cada 200 spans fallidos
(LOG_EVERY_N_FAILED_SPANS, 200 por defecto).

Variables de entorno:
  OTEL_EXPORTER_OTLP_ENDPOINT      obligatoria, sin valor por defecto. Si
                                   falta, el proceso aborta con error: es el
                                   mecanismo de seguridad para no terminar
                                   enviando carga al collector de producción.
  SIMULATED_INSTANCES              instancias lógicas, 1 por defecto.
  OPS_PER_SECOND_PER_INSTANCE      ejecuciones de procedimiento por segundo
                                   por instancia, 2 por defecto. Los eventos
                                   de interfaz van en proporción 1 por cada
                                   10 ejecuciones (ratio medido).
  OTEL_EXPORT_INTERVAL_SECONDS     intervalo de exportación, 60 por defecto.
  DURATION_SECONDS                 duración de la prueba, 600 por defecto;
                                   0 corre indefinidamente.
  BUCKETS_PROMETHEUS_URL           Prometheus de donde leer los límites de
                                   los histogramas al arrancar,
                                   http://localhost:9090 por defecto.
  SIGNALS_ENABLED                  señales activas, lista separada por comas
                                   de: metrics, traces, logs. Si se define,
                                   manda sobre EMIT_TRACES y EMIT_LOGS.
  EMIT_TRACES                      1 activa las trazas (por defecto 0).
  EMIT_LOGS                        1 activa los logs (por defecto 0).
  LOG_EVERY_N_FAILED_SPANS         emite un log cada N spans fallidos,
                                   200 por defecto (perfil de 7 días). Solo
                                   para humo conviene bajarlo: con la
                                   proporción real, una prueba corta no
                                   produce ningún log.
"""

import json
import os
import random
import signal
import sys
import threading
import time
import urllib.parse
import urllib.request
import uuid

from opentelemetry import trace as trace_api
from opentelemetry.exporter.otlp.proto.grpc._log_exporter import OTLPLogExporter
from opentelemetry.exporter.otlp.proto.grpc.metric_exporter import OTLPMetricExporter
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.logs import SeverityNumber
from opentelemetry.sdk._logs import LoggerProvider
from opentelemetry.sdk._logs.export import BatchLogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace import SpanKind, Status
from opentelemetry.trace.status import StatusCode

SERVICE_NAME = "SolIntEls"
SERVICE_VERSION = "1.0.0"
DEPLOYMENT_ENVIRONMENT = "development"
METER_NAME = "SolIntEls.core"
METER_TRACER = "SolIntEls.trazas"
METER_LOGGER = "SolIntEls.logs"

# Versión y host que reportan trazas y logs, tomadas del fingerprint real:
# service.version=391 y host.name DR201J%04dBO (uno distinto por instancia).
SERVICE_VERSION_SENAL = "391"
PLANTILLA_HOST = "DR201J{:04d}BO"

# Título humano de cada formulario, tal como lo muestra la barra de título
# de la aplicación. Solo para el atributo ui.form.title de las trazas.
TITULOS_FORMA = {
    "frmRegistroSolicitudCredito": "Registro de Solicitud Crédito",
    "frmConsultaCliente": "Consulta de Cliente",
    "frmDepositoPlazo": "Depósito a Plazo",
    "frmAutorizacionDesembolso": "Autorización de Desembolso",
    "frmCierreDiario": "Cierre Diario",
    "frmListadoGarantias": "Listado de Garantías",
}

# Instrumentos que emite la aplicación. Los histogramas se mapean a su nombre
# base en Prometheus (el exporter añade el sufijo _seconds por la unidad s).
HISTOGRAMAS = {
    "core.data_access.sp.duration": "core_data_access_sp_duration_seconds",
    "core.ui_event.duration": "core_ui_event_duration_seconds",
    "core.ui_operation.duration": "core_ui_operation_duration_seconds",
}

# Límites por defecto de los histogramas, tomados del perfil medido en
# producción (7 días, ~1 usuario). Se usan solo si no se pueden leer del
# Prometheus real; en ese caso el arranque imprime un aviso claro.
LIMITES_POR_DEFECTO = {
    "core.data_access.sp.duration": [
        0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.15, 0.2, 0.25, 0.4, 0.5,
        0.75, 1, 1.5, 2, 2.5, 5, 10, 20, 30, 60, 120,
    ],
    "core.ui_event.duration": [
        0.016, 0.05, 0.1, 0.4, 1, 2, 5, 7.5, 10, 15, 30, 60, 120, 300,
    ],
    "core.ui_operation.duration": [
        0.1, 0.4, 1, 2, 5, 7.5, 10, 15, 30, 60, 120, 300, 600, 1200,
        1800, 3600, 7200,
    ],
}

# Ratio de eventos de interfaz respecto de ejecuciones de procedimiento:
# aproximadamente 1 evento de UI por cada 10 llamadas a procedimientos.
RATIO_UI = 0.1

# Catálogo sintético. Con semilla fija para que la prueba sea reproducible.
SEMILLA_CATALOGO = 42

_stop = threading.Event()


def _manejar_senal(signo, _frame):
    _stop.set()


def _entorno_float(nombre, por_defecto):
    valor = os.environ.get(nombre, "").strip()
    if not valor:
        return por_defecto
    try:
        return float(valor)
    except ValueError:
        print(
            f"[loadgen] AVISO: {nombre}='{valor}' no es un número; se usa "
            f"{por_defecto}.",
            flush=True,
        )
        return por_defecto


def _entorno_int(nombre, por_defecto):
    return int(_entorno_float(nombre, por_defecto))


def _entorno_bool(nombre, por_defecto):
    valor = os.environ.get(nombre, "").strip().lower()
    if not valor:
        return por_defecto
    return valor in ("1", "true", "sí", "si", "yes", "on")


# ---------------------------------------------------------------------------
# Lectura de los límites de los histogramas desde el Prometheus real.
# ---------------------------------------------------------------------------

def _leer_limites(nombre_base, url_base, tiempo_agotado=10):
    """Devuelve los límites de cubo reales consultando el Prometheus real.

    Consulta: count by (le) (<metrica>_bucket), tal como se especificó, y
    deduce los cortes de las etiquetas le presentes (sin +Inf).
    """
    consulta = f"count by (le) ({nombre_base}_bucket)"
    url = (
        url_base.rstrip("/")
        + "/api/v1/query?"
        + urllib.parse.urlencode({"query": consulta})
    )
    with urllib.request.urlopen(url, timeout=tiempo_agotado) as respuesta:
        cuerpo = json.loads(respuesta.read().decode("utf-8"))
    if cuerpo.get("status") != "success":
        raise RuntimeError(str(cuerpo.get("error", "estado no exitoso")))
    cortes = set()
    for serie in cuerpo.get("data", {}).get("result", []):
        le = serie.get("metric", {}).get("le")
        if le is None or le == "+Inf":
            continue
        cortes.add(float(le))
    if not cortes:
        raise RuntimeError("la consulta no devolvió series")
    return sorted(cortes)


def _obtener_limites(url_base):
    limites = {}
    for nombre_otlp, nombre_prom in HISTOGRAMAS.items():
        try:
            limites[nombre_otlp] = _leer_limites(nombre_prom, url_base)
            origen = "leídos del Prometheus real"
        except Exception as exc:  # urllib, JSON, ausencia de series, etc.
            limites[nombre_otlp] = LIMITES_POR_DEFECTO[nombre_otlp]
            origen = "por defecto"
            print(
                f"[loadgen] AVISO: no se pudieron leer los límites de "
                f"{nombre_prom} desde {url_base} ({exc}); se usan los "
                f"{len(limites[nombre_otlp])} cortes por defecto.",
                flush=True,
            )
        cortes = limites[nombre_otlp]
        print(
            f"[loadgen] Límites {nombre_otlp}: {len(cortes)} cortes, "
            f"{cortes[0]}..{cortes[-1]} ({origen}).",
            flush=True,
        )
    return limites


# ---------------------------------------------------------------------------
# Catálogo sintético de la aplicación.
# ---------------------------------------------------------------------------

def _construir_procedimientos(total=350):
    """~350 nombres de procedimientos con prefijos y sufijos realistas."""
    prefijos = [("GEN_", 90), ("CRE_", 70), ("DEP_", 60), ("CLI_", 70), ("ADM_", 60)]
    verbos = [
        "Consulta", "Actualiza", "Registra", "Anula", "Lista",
        "Recalcula", "Valida", "Exporta", "Importa", "Concilia",
    ]
    sustantivos = [
        "Cliente", "Credito", "Deposito", "Saldo", "Movimiento",
        "Tasa", "Cuenta", "Garantia", "Referencia", "Amortizacion",
    ]
    rng = random.Random(SEMILLA_CATALOGO)
    nombres = []
    vistos = set()
    for prefijo, cantidad in prefijos:
        for _ in range(cantidad):
            base = f"{prefijo}{rng.choice(verbos)}{rng.choice(sustantivos)}"
            if base in vistos:
                base = f"{base}{len(vistos)}"
            vistos.add(base)
            sufijo = "_Sp" if rng.random() < 0.15 else "_sp"
            nombres.append(base + sufijo)
    while len(nombres) < total:
        nombres.append(f"GEN_Extra{len(nombres)}_sp")
    return nombres[:total]


def _construir_catalogo_ui():
    """~96 ternas (ui_event, ui_form, ui_control) más eventos a nivel de forma.

    Los eventos load y close son a nivel de forma: no llevan ui_control.
    Los eventos click y enter ocurren sobre un control concreto.
    """
    modulos = ["CRE.Presentacion", "CLI.Presentacion", "DEP.Presentacion", "ADM.Presentacion"]
    formas_nombres = [
        "frmRegistroSolicitudCredito", "frmConsultaCliente",
        "frmDepositoPlazo", "frmAutorizacionDesembolso",
        "frmCierreDiario", "frmListadoGarantias",
    ]
    formas = [f"{m}.{n}" for m in modulos for n in formas_nombres]
    botones = ["btnGrabar", "btnNuevo", "btnBuscar", "btnAnular", "btnExportar", "btnSalir"]
    textos = ["txtDocumento", "txtMonto", "txtCliente", "txtPlazo", "txtObservacion", "txtReferencia"]
    rng = random.Random(SEMILLA_CATALOGO)
    ternas = []
    for forma in formas:
        for evento, controles in (("click", botones), ("enter", textos)):
            for _ in range(2):
                ternas.append((evento, forma, rng.choice(controles)))
    return formas, ternas


FORMAS, TERNAS_UI = _construir_catalogo_ui()
PROCEDIMIENTOS = _construir_procedimientos()
EVENTOS_A_NIVEL_DE_FORMA = ["load", "close"]

OPERACIONES_UI = [
    "abrir_formulario", "grabar_registro", "consultar_cliente",
    "anular_operacion", "calcular_amortizacion", "exportar_reporte",
]

# Base de datos y servidor, constantes para mantener la cardinalidad cerca
# del perfil medido (~347 series de procedimientos, ~96 ternas de UI).
DB_NAMESPACE = "CoreBank"
DB_SYSTEM_NAME = "sqlserver"
SERVER_ADDRESS = "corebank-db01.desa.local"
SERVER_PORT = "1433"

# Errores SQL Server plausibles: (db_response_status_code, error.type).
ERRORES_SQL = [
    ("HYT00", "timeout"),
    ("40001", "deadlock"),
    ("08001", "connection"),
    ("42S02", "object_not_found"),
    ("23000", "integrity_violation"),
]

# Duración por tipo de evento: (media en s de la lognormal, sigma).
DURACION_UI = {
    "click": (0.3, 1.0),
    "enter": (1.5, 1.0),
    "load": (2.0, 0.8),
    "close": (0.8, 0.7),
}
DURACION_OPERACION = (1.2, 1.0)
DURACION_SP = (0.09, 1.2)
PROBABILIDAD_ERROR_SP = 0.04

# --- Trazas ---
# Tasa de raíces fallidas: alrededor del 10 % de los spans raíz terminan en
# error, para ejercitar el camino de error de Tempo.
PROBABILIDAD_ERROR_RAIZ = 0.10
# Hijos por span raíz: las llamadas a procedimiento que hizo el evento de UI.
HIJOS_POR_RAIZ = (1, 3)
# Fracción del padre que ocupa cada hijo; la suma se queda forzada por debajo
# de 1 para que el árbol sea coherente (los hijos caben en el padre).
FRACCION_HIJO = (0.05, 0.25)
# Errores SQL Server plausibles en trazas: código numérico del motor
# (deadlock 1205, timeout -2, objeto no encontrado 208, duplicado 2627,
# error de negocio 50001).
ERRORES_SQL_TRAZA = [1205, 50001, -2, 208, 2627]
# Excepción .NET que la capa de datos deja escapar, tal como llega a Tempo.
EXCEPTION_TYPE_SQL = "System.Data.SqlClient.SqlException"

# --- Logs ---
# Un log cada N spans fallidos, según el fingerprint de 7 días medido
# (6 213 623 puntos métricos : 49 288 spans : 10 logs).
LOG_CADA_N_FALLIDOS = 200
# Origen del registro de error en la capa de negocio.
ORIGEN_ERROR = "clsCNError.RegistrarError"
# Tipos de error de la clasificación interna (01 base, 02 motor).
TIPOS_ERROR_LOG = ["01", "02"]


def _duracion_lognormal(rng, media, sigma, minimo, maximo):
    return min(max(rng.lognormvariate(media, sigma), minimo), maximo)


# ---------------------------------------------------------------------------
# Instancia lógica de la aplicación.
# ---------------------------------------------------------------------------

class Instancia:
    """Una instancia lógica: su propio MeterProvider y service.instance.id.

    Con las señales trazas/logs activadas, lleva además su propio
    TracerProvider y su propio LoggerProvider con la misma identidad de
    instancia, host.name propio (DR201J%04dBO) y service.version=391, tal
    como llegan a Tempo y Loki desde la aplicación real.
    """

    def __init__(self, endpoint, intervalo_export, limites, indice,
                 emitir_trazas=False, emitir_logs=False, log_cada_n=LOG_CADA_N_FALLIDOS):
        self.indice = indice
        self.id_instancia = str(uuid.uuid4())
        self.host = PLANTILLA_HOST.format(indice)
        # Identidad de negocio fija por instancia: cada escritorio es un
        # usuario distinto de una agencia distinta.
        rng_identidad = random.Random(SEMILLA_CATALOGO + indice)
        self.usuario_id = rng_identidad.randint(1000, 9999)
        self.agencia_id = rng_identidad.randint(1, 99)
        self.resource = Resource.create({
            "service.name": SERVICE_NAME,
            "service.version": SERVICE_VERSION,
            "deployment.environment": DEPLOYMENT_ENVIRONMENT,
            "service.instance.id": self.id_instancia,
        })
        exporter = OTLPMetricExporter(
            endpoint=endpoint,
            insecure=not endpoint.lower().startswith("https://"),
        )
        lector = PeriodicExportingMetricReader(
            exporter,
            export_interval_millis=int(intervalo_export * 1000),
            export_timeout_millis=30000,
        )
        self.provider = MeterProvider(resource=self.resource, metric_readers=[lector])
        meter = self.provider.get_meter(METER_NAME)
        self.sp_duration = meter.create_histogram(
            "core.data_access.sp.duration",
            unit="s",
            description="Duración de ejecución de procedimientos almacenados.",
            advisory={"explicit_bucket_boundaries": limites["core.data_access.sp.duration"]},
        )
        self.ui_event_count = meter.create_counter(
            "core.ui_event.count",
            unit="{event}",
            description="Eventos de interfaz registrados.",
        )
        self.ui_event_duration = meter.create_histogram(
            "core.ui_event.duration",
            unit="s",
            description="Duración de los eventos de interfaz.",
            advisory={"explicit_bucket_boundaries": limites["core.ui_event.duration"]},
        )
        self.ui_operation_duration = meter.create_histogram(
            "core.ui_operation.duration",
            unit="s",
            description="Duración de las operaciones de negocio de la interfaz.",
            advisory={"explicit_bucket_boundaries": limites["core.ui_operation.duration"]},
        )
        self.error_count = meter.create_counter(
            "core.error.count",
            description="Contador de errores de la aplicación.",
        )

        self.tracer = None
        self.provider_trazas = None
        self.logger = None
        self.provider_logs = None
        # Contador compartido de spans fallidos del proceso: la emisión de
        # logs se decide contra él (un log cada log_cada_n fallidos).
        self.fallidos_proceso = [0]
        # Contador de logs realmente emitidos, para el resumen por minuto.
        self.logs_emitidos = [0]
        self.log_cada_n = max(1, log_cada_n)
        self.emitir_trazas = emitir_trazas
        self.emitir_logs = emitir_logs

        if emitir_trazas or emitir_logs:
            # Identidad de trazas/logs: misma instancia y host que las
            # métricas, pero con la versión y el host del fingerprint real.
            recurso_senal = Resource.create({
                "service.name": SERVICE_NAME,
                "service.version": SERVICE_VERSION_SENAL,
                "deployment.environment": DEPLOYMENT_ENVIRONMENT,
                "service.instance.id": self.id_instancia,
                "host.name": self.host,
            })
            inseguro = not endpoint.lower().startswith("https://")
        if emitir_trazas:
            self.provider_trazas = TracerProvider(resource=recurso_senal)
            self.provider_trazas.add_span_processor(
                BatchSpanProcessor(OTLPSpanExporter(endpoint=endpoint, insecure=inseguro))
            )
            self.tracer = self.provider_trazas.get_tracer(METER_TRACER)
        if emitir_logs:
            self.provider_logs = LoggerProvider(resource=recurso_senal)
            self.provider_logs.add_log_record_processor(
                BatchLogRecordProcessor(OTLPLogExporter(endpoint=endpoint, insecure=inseguro))
            )
            self.logger = self.provider_logs.get_logger(METER_LOGGER)

    def registrar_sp(self, rng):
        """Una ejecución de procedimiento; devuelve 1 si terminó en error."""
        atributos = {
            "db_stored_procedure_name": rng.choice(PROCEDIMIENTOS),
            "db_namespace": DB_NAMESPACE,
            "db_system_name": DB_SYSTEM_NAME,
            "server_address": SERVER_ADDRESS,
            "server_port": SERVER_PORT,
        }
        duracion = _duracion_lognormal(rng, *DURACION_SP, 0.0005, 1800.0)
        if rng.random() < PROBABILIDAD_ERROR_SP:
            codigo, tipo = rng.choice(ERRORES_SQL)
            atributos["db_response_status_code"] = codigo
            atributos["error.type"] = tipo
            atributos["status"] = "error"
            self.sp_duration.record(duracion, atributos)
            self.error_count.add(1)
            return 1
        self.sp_duration.record(duracion, atributos)
        return 0

    def registrar_ui(self, rng):
        """Un evento de interfaz y su operación de negocio asociada."""
        if rng.random() < 0.25:
            evento = rng.choice(EVENTOS_A_NIVEL_DE_FORMA)
            forma = rng.choice(FORMAS)
            atributos = {"ui_event": evento, "ui_form": forma}
        else:
            evento, forma, control = rng.choice(TERNAS_UI)
            atributos = {"ui_event": evento, "ui_form": forma, "ui_control": control}
        media, sigma = DURACION_UI[evento]
        duracion = _duracion_lognormal(rng, media, sigma, 0.005, 7200.0)
        self.ui_event_duration.record(duracion, atributos)
        self.ui_event_count.add(1, atributos)
        self.ui_operation_duration.record(
            _duracion_lognormal(rng, *DURACION_OPERACION, 0.05, 7200.0),
            {"ui_operation": rng.choice(OPERACIONES_UI), "ui_form": forma},
        )
        return 1

    def _emitir_log_error(self, rng, span_fallido, forma, procedimiento, codigo):
        """Un registro de error en Loki, correlacionado con el span fallido.

        Reproduce la forma observada en Loki: severity Error (17), el origen
        clsCNError.RegistrarError, la excepción .NET con su pila y la
        correlación por trace_id/span_id heredada del contexto del span.
        """
        self.logs_emitidos[0] += 1
        mensaje = (
            f"Error {codigo} al ejecutar el procedimiento {procedimiento}: "
            "El tiempo de espera expiró antes de completar la operación."
        )
        pila = (
            "   at System.Data.SqlClient.SqlCommand.InternalExecuteNonQuery"
            "(TaskCompletionSource`1 completion, String methodName, Boolean sendToPipe)\n"
            f"   at CoreBank.Datos.clsCNDatos.EjecutarProcedimiento(String procedimiento, "
            f"Dictionary`2 parametros) in {forma}.cs:line {rng.randint(80, 900)}\n"
            "   at CoreBank.Negocio.clsCNNegocio.GrabarOperacion()"
        )
        self.logger.emit(
            timestamp=time.time_ns(),
            context=trace_api.set_span_in_context(span_fallido),
            severity_number=SeverityNumber.ERROR,
            severity_text="Error",
            body=mensaje,
            attributes={
                "error_type": rng.choice(TIPOS_ERROR_LOG),
                "error_origin": ORIGEN_ERROR,
                "exception_type": EXCEPTION_TYPE_SQL,
                "exception_message": mensaje,
                "exception_stacktrace": pila,
                "form": forma,
                "module": forma.rsplit(".", 1)[0],
                "object": procedimiento,
                "line": rng.randint(20, 900),
                "app_usuario_id": self.usuario_id,
                "app_agencia_id": self.agencia_id,
                "flags": 0,
            },
        )

    def registrar_traza(self, rng):
        """Un evento de interfaz como span raíz, con sus hijos de procedimiento.

        Devuelve (total_spans, spans_fallidos) generados. La duración de los
        hijos es una fracción del padre y su suma queda por debajo del total,
        de modo que el árbol es coherente. Alrededor del 10 % de las raíces
        falla: el hijo designado termina en SqlException y la raíz hereda el
        estado ERROR. El log correlacionado, si toca, sale del span fallido.
        """
        if rng.random() < 0.25:
            evento = rng.choice(EVENTOS_A_NIVEL_DE_FORMA)
            forma = rng.choice(FORMAS)
            # load y close son a nivel de forma: sin ui.control.
            atributos_raiz = {"ui.event": evento, "ui.form": forma}
        else:
            evento, forma, control = rng.choice(TERNAS_UI)
            atributos_raiz = {
                "ui.event": evento,
                "ui.form": forma,
                "ui.control": control,
            }
        nombre_forma = forma.rsplit(".", 1)[-1]
        atributos_raiz["ui.form.title"] = TITULOS_FORMA.get(nombre_forma, nombre_forma)
        atributos_raiz["app.usuario.id"] = self.usuario_id
        atributos_raiz["app.agencia.id"] = self.agencia_id

        duracion_raiz = _duracion_lognormal(rng, *DURACION_UI[evento], 0.005, 7200.0)
        falla_raiz = rng.random() < PROBABILIDAD_ERROR_RAIZ
        n_hijos = rng.randint(*HIJOS_POR_RAIZ)
        fracciones = [rng.uniform(*FRACCION_HIJO) for _ in range(n_hijos)]
        total = sum(fracciones)
        if total >= 0.9:
            fracciones = [f * (0.9 / total) for f in fracciones]
        indice_fallido = rng.randrange(n_hijos) if falla_raiz else -1

        total_spans = 1
        fallidos = 0
        inicio = time.time_ns()
        span_raiz = self.tracer.start_span(
            f"ui.{evento} {forma}",
            attributes=atributos_raiz,
            kind=SpanKind.INTERNAL,
            start_time=inicio,
        )
        try:
            contexto_raiz = trace_api.set_span_in_context(span_raiz)
            desplazamiento = 0.0
            for i, fraccion in enumerate(fracciones):
                procedimiento = rng.choice(PROCEDIMIENTOS)
                atributos_hijo = {
                    "db.stored_procedure.name": procedimiento,
                    "db.namespace": DB_NAMESPACE,
                    "db.system.name": "mssql",
                    "server.address": SERVER_ADDRESS,
                    "server.port": 1433,
                }
                duracion_hijo = fraccion * duracion_raiz
                t_hijo = inicio + int(desplazamiento * 1e9)
                fin_hijo = t_hijo + int(duracion_hijo * 1e9)
                desplazamiento += duracion_hijo
                hijo = self.tracer.start_span(
                    procedimiento,
                    context=contexto_raiz,
                    kind=SpanKind.CLIENT,
                    attributes=atributos_hijo,
                    start_time=t_hijo,
                )
                if i == indice_fallido:
                    codigo = rng.choice(ERRORES_SQL_TRAZA)
                    hijo.set_attribute("db.response.status_code", codigo)
                    hijo.set_attribute("error.type", EXCEPTION_TYPE_SQL)
                    hijo.set_status(
                        Status(StatusCode.ERROR, f"{EXCEPTION_TYPE_SQL} ({codigo})")
                    )
                    fallidos += 1
                    self.fallidos_proceso[0] += 1
                    if (
                        self.emitir_logs
                        and self.fallidos_proceso[0] % self.log_cada_n == 0
                    ):
                        self._emitir_log_error(
                            rng, hijo, forma, procedimiento, codigo
                        )
                hijo.end(end_time=fin_hijo)
                total_spans += 1
            if falla_raiz:
                span_raiz.set_status(
                    Status(StatusCode.ERROR, "El evento de interfaz terminó en error")
                )
                fallidos += 1
                self.fallidos_proceso[0] += 1
        finally:
            span_raiz.end(end_time=inicio + int(duracion_raiz * 1e9))
        return total_spans, fallidos

    def cerrar(self):
        self.provider.shutdown()
        if self.provider_trazas is not None:
            self.provider_trazas.shutdown()
        if self.provider_logs is not None:
            self.provider_logs.shutdown()


# ---------------------------------------------------------------------------
# Bucle principal.
# ---------------------------------------------------------------------------

def main():
    endpoint = os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT", "").strip()
    if not endpoint:
        print(
            "[loadgen] ERROR: falta OTEL_EXPORTER_OTLP_ENDPOINT. Por diseño no "
            "hay valor por defecto: apúntalo al collector de la prueba aislada "
            "(por ejemplo http://localhost:14317) y nunca al de producción.",
            file=sys.stderr,
            flush=True,
        )
        return 2

    instancias_n = _entorno_int("SIMULATED_INSTANCES", 1)
    ops_por_segundo = _entorno_float("OPS_PER_SECOND_PER_INSTANCE", 2.0)
    intervalo_export = _entorno_float("OTEL_EXPORT_INTERVAL_SECONDS", 60.0)
    duracion = _entorno_float("DURATION_SECONDS", 600.0)
    url_limites = os.environ.get("BUCKETS_PROMETHEUS_URL", "http://localhost:9090").strip()

    # Señales activas. SIGNALS_ENABLED manda si está definido; si no, EMIT_TRACES
    # y EMIT_LOGS activan cada señal sobre la base siempre presente: métricas.
    senales = {"metrics"}
    senales_texto = os.environ.get("SIGNALS_ENABLED", "").strip().lower()
    if senales_texto:
        for token in senales_texto.split(","):
            token = token.strip()
            if not token:
                continue
            if token not in ("metrics", "traces", "logs"):
                print(
                    f"[loadgen] AVISO: señal desconocida en SIGNALS_ENABLED: "
                    f"'{token}' (válidas: metrics, traces, logs). Se ignora.",
                    flush=True,
                )
                continue
            senales.add(token)
    else:
        if _entorno_bool("EMIT_TRACES", False):
            senales.add("traces")
        if _entorno_bool("EMIT_LOGS", False):
            senales.add("logs")
    emitir_trazas = "traces" in senales
    emitir_logs = "logs" in senales
    log_cada_n = _entorno_int("LOG_EVERY_N_FAILED_SPANS", LOG_CADA_N_FALLIDOS)
    if emitir_logs and log_cada_n != LOG_CADA_N_FALLIDOS:
        print(
            f"[loadgen] AVISO: LOG_EVERY_N_FAILED_SPANS={log_cada_n} altera la "
            "proporción del fingerprint medido (200). Úsalo solo para humo.",
            flush=True,
        )

    if instancias_n < 1:
        print("[loadgen] ERROR: SIMULATED_INSTANCES debe ser >= 1.", file=sys.stderr, flush=True)
        return 2

    print(
        f"[loadgen] endpoint={endpoint} instancias={instancias_n} "
        f"ops/seg/instancia={ops_por_segundo} intervalo_export={intervalo_export}s "
        f"duracion={'indefinida' if duracion == 0 else f'{duracion}s'} "
        f"senales={sorted(senales)} log_cada_n={log_cada_n}",
        flush=True,
    )

    limites = _obtener_limites(url_limites)

    instancias = [
        Instancia(
            endpoint,
            intervalo_export,
            limites,
            i + 1,
            emitir_trazas=emitir_trazas,
            emitir_logs=emitir_logs,
            log_cada_n=log_cada_n,
        )
        for i in range(instancias_n)
    ]
    print(
        f"[loadgen] {instancias_n} instancias lógicas creadas, cada una con su "
        "propio service.instance.id.",
        flush=True,
    )

    signal.signal(signal.SIGTERM, _manejar_senal)
    signal.signal(signal.SIGINT, _manejar_senal)

    rng = random.Random()
    acumulador_sp = 0.0
    acumulador_ui = 0.0
    total_sp = 0
    total_ui = 0
    total_errores = 0
    total_spans = 0
    total_fallidos = 0
    total_logs = 0
    minuto = 0
    inicio = time.monotonic()
    ultima_marca = inicio

    while not _stop.is_set() and (duracion == 0 or time.monotonic() - inicio < duracion):
        acumulador_sp += ops_por_segundo
        acumulador_ui += ops_por_segundo * RATIO_UI
        n_sp = int(acumulador_sp)
        n_ui = int(acumulador_ui)
        acumulador_sp -= n_sp
        acumulador_ui -= n_ui
        errores = 0
        if n_sp or n_ui:
            for instancia in instancias:
                for _ in range(n_sp):
                    errores += instancia.registrar_sp(rng)
                for _ in range(n_ui):
                    total_ui += instancia.registrar_ui(rng)
                    if emitir_trazas:
                        spans, fallidos = instancia.registrar_traza(rng)
                        total_spans += spans
                        total_fallidos += fallidos
        total_sp += n_sp * instancias_n
        total_errores += errores

        if time.monotonic() - ultima_marca >= 60:
            minuto += 1
            total_logs = sum(inst.logs_emitidos[0] for inst in instancias)
            print(
                f"[loadgen] min={minuto} instancias={instancias_n} "
                f"sp={total_sp} ui={total_ui} errores={total_errores} "
                f"spans={total_spans} spans_err={total_fallidos} "
                f"logs={total_logs}",
                flush=True,
            )
            ultima_marca = time.monotonic()

        _stop.wait(1.0)

    print("[loadgen] Cerrando instancias y vaciando buffers de exportación...", flush=True)
    for instancia in instancias:
        try:
            instancia.cerrar()
        except Exception as exc:
            print(f"[loadgen] AVISO: error al cerrar una instancia: {exc}", flush=True)
    total_logs = sum(inst.logs_emitidos[0] for inst in instancias)
    print(
        f"[loadgen] Fin: instancias={instancias_n} sp={total_sp} "
        f"ui={total_ui} errores={total_errores} spans={total_spans} "
        f"spans_err={total_fallidos} logs={total_logs}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())