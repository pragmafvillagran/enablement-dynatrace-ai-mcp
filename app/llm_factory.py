import os
from opentelemetry import trace
from opentelemetry.sdk.trace import SpanProcessor
from langchain_google_genai import ChatGoogleGenerativeAI, GoogleGenerativeAIEmbeddings


class DynatraceModelEnricher(SpanProcessor):
    """Estampa el nombre del modelo activo en todos los spans de LLM antes de enviarlos a Dynatrace."""
    def __init__(self, provider: str, model_name: str):
        self.provider = provider
        self.model_name = model_name

    def on_start(self, span, parent_context=None):
        # Si es un span de llamada a modelo (CLIENT) y no es nuestro guardrail, fijamos el modelo
        if span.attributes.get("gen_ai.system") in ("ollama", "langchain", "google", None):
            if not span.attributes.get("gen_ai.guardrail.id"):
                span.set_attribute("gen_ai.request.model", self.model_name)
                span.set_attribute("gen_ai.response.model", self.model_name)

    def on_end(self, span):
        pass


# Registramos el procesador una sola vez sobre el TracerProvider activo
_provider, _model = os.getenv("LLM_PROVIDER", "gemini").lower(), os.getenv("LLM_MODEL", "granite4.1:3b")
tracer_provider = trace.get_tracer_provider()
if hasattr(tracer_provider, "add_span_processor"):
    tracer_provider.add_span_processor(DynatraceModelEnricher(_provider, _model))


def get_chat_llm():
    """Devuelve el modelo de chat configurado según LLM_PROVIDER."""
    provider, model_name = get_llm_metadata()

    if provider == "ollama":
        from langchain_ollama import ChatOllama
        return ChatOllama(
            model=model_name,
            base_url=os.getenv("OLLAMA_BASE_URL", "http://localhost:11434")
        )

    return ChatGoogleGenerativeAI(
        google_api_key=os.getenv("GEMINI_API_KEY"),
        model=model_name,
        transport="rest"
    )


def get_embeddings_model():
    """Devuelve el modelo de embeddings configurado según LLM_PROVIDER."""
    provider = os.getenv("LLM_PROVIDER", "gemini").lower()
    embed_model = os.getenv("EMBEDDING_MODEL", "models/gemini-embedding-001")

    if provider == "ollama":
        from langchain_ollama import OllamaEmbeddings
        return OllamaEmbeddings(
            model=embed_model,
            base_url=os.getenv("OLLAMA_BASE_URL", "http://localhost:11434")
        )

    return GoogleGenerativeAIEmbeddings(
        google_api_key=os.getenv("GEMINI_API_KEY"),
        model=embed_model,
        transport="rest"
    )


def get_llm_metadata() -> tuple[str, str]:
    """Devuelve (provider, model_name) para instrumentación en Dynatrace."""
    provider = os.getenv("LLM_PROVIDER", "gemini").lower()
    model_name = os.getenv("LLM_MODEL", "gemini-3.5-flash-lite")
    return provider, model_name
