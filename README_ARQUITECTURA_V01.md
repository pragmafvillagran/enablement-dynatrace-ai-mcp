## Diagrama de Arquitectura del Sistema

```mermaid
flowchart TB
    %% Estilos
    classDef user fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#fff
    classDef fastapi fill:#0f766e,stroke:#2dd4bf,stroke-width:2px,color:#fff
    classDef ollama fill:#3730a3,stroke:#818cf8,stroke-width:2px,color:#fff
    classDef db fill:#7c2d12,stroke:#fb923c,stroke-width:2px,color:#fff
    classDef dt fill:#14532d,stroke:#4ade80,stroke-width:2px,color:#fff

    User(["👤 Usuario / Microsoft Copilot Studio"]):::user

    subgraph LocalHost ["💻 Entorno Local (Python / FastAPI - Puerto 8000)"]
        direction TB
        API["⚡ FastAPI Server (main.py)<br/>Endpoints: /chat, /documents, /health"]:::fastapi
        Workflow["🔄 Traceloop Workflow<br/>(@workflow: rag_chat_workflow)"]:::fastapi
        
        subgraph OllamaEngine ["🦙 Motor Local Ollama"]
            Embed["🔢 Embeddings<br/>(all-minilm)"]:::ollama
            LLM["🧠 Modelo Generativo<br/>(granite4.1:3b)"]:::ollama
        end

        Chroma[("🗄️ ChromaDB Local<br/>(./chroma_db)")]:::db
        OTel["📡 OpenLLMetry SDK<br/>(Traceloop Exporter)"]:::fastapi
    end

    subgraph DynatraceCloud ["☁️ Dynatrace SaaS"]
        DT_API["📥 Endpoint OTLP<br/>(/api/v2/otlp)"]:::dt
        Grail[("🏛️ Grail Data Lakehouse<br/>& Davis AI")]:::dt
        Dash["📊 AI Observability<br/>(Trazas, Tokens, Latencia)"]:::dt
    end

    %% Flujo Principal de Consulta
    User -- "1. POST /chat (pregunta)" --> API
    API -- "2. Inicia Traza" --> Workflow
    Workflow -- "3. Vectoriza pregunta" --> Embed
    Embed -- "4. Búsqueda semántica (k=3)" --> Chroma
    Chroma -. "5. Top 3 fragmentos" .-> Workflow
    Workflow -- "6. Prompt + Contexto" --> LLM
    LLM -. "7. Respuesta generada" .-> API
    API -. "8. JSON Response" .-> User

    %% Flujo de Telemetría
    Workflow -. "Spans & Métricas" .-> OTel
    OTel -- "9. Envío asíncrono (HTTPS / OTLP)" --> DT_API
    DT_API --> Grail
    Grail --> Dash
```
