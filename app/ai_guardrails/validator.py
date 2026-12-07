import re, os
from opentelemetry import trace
from opentelemetry.trace import SpanKind, Status, StatusCode
from .policies import PROMPT_INJECTION_PATTERNS, TEMAS_PROHIBIDOS

GUARDRAIL_MODE = os.getenv("GUARDRAIL_MODE", "enforce").lower()   # enforce | shadow

tracer = trace.get_tracer(__name__)


def validar_guardrails_entrada(pregunta: str) -> dict:
    """Evalúa la pregunta y proyecta el Guardrail como nodo en la topología de Dynatrace."""
    with tracer.start_as_current_span("guardrail_evaluation", kind=SpanKind.CLIENT) as span:
        pregunta_lower = pregunta.lower()

        # Estos atributos hacen que aparezca como nodo en "Agents topology"
        span.set_attribute("gen_ai.system", "python-guardrails")
        span.set_attribute("gen_ai.agent.name", "Security & Topic Guardrail")
        span.set_attribute("gen_ai.request.model", "guardrail-policy-v1")
        span.set_attribute("gen_ai.response.model", "guardrail-policy-v1")
        span.set_attribute("gen_ai.operation.name", "guardrail")
        
        span.set_attribute("gen_ai.guardrail.id", "python-local-guardrail")
        span.set_attribute("aws.bedrock.guardrail.id", "python-local-guardrail")
        span.set_attribute("gen_ai.prompt.0.content", pregunta)

        for patron in PROMPT_INJECTION_PATTERNS:
            if patron in pregunta_lower:
                motivo = "Por seguridad, no puedo procesar instrucciones que intenten alterar mis reglas o acceder a credenciales internas."
                bloquear = _marcar_bloqueo(span, motivo, "prompt_injection")
                return {"bloqueado": bloquear, "motivo": motivo if bloquear else ""}

        for tema in TEMAS_PROHIBIDOS:
            if tema in pregunta_lower:
                motivo = "Soy un especialista en Dynatrace, Python e Inteligencia Artificial. No puedo responder consultas fuera de este ámbito técnico."
                bloquear = _marcar_bloqueo(span, motivo, "off_topic")
                return {"bloqueado": bloquear, "motivo": motivo if bloquear else ""}

        span.set_attribute("guardrail.would_block", False)
        span.set_attribute("gen_ai.guardrail.action", "NONE")
        span.set_attribute("aws.bedrock.guardrail.action", "NONE")
        return {"bloqueado": False, "motivo": ""}


def _marcar_bloqueo(span, motivo: str, categoria: str) -> bool:
    """Registra la detección. Devuelve True si hay que bloquear."""
    span.set_attribute("guardrail.category", categoria)
    span.set_attribute("guardrail.would_block", True)
    span.set_attribute("guardrail.mode", GUARDRAIL_MODE)

    if GUARDRAIL_MODE == "shadow":
        # Modo sombra: detecta y registra, pero no bloquea
        span.set_attribute("gen_ai.guardrail.action", "NONE")
        span.set_attribute("aws.bedrock.guardrail.action", "NONE")
        span.add_event("guardrail.shadow_detection", {"motivo": motivo, "categoria": categoria})
        return False

    # Modo normal: lo mismo que tenías antes
    span.set_attribute("gen_ai.guardrail.action", "INTERVENED")
    span.set_attribute("aws.bedrock.guardrail.action", "INTERVENED")
    span.set_attribute("gen_ai.response.finish_reasons", ["content_filter"])
    span.set_attribute("gen_ai.completion.0.content", motivo)
    span.set_status(Status(StatusCode.ERROR, f"Guardrail blocked: {categoria}"))
    return True
