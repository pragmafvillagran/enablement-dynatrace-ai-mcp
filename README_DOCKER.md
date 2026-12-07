# App RAG en contenedor (base para la demo de Software Delivery)

La app FastAPI corre en Docker. **Ollama y Granite siguen en tu máquina**: el contenedor los alcanza por `host.docker.internal`.

## Qué cambió

| Archivo | Cambio |
|---|---|
| `app/Dockerfile` | Imagen `python:3.12-slim`, usuario sin privilegios, healthcheck sobre `/health`, versión como label OCI |
| `app/.dockerignore` | Evita copiar `.env` y artefactos locales a la imagen |
| `app/constraints.txt` | Fija `traceloop-sdk` y OpenTelemetry: sin esto la imagen se construye hoy con versiones incompatibles y la app no arranca |
| `docker-compose.yml` | Levanta la app con las variables de la demo y conexión a Ollama del host |
| `app/main.py` | `service.version` y `deployment.environment` en la telemetría, spans HTTP de FastAPI, release defectuosa con `DEMO_FAULT`, versión en `/health` |
| `app/fault_injection/simulator.py` | `simular_falla()` acepta un escenario fijo (sin argumento sigue siendo aleatorio, como el checkbox) |

## Requisitos

1. Docker Desktop (Windows/macOS) o Docker Engine + plugin compose (Linux).
2. Ollama corriendo con los modelos descargados.
   - **Linux:** Ollama debe escuchar en todas las interfaces: `OLLAMA_HOST=0.0.0.0 ollama serve`.
3. Un `.env` en la raíz del repo (junto a `docker-compose.yml`), por ejemplo:

```env
DT_ENDPOINT=https://<env-id>.live.dynatrace.com/api/v2/otlp
DT_API_TOKEN=<token con los scopes de la sección "Permisos del token">
ATTENDEE_ID=fvillagran
LLM_PROVIDER=ollama
LLM_MODEL=granite4.1:3b
EMBEDDING_MODEL=<tu modelo de embeddings en Ollama>
```

No pongas `APP_VERSION`, `DEMO_FAULT`, `DEMO_FAULT_RATE` ni `OLLAMA_BASE_URL` en el `.env`: los define compose (y luego el pipeline).

## Permisos del token de Dynatrace

`DT_API_TOKEN` es un access token (Dynatrace > Access Tokens) con estos scopes:

| Nombre en la UI | Scope | Lo usa |
|---|---|---|
| Ingest OpenTelemetry traces | `openTelemetryTrace.ingest` | La app: trazas de FastAPI, LangChain y el LLM |
| Ingest metrics | `metrics.ingest` | La app: métricas de OpenLLMetry (tokens, latencias) |
| Ingest logs | `logs.ingest` | La app: logs exportados por OTLP |
| OpenPipeline - Ingest Events, Software Development Lifecycle | `openpipeline.events_sdlc` | Scripts de `deliver/` y el pipeline: eventos de deployment |

**Recomendado: dos tokens.** El de la app (`DT_API_TOKEN`, tres scopes de ingesta) va en `.env` y viaja dentro del contenedor. El de delivery (`DT_SDLC_TOKEN`, solo `openpipeline.events_sdlc`) va en **`.env.deliver`**, que leen únicamente los scripts de `deliver/`: Compose no lo carga y está en `.gitignore`. Así, si se filtra el token del contenedor, no sirve para registrar deployments falsos.

```powershell
Copy-Item .env.deliver.template .env.deliver   # y completar DT_SDLC_TOKEN
```

Si no existe `.env.deliver`, los scripts usan `DT_API_TOKEN` (que entonces necesita los cuatro scopes).

Para agregar scopes a un token existente, lo más simple es generar uno nuevo con todos los scopes y reemplazarlo en el `.env`; luego volver a desplegar para que el contenedor lo tome.

## Levantar la versión 1.0.0

PowerShell:

```powershell
$env:APP_VERSION="1.0.0"; $env:DEPLOYMENT_ENV="demo"
docker compose up -d --build
docker compose ps          # esperar estado "healthy"
Invoke-RestMethod http://localhost:8000/health
```

bash:

```bash
APP_VERSION=1.0.0 DEPLOYMENT_ENV=demo docker compose up -d --build
docker compose ps
curl -s http://localhost:8000/health
```

`/health` debe mostrar `"version": "1.0.0"` y `"demo_fault": "none"`. La UI del chat sigue en http://localhost:8000.

## Simular una release defectuosa

```powershell
$env:APP_VERSION="1.1.0"; $env:DEMO_FAULT="latencia"; $env:DEMO_FAULT_RATE="0.3"
docker compose up -d --build
```

Usa los escenarios de tu módulo `fault_injection`, sobre una fracción `DEMO_FAULT_RATE` de las consultas:

- `latencia`: 5 a 10 s extra.
- `timeout_vectorstore` o `error_llm`: la consulta responde HTTP 500.
- `aleatorio`: cualquiera de los tres.

El checkbox "simular errores" de la UI sigue funcionando igual.

Volver a la versión buena (rollback):

```powershell
$env:APP_VERSION="1.0.0"; $env:DEMO_FAULT="none"
docker compose up -d          # sin --build: reutiliza la imagen funcionario-rag:1.0.0
```

## Verificar en Dynatrace

El servicio mantiene su nombre `ai-chat-service-<ATTENDEE_ID>` (por ejemplo `ai-chat-service-fvillagran`). Se puede cambiar con `OTEL_SERVICE_NAME`.

```dql
fetch spans, from: now()-30m
| filter service.name == "ai-chat-service-fvillagran"
| summarize spans = count(), by: {service.version, span.kind}
```

Si `service.version` sale vacío, revisar con `fetch spans | filter service.name == "ai-chat-service-fvillagran" | limit 1` cómo quedó el atributo en Grail.
