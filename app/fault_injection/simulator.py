"""Inyección de fallas para demos de observabilidad en Dynatrace."""
import random
import asyncio
import logging

from opentelemetry import trace
from opentelemetry.trace import Status, StatusCode
from .scenarios import ESCENARIOS, LATENCIA_MIN_S, LATENCIA_MAX_S, MENSAJES_ERROR

logger = logging.getLogger(__name__)
tracer = trace.get_tracer(__name__)


async def simular_falla(escenario: str | None = None):
    """Inyecta una falla y la registra en el span 'simulated_fault'.

    Sin argumento elige un escenario al azar (checkbox de la UI).
    Con argumento usa ese escenario (release defectuosa vía DEMO_FAULT).
    """
    if escenario not in ESCENARIOS:
        escenario = random.choice(ESCENARIOS)

    with tracer.start_as_current_span("simulated_fault") as span:
        span.set_attribute("app.simulated_error", escenario)

        if escenario == "latencia":
            demora = random.uniform(LATENCIA_MIN_S, LATENCIA_MAX_S)
            span.set_attribute("app.injected_delay_s", round(demora, 1))
            logger.warning(f"[SIMULACIÓN] Latencia inyectada: {demora:.1f} s")
            await asyncio.sleep(demora)
            return

        tipo_error = TimeoutError if escenario == "timeout_vectorstore" else RuntimeError
        error = tipo_error(MENSAJES_ERROR[escenario])

        logger.warning(f"[SIMULACIÓN] {error}")
        span.record_exception(error)
        span.set_status(Status(StatusCode.ERROR, str(error)))
        raise error