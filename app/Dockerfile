FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin labapp

COPY main.py .

USER 10001
EXPOSE 8000
# アクセスログは出さない（URL に入る BOT の識別子やクエリ文字列を api のログに残さない。要求の記録は gateway の伏せたログと ops_audit_log）
# --no-proxy-headers：uvicorn は既定で 127.0.0.1 からの接続の X-Forwarded-For で接続元を書き換えるので、それを止める
# （送り元のヘッダーは main.py が、入口の秘密値が一致した要求でだけ見る）
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log", "--no-proxy-headers"]
