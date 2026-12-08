import os
import random
import logging
import warnings
from pathlib import Path
from contextlib import asynccontextmanager
from typing import List, Optional

from dotenv import load_dotenv

# 1. Cargar .env desde la raíz del proyecto (un nivel arriba de app/) antes de importar Traceloop
env_path = Path(__file__).parent.parent / ".env"
if env_path.exists():
    load_dotenv(dotenv_path=env_path, override=True)
else:
    load_dotenv(override=True)

warnings.filterwarnings("ignore", message="Invalid type NoneType for attribute")

from fastapi import FastAPI, HTTPException
from fastapi.concurrency import run_in_threadpool
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from fastapi.responses import FileResponse
from pydantic import BaseModel

from langchain_text_splitters import RecursiveCharacterTextSplitter
from langchain_chroma import Chroma
from langchain_core.prompts import ChatPromptTemplate
from langchain_core.output_parsers import StrOutputParser
from traceloop.sdk import Traceloop

# Módulos propios
from llm_factory import get_chat_llm, get_embeddings_model, get_llm_metadata
from ai_guardrails import validar_guardrails_entrada
from prompts import RAG_SYSTEM_PROMPT
from fault_injection import simular_falla

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"))
logger = logging.getLogger(__name__)

# --- Variables de Entorno ---
ATTENDEE_ID = os.getenv("ATTENDEE_ID", "workshop-attendee")
SERVICE_NAME = os.getenv("OTEL_SERVICE_NAME") or f"ai-chat-service-{ATTENDEE_ID}"

DT_ENDPOINT = os.getenv("DT_ENDPOINT")
DT_API_TOKEN = os.getenv("DT_API_TOKEN")

APP_HOST = os.getenv("APP_HOST", "0.0.0.0")
APP_PORT = int(os.getenv("APP_PORT", 8000))
RETRIEVER_K = int(os.getenv("RETRIEVER_K", 3))

# --- Metadatos de release (Software Delivery) ---
# Los define el pipeline al desplegar. Permiten a Dynatrace distinguir versiones
# (Release monitoring) y al Site Reliability Guardian comparar v1 vs v2.
APP_VERSION = os.getenv("APP_VERSION", "dev")
DEPLOYMENT_ENV = os.getenv("DEPLOYMENT_ENV", "local")

# Release defectuosa simulada: DEMO_FAULT = none | latencia | timeout_vectorstore | error_llm | aleatorio
# DEMO_FAULT_RATE = fracción de consultas afectadas (0.0 a 1.0)
DEMO_FAULT = os.getenv("DEMO_FAULT", "none").lower()
DEMO_FAULT_RATE = float(os.getenv("DEMO_FAULT_RATE", 0.3))

# --- Autoinstrumentación Dynatrace / OpenLLMetry ---
os.environ["OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE"] = "delta"

if DT_ENDPOINT and DT_API_TOKEN:
    Traceloop.init(
        app_name=SERVICE_NAME,
        api_endpoint=DT_ENDPOINT,
        headers={"Authorization": f"Api-Token {DT_API_TOKEN}"},
        resource_attributes={
            "service.name": SERVICE_NAME,
            "service.version": APP_VERSION,
            "deployment.environment": DEPLOYMENT_ENV,
            # Atributos que Dynatrace usa para Release monitoring con OpenTelemetry
            "deployment.release_version": APP_VERSION,
            "deployment.release_stage": DEPLOYMENT_ENV,
        },
        disable_batch=True
    )
    logger.info(f"Dynatrace AI Observability habilitado para: {SERVICE_NAME} v{APP_VERSION} ({DEPLOYMENT_ENV})")
    if DEMO_FAULT != "none":
        logger.warning(f"Release con falla simulada: DEMO_FAULT={DEMO_FAULT} DEMO_FAULT_RATE={DEMO_FAULT_RATE}")
else:
    logger.warning("DT_ENDPOINT o DT_API_TOKEN no definidos. Ejecutando sin telemetría remota.")

