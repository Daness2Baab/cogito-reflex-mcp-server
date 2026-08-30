FROM python:3.12-slim

WORKDIR /app

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY mcp_server.py ./
RUN mkdir -p /app/data

EXPOSE 9260

CMD ["python", "-u", "mcp_server.py"]
