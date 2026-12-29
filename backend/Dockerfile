FROM node:20-alpine
# السيرفر بيشغّل سكريبتات بايثون (PY_BIN=python3) — من غير الحزمة دي الميزة كانت بترجع خطأ على طول
RUN apk add --no-cache python3
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev
COPY src ./src
COPY scripts ./scripts
ENV PORT=3000
CMD ["node","src/index.js"]