# --- Documentos Base Iniciales ---
SAMPLE_DOCUMENTS = [
    "Dynatrace is an AI-powered, full-stack observability platform that provides automatic and intelligent monitoring for cloud-native and enterprise environments. It uses Davis AI to automatically detect anomalies, identify root causes, and provide precise answers about application performance issues.",
    "Dynatrace OneAgent is a single agent that automatically discovers and monitors all processes, services, and infrastructure in your environment. It requires no manual configuration and provides full-stack visibility from the application layer down to the infrastructure.",
    "OpenTelemetry is an open-source observability framework that provides APIs, libraries, and tools for collecting telemetry data. Dynatrace fully supports OpenTelemetry and can ingest traces, metrics, and logs via the OTLP protocol.",
    "Grail is Dynatrace's next-generation data lakehouse that provides unified storage and analysis of all observability data. It enables powerful analytics, custom dashboards, and AI-powered insights across logs, traces, metrics, and business events.",
    "Dynatrace Application Security provides runtime vulnerability detection and protection. It automatically identifies vulnerabilities in your running applications without requiring code changes or additional agents.",
    "OpenLLMetry is an open-source project built on OpenTelemetry for monitoring LLM applications. It provides automatic instrumentation for popular AI/ML frameworks like OpenAI, LangChain, and more, enabling observability into AI workloads.",
    "The Dynatrace MCP (Model Context Protocol) server enables AI assistants to interact with Dynatrace environments. It allows querying Dynatrace data, analyzing problems, and getting insights directly from your IDE using tools like GitHub Copilot."
]

# Variables globales de estado
vectorstore = None
retriever = None
llm = None


def inicializar_rag():
    """Inicializa el motor LLM/Embeddings configurado y carga los documentos base en ChromaDB."""
    global vectorstore, retriever, llm
    provider, active_model = get_llm_metadata()
    logger.info(f"Iniciando proveedor={provider} | modelo={active_model}")

    embeddings = get_embeddings_model()
    llm = get_chat_llm()

    splitter = RecursiveCharacterTextSplitter(chunk_size=500, chunk_overlap=50)
    docs = splitter.create_documents(SAMPLE_DOCUMENTS)

    vectorstore = Chroma.from_documents(
        documents=docs,
        embedding=embeddings,
        collection_name=f"workshop_{ATTENDEE_ID}"
    )
    retriever = vectorstore.as_retriever(search_kwargs={"k": RETRIEVER_K})
    logger.info(f"RAG inicializado correctamente para {ATTENDEE_ID} con {provider}/{active_model}")


@asynccontextmanager
async def lifespan(app: FastAPI):
    inicializar_rag()
    yield
    logger.info("AI Chat Service apagándose.")


app = FastAPI(
    title=f"AI Chat Service - {ATTENDEE_ID}",
    description="Agente Experto en Dynatrace AI Observability, Python e IA",
    version=APP_VERSION,
    lifespan=lifespan
)

# Spans HTTP de servidor (http.route, status code): base de los objetivos de
# tasa de error y latencia del Site Reliability Guardian.
if DT_ENDPOINT and DT_API_TOKEN:
    from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
    FastAPIInstrumentor.instrument_app(app, excluded_urls="health,info,static")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Montar carpeta static exacta del proyecto para la UI del chat
STATIC_DIR = os.path.join(os.path.dirname(__file__), "static")
if os.path.exists(STATIC_DIR):
    app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")


# --- Modelos de Datos ---
class ChatRequest(BaseModel):
    message: str
    use_rag: bool = True
    simulate_errors: bool = False


class ChatResponse(BaseModel):
    response: str
    attendee_id: str
    sources: Optional[List[str]] = None


class DocumentRequest(BaseModel):
    content: str
    metadata: Optional[dict] = None


# --- Lógica de Negocio ---
def ejecutar_rag(pregunta: str) -> tuple[str, List[str]]:

    # 1. BÚSQUEDA SEMÁNTICA (Retriever)
    logger.info("BÚSQUEDA SEMÁNTICA (Retriever)")
    docs = retriever.invoke(pregunta)

    # 2. PREPARACIÓN DE DATOS (Python puro)
    logger.info("PREPARACIÓN DE DATOS (Python puro)")
    context = "\n\n".join(doc.page_content for doc in docs)
    sources = [doc.page_content[:100] + "..." for doc in docs]

    # 3. PLANTILLA DE MENSAJES (Prompt)
    logger.info("PLANTILLA DE MENSAJES (Prompt)")
    prompt = ChatPromptTemplate.from_messages([
        ("system", RAG_SYSTEM_PROMPT),
        ("human", "{question}")
    ])

    # 4. COMPOSICIÓN DE LA CADENA (LCEL)
    logger.info("COMPOSICIÓN DE LA CADENA (LCEL)")
    chain = prompt | llm | StrOutputParser()
    
    # 5. EJECUCIÓN DE LA CADENA
    logger.info("EJECUCIÓN DE LA CADENA")
    respuesta = chain.invoke({"context": context, "question": pregunta})
    return respuesta, sources


