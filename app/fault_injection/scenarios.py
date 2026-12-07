"""Catálogo de fallas que se pueden simular."""

ESCENARIOS = ["latencia", "timeout_vectorstore", "error_llm"]

LATENCIA_MIN_S = 5
LATENCIA_MAX_S = 10

MENSAJES_ERROR = {
    "timeout_vectorstore": "Simulado: el vector store no respondió a tiempo",
    "error_llm": "Simulado: el proveedor LLM devolvió 503 Service Unavailable",
}