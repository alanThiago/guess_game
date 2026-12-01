FROM python:3.12-slim

ARG VERSION=1.0.0
ARG SOURCE_URL=https://github.com/alanThiago/guess_game

LABEL org.opencontainers.image.title="Guess Game Backend" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.source="${SOURCE_URL}"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    FLASK_APP=run.py

WORKDIR /app

# Instala as dependências em uma camada independente do código.
COPY requirements.txt .
RUN pip install --no-cache-dir --disable-pip-version-check -r requirements.txt

COPY run.py .
COPY guess/ guess/
COPY repository/ repository/

RUN useradd --system --user-group flask
USER flask

EXPOSE 5000

# O Python trata SIGINT. Sem um tratador de SIGTERM, o Flask como PID 1
# ignora esse sinal e o Docker aguarda o timeout antes de enviar SIGKILL.
STOPSIGNAL SIGINT

CMD ["flask", "run", "--host=0.0.0.0", "--port=5000"]