# --- Endpoints ---
@app.get("/", response_class=FileResponse)
async def root():
    """Sirve la interfaz web del chat."""
    return FileResponse(os.path.join(STATIC_DIR, "index.html"))


@app.get("/info")
@app.get("/api/info")
@app.get("/api/health")
@app.get("/health")
async def get_info():
    """Devuelve información de estado, attendee_id y motor LLM activo."""
    provider, active_model = get_llm_metadata()
    return {
        "status": "healthy",
        "attendee_id": ATTENDEE_ID,
        "service_name": SERVICE_NAME,
        "provider": provider,
        "model": active_model,
        "version": APP_VERSION,
        "environment": DEPLOYMENT_ENV,
        "demo_fault": DEMO_FAULT
    }


@app.post("/chat", response_model=ChatResponse)
async def chat(request: ChatRequest):
    if not request.message.strip():
        raise HTTPException(status_code=400, detail="El mensaje no puede estar vacío.")

    # 1. Validación con package independiente de Guardrails
    guardrail = validar_guardrails_entrada(request.message)
    if guardrail["bloqueado"]:
        return ChatResponse(
            response=guardrail["motivo"],
            attendee_id=ATTENDEE_ID,
            sources=[]
        )

    # 2. Ejecución de RAG o consulta directa al motor LLM activo
    try:
        if request.simulate_errors:          # ← NUEVO: ¿el checkbox está marcado?
            await simular_falla()            # ← NUEVO: inyecta una falla
        elif DEMO_FAULT != "none" and random.random() < DEMO_FAULT_RATE:
            # Falla propia de la release (la activa el pipeline con DEMO_FAULT)
            await simular_falla(None if DEMO_FAULT == "aleatorio" else DEMO_FAULT)

        if request.use_rag and retriever and llm:
            # LangChain/Ollama son bloqueantes: en un hilo aparte para no congelar el event loop
            # (si no, /health deja de responder y Kubernetes reinicia el pod en medio de la consulta)
            respuesta, fuentes = await run_in_threadpool(ejecutar_rag, request.message)
            return ChatResponse(response=respuesta, attendee_id=ATTENDEE_ID, sources=fuentes)

        respuesta_directa = await run_in_threadpool(llm.invoke, request.message)
        texto = respuesta_directa.content if hasattr(respuesta_directa, "content") else str(respuesta_directa)
        return ChatResponse(response=texto, attendee_id=ATTENDEE_ID, sources=None)

    except Exception as e:
        logger.error(f"Error procesando consulta: {e}")
        raise HTTPException(status_code=500, detail=f"Error processing request: {str(e)}")

@app.get("/documents")
async def list_documents():
    """Lista todos los fragmentos guardados en Chroma."""
    if not vectorstore:
        raise HTTPException(status_code=503, detail="Vector store not initialized")

    data = vectorstore.get()          # ids, documents y metadatas de toda la colección
    return {
        "total": len(data["ids"]),
        "documents": [
            {"id": doc_id, "content": content, "metadata": metadata}
            for doc_id, content, metadata in zip(data["ids"], data["documents"], data["metadatas"])
        ],
    }

@app.post("/documents")
async def add_document(request: DocumentRequest):
    if not vectorstore:
        raise HTTPException(status_code=503, detail="Vector store not initialized")

    text_splitter = RecursiveCharacterTextSplitter(chunk_size=500, chunk_overlap=50)
    docs = text_splitter.create_documents([request.content])
    vectorstore.add_documents(docs)
    return {"status": "success", "message": "Document added successfully"}


if __name__ == "__main__":
    import uvicorn
    uvicorn.run("main:app", host=APP_HOST, port=APP_PORT, reload=True)
