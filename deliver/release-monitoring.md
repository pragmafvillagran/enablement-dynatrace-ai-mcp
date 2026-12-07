# Release monitoring: comparar versiones de la app RAG

Capítulo de la demo de Software Delivery. Objetivo: mostrar que cada versión desplegada deja evidencia propia en Dynatrace y que se puede comparar v1.0.0 contra v1.1.0 con datos.

## Cómo llega la versión a Dynatrace

| Mecanismo | Qué aporta | Estado en esta app |
|---|---|---|
| Atributos OpenTelemetry `service.version`, `deployment.release_version`, `deployment.release_stage` | Cada span y log lleva la versión: se puede filtrar y comparar | Activo (`app/main.py`) |
| SDLC event `deployment finished` | Marca cuándo entró cada versión y si el deploy fue exitoso; alimenta el dashboard de Release monitoring | Activo (`deliver/scripts/send-deployment-event.ps1`) |
| Variables `DT_RELEASE_*` o labels de Kubernetes con OneAgent | Inventario de releases ligado a procesos, problemas y vulnerabilidades | No aplica: la app es solo OpenTelemetry. Mencionarlo como lo que se obtiene en un cluster con OneAgent (p. ej. OpenShift) |

## Preparación (una vez)

Los scripts reutilizan la configuración de AI Observability del `.env`:

- La URL del ambiente se deriva de `DT_ENDPOINT` (`https://<env-id>.live.dynatrace.com/api/v2/otlp`).
- El token es `DT_API_TOKEN`, que además de los scopes de OpenTelemetry necesita **`openpipeline.events_sdlc`**. La lista completa está en [README_DOCKER.md › Permisos del token](../README_DOCKER.md#permisos-del-token-de-dynatrace).

Recomendado: token separado solo con `openpipeline.events_sdlc`, guardado como `DT_SDLC_TOKEN` en `.env.deliver` (copiar desde `.env.deliver.template`). Compose no lee ese archivo, así que el token no llega al contenedor.

## Ensayo de la demo (PowerShell, desde la raíz del repo)

`deploy-local.ps1` calcula la versión solo: toma la que está corriendo (o la mayor imagen local) y la incrementa con `-Bump patch|minor|major` (por defecto `patch`). Si no hay ninguna, parte en `1.0.0`. Cada deploy exitoso queda en `deliver/.history` (ignorado por Git), que usa `-Rollback`.

```powershell
# 1. Versión buena + tráfico (primera vez: 1.0.0)
.\deliver\scripts\deploy-local.ps1
.\deliver\scripts\generate-traffic.ps1 -Minutes 5

# 2. Versión nueva con una regresión de latencia + tráfico (1.0.0 -> 1.1.0)
.\deliver\scripts\deploy-local.ps1 -Bump minor -Fault latencia -FaultRate 0.3
.\deliver\scripts\generate-traffic.ps1 -Minutes 5

# 3. Rollback: vuelve a la versión anterior sin reconstruir
.\deliver\scripts\deploy-local.ps1 -Rollback
```

Retención de imágenes: después de cada deploy exitoso se conservan las 3 versiones más recientes (`-Keep N`), nunca la desplegada ni la anterior, y se limpian las imágenes sin nombre.

Para fijar una versión a mano: `-Version 1.0.0`. Para reconstruir una versión que ya existe (solo al preparar la demo): `-Rebuild`.

Si PowerShell bloquea los scripts: `Set-ExecutionPolicy -Scope Process Bypass`.

## Consultas DQL (Notebook "Release monitoring - AI Chat")

Antes de usarlas, confirmar los nombres reales de los campos:

```dql
fetch spans, from: now()-30m
| filter service.name == "ai-chat-service-fvillagran"
| limit 1
```

### 1. Deployments registrados

```dql
fetch events, from: now()-24h
| filter event.kind == "SDLC_EVENT" and event.type == "deployment"
| filter cicd.deployment.name == "ai-chat-service-fvillagran"
| fields timestamp, deployment.release_version, deployment.previous_version, deployment.rollback,
         cicd.deployment.release_stage, cicd.deployment.status, demo.fault, event.provider
| sort timestamp desc
```

### 2. Salud del endpoint /chat por versión

```dql
fetch spans, from: now()-2h
| filter service.name == "ai-chat-service-fvillagran"
| filter span.kind == "server" and http.route == "/chat"
| summarize consultas = count(),
            fallidas = countIf(request.is_failed == true),
            p50 = percentile(duration, 50),
            p95 = percentile(duration, 95),
            by: {version = deployment.release_version}
| fieldsAdd tasa_error_pct = round(100.0 * fallidas / consultas, decimals: 1)
| sort version asc
```

### 3. Latencia en el tiempo, una línea por versión

```dql
fetch spans, from: now()-2h
| filter service.name == "ai-chat-service-fvillagran"
| filter span.kind == "server" and http.route == "/chat"
| makeTimeseries p95 = percentile(duration, 95), by: {version = deployment.release_version}, interval: 1m
```

### 4. Comportamiento del LLM por versión

```dql
fetch spans, from: now()-2h
| filter service.name == "ai-chat-service-fvillagran"
| filter isNotNull(gen_ai.request.model) and gen_ai.operation.name != "guardrail"
| summarize llamadas = count(),
            p95_llm = percentile(duration, 95),
            tokens_entrada = avg(gen_ai.usage.input_tokens),
            tokens_salida = avg(gen_ai.usage.output_tokens),
            by: {version = deployment.release_version, modelo = gen_ai.request.model}
```

Si los tokens salen vacíos, OpenLLMetry puede estar usando `gen_ai.usage.prompt_tokens` / `gen_ai.usage.completion_tokens`: revisarlo con la consulta de campos.

### 5. Fallas simuladas por versión

```dql
fetch spans, from: now()-2h
| filter service.name == "ai-chat-service-fvillagran" and span.name == "simulated_fault"
| summarize fallas = count(), by: {version = deployment.release_version, escenario = app.simulated_error}
```

## Mensaje para la audiencia

"No preguntamos si el servicio está arriba. Preguntamos si **esta versión** es mejor o peor que la anterior, con datos de producción, y en qué minuto entró." Ese mismo criterio es el que después automatiza el Site Reliability Guardian como quality gate.
