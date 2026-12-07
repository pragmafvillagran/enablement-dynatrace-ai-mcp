# Imagen de la app RAG "Funcionario Público" para la demo de Software Delivery con Dynatrace.
# Build:  docker build -t funcionario-rag:1.0.0 --build-arg APP_VERSION=1.0.0 app/
FROM python:3.12-slim

ARG APP_VERSION=dev

# Metadatos OCI: la versión queda en la imagen y en el contenedor.
LABEL org.opencontainers.image.title="funcionario-rag" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.source="https://github.com/pragmafvillagran/enablement-dynatrace-ai-mcp"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    APP_VERSION=${APP_VERSION} \
    APP_PORT=8000

WORKDIR /srv/app

# Dependencias primero: se cachean mientras requirements.txt no cambie.
COPY requirements.txt constraints.txt ./
RUN pip install --upgrade pip && pip install -r requirements.txt -c constraints.txt

COPY . .

# Usuario sin privilegios.
RUN useradd --create-home --uid 10001 appuser && chown -R appuser /srv/app
USER appuser

EXPOSE 8000

HEALTHCHECK --interval=15s --timeout=5s --start-period=60s --retries=5 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:8000/health', timeout=4).status == 200 else 1)"

CMD ["sh", "-c", "uvicorn main:app --host 0.0.0.0 --port ${APP_PORT}"]
