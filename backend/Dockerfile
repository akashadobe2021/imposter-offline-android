FROM node:22-slim
WORKDIR /app
COPY package.json ./
COPY migrations ./migrations
COPY src ./src
RUN mkdir -p /app/data
ENV NODE_ENV=production
ENV PORT=8080
ENV DB_PATH=/app/data/analytics.sqlite
EXPOSE 8080
CMD ["node", "src/server.mjs"]
