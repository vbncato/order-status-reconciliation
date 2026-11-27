# Build context: repository root (see compose.yaml).
FROM python:3.13.18-slim AS runtime
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /srv
COPY api/requirements.txt api/requirements.txt
RUN pip install --no-cache-dir -r api/requirements.txt
COPY api/app ./app
COPY fixtures/carrier ./fixtures/carrier
RUN useradd --system --uid 10001 app
USER app
EXPOSE 8000

# Test image: same runtime plus pytest; used by `docker compose --profile test run --rm tests`.
FROM runtime AS test
USER root
COPY api/requirements-dev.txt api/requirements-dev.txt
RUN pip install --no-cache-dir -r api/requirements-dev.txt
COPY db ./db
COPY n8n/workflows ./n8n/workflows
COPY tests ./tests
USER app
CMD ["pytest", "-q", "-p", "no:cacheprovider", "tests"]
