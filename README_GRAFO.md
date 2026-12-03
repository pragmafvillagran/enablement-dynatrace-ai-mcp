## Grafo de Ejecución de LangChain (Vista Ampliada)

```mermaid
flowchart TB
    %% Estilos
    classDef input fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#fff
    classDef guard fill:#7f1d1d,stroke:#f87171,stroke-width:2px,color:#fff
    classDef lc fill:#1e3a8a,stroke:#60a5fa,stroke-width:2px,color:#fff
    classDef ollama fill:#3730a3,stroke:#818cf8,stroke-width:2px,color:#fff
    classDef dt fill:#14532d,stroke:#4ade80,stroke-width:2px,color:#fff

    User(["👤 Usuario (POST /chat)"]):::input
    Guard{"🛡️ ai_guardrails"}:::guard
    Block(["⛔ Respuesta de Bloqueo"]):::guard

    User --> Guard
    Guard -- "Bloqueado" --> Block

    subgraph LangChain ["🔗 Pipeline RAG con LangChain"]
        direction TB
        Embed["🔢 1. OllamaEmbeddings (all-minilm)"]:::ollama
        Chroma[("🗄️ 2. ChromaDB (Top 3 docs)")]:::lc
        Prompt["📝 3. ChatPromptTemplate ({context})"]:::lc
        LLM["🧠 4. ChatOllama (granite4.1:3b)"]:::ollama
        Parser["🧹 5. StrOutputParser"]:::lc

        Embed --> Chroma --> Prompt -- "|" --> LLM -- "|" --> Parser
    end

    Guard -- "Permitido" --> Embed
    Out(["✅ ChatResponse (Texto + Fuentes)"]):::input
    Parser --> Out

    DT[("☁️ Dynatrace AI Observability")]:::dt
    Guard -. "Span Guardrail" .-> DT
    LangChain -. "Spans LangChain" .-> DT
```
