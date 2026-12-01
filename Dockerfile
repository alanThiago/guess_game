FROM python:3.12-slim

LABEL org.opencontainers.image.title="Guess Game Backend" \
      org.opencontainers.image.version="0.1.0" \
      org.opencontainers.image.source="https://github.com/fams/guess_game"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    FLASK_APP=run.py

WORKDIR /app

# Instala as dependências em uma camada independente do código.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY run.py .
COPY guess/ guess/
COPY repository/ repository/

RUN useradd --system --user-group flask
USER flask

EXPOSE 5000

CMD ["flask", "run", "--host=0.0.0.0", "--port=5000"]
