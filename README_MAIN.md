# Arquitectura y Funcionamiento del Asistente RAG con Dynatrace AI Observability

Este documento explica el funcionamiento interno de la aplicación (`main.py`), su ejecución en entorno local mediante **Ollama** y su integración de telemetría con **Dynatrace**.

---

## 1. Visión General del Sistema

La aplicación es un sistema **RAG (Generación Aumentada por Recuperación)** que se ejecuta de forma local en tu máquina y envía toda su telemetría interna (trazas, latencia, búsqueda vectorial y consumo de tokens) hacia **Dynatrace** en tiempo real mediante **OpenLLMetry (Traceloop)**.

> **Nota de arquitectura:** Este programa **envía** datos de monitoreo *hacia* Dynatrace; no consulta métricas ni logs *desde* Dynatrace. Su fuente de conocimiento para responder preguntas es una base de datos vectorial local.

### Componentes principales que se inician al ejecutar `python main.py`:
1. **Servidor Web (FastAPI):** Expone una API REST en `http://localhost:8000` junto con una interfaz web estática (`/`) y documentación interactiva (`/docs`).
2. **Base de Datos Vectorial Local (ChromaDB):** Almacena documentos en el directorio `./chroma_db`, transformando los textos en vectores numéricos mediante el modelo de embeddings configurado.
3. **Instrumentación y Telemetría (OpenLLMetry / Traceloop):** Captura cada etapa de ejecución del flujo de IA y la transmite mediante el protocolo OTLP hacia el endpoint de Dynatrace (`DT_ENDPOINT`).

---

## 2. Configuración Actual del Entorno (Ollama)

El sistema está configurado para operar de forma 100% local, privada y sin costos por consumo de API externa:

* **`LLM_PROVIDER=ollama`**: Indica a `llm_factory.py` que utilice el motor local de Ollama.
* **`LLM_MODEL=granite4.1:3b`**: Modelo de lenguaje encargado de razonar y redactar las respuestas finales.
* **`EMBEDDING_MODEL=all-minilm`**: Modelo ligero encargado de convertir tanto los documentos como las preguntas del usuario en vectores matemáticos para realizar búsquedas semánticas.

---

## 3. Flujo de Ejecución Paso a Paso (`POST /chat`)

Cada vez que un usuario envía una consulta al sistema, se ejecuta la siguiente secuencia instrumentada:

```text
[Usuario] ──▶ [FastAPI /chat] ──▶ [1. Búsqueda Vectorial (ChromaDB + all-minilm)]
                                           │
                                           ▼ (Top 3 fragmentos relevantes)
[Dynatrace] ◀── (Trazas OTLP) ── [2. Generación LLM (Ollama + granite4.1:3b)]
```

1. **Inicio de Traza Principal (`@workflow(name="rag_chat_workflow")`):**
   * Traceloop inicia una traza distribuida en Dynatrace.
   * Registra metadatos de asociación como la pregunta del usuario (`user.question`) y el proveedor de IA (`llm.provider = ollama`).
2. **Recuperación de Contexto (`@task(name="vector_search")`):**
   * Si `use_rag` está activo (`True`), la pregunta se vectoriza con `all-minilm`.
   * Se buscan en `ChromaDB` los **3 fragmentos de texto más similares** (`k=3`).
3. **Construcción del Prompt:**
   * Los fragmentos recuperados se inyectan dentro de la variable `{context}` de la plantilla `RAG_SYSTEM_PROMPT`.
4. **Inferencia con el Modelo (`@task(name="llm_generation")`):**
   * El prompt completo se envía al modelo local **`granite4.1:3b`** en Ollama.
   * El modelo genera una respuesta fundamentada en el contexto entregado.
5. **Envío de Telemetría a Dynatrace:**
   * Se devuelve la respuesta al usuario y se reportan a Dynatrace las métricas de latencia por etapa, documentos recuperados, conteo de tokens y posibles errores.

---

## 4. Endpoints Disponibles en la API

| Método | Ruta | Descripción |
| :--- | :--- | :--- |
| `GET` | `/` | Sirve la interfaz web de chat (`static/index.html`). |
| `POST` | `/chat` | Procesa una pregunta (`message`), busca contexto si `use_rag=true` y devuelve la respuesta del LLM. |
| `POST` | `/documents` | Ingesta nuevo conocimiento: divide el texto en bloques (`chunk_size=1000`, `overlap=200`) y los guarda en ChromaDB. |
| `GET` | `/documents` | Devuelve el total de fragmentos almacenados actualmente en la base vectorial. |
| `DELETE` | `/documents` | Elimina todos los registros de ChromaDB y reinicia la colección. |
| `GET` | `/health` | Verifica el estado del servicio, el modelo activo y si la conexión con Dynatrace está habilitada. |

---

## 5. Relación con Microsoft Copilot

Al integrar este proyecto con **Microsoft Copilot Studio**, existen dos enfoques arquitectónicos posibles según el objetivo funcional:

* **Enfoque 1: Base de Conocimiento Privada Monitoreada (Usa este `main.py`)**
  * Copilot envía las preguntas de los usuarios al endpoint `POST /chat`.
  * Tu entorno local con `granite4.1:3b` responde usando los documentos cargados en `ChromaDB`.
  * Dynatrace monitorea el rendimiento, la calidad y el uso del agente en tiempo real.
* **Enfoque 2: Consulta en Vivo de Datos de Dynatrace (Requiere herramientas adicionales)**
  * Para que Copilot consulte métricas, problemas de Davis AI o logs reales dentro de Dynatrace, se debe conectar el **Dynatrace MCP Server** o crear endpoints adicionales en Python que consulten la API de Dynatrace (Grail / DQL).
