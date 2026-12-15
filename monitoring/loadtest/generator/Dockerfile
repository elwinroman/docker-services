# Imagen mínima para el generador de carga de la prueba aislada.
FROM python:3.12-slim

WORKDIR /app

# Primero las dependencias para aprovechar la caché de capas.
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY generator.py ./

# El endpoint se exige por variable de entorno; sin ella el proceso aborta.
ENTRYPOINT ["python", "generator.py"]