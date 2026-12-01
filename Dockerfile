FROM node:22-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY . .
RUN chmod +x pico-singbox.sh argo-preflight.sh
EXPOSE 3000
CMD ["sh", "-c", "./argo-preflight.sh > preflight.log 2>&1 & exec node index.js"]
