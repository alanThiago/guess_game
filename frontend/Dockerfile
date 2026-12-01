# Compila o React com o endereço da API embutido no bundle.
FROM node:18.17.0-alpine AS build
WORKDIR /app

COPY frontend/package.json frontend/package-lock.json ./
ENV CYPRESS_INSTALL_BINARY=0
RUN npm ci

COPY frontend/ ./
ARG REACT_APP_BACKEND_URL=/api
ENV REACT_APP_BACKEND_URL=$REACT_APP_BACKEND_URL
RUN npm run build

# Serve o build e encaminha as chamadas da API pelo NGINX.
FROM nginx:1.28-alpine AS runtime

ARG VERSION=1.0.0
ARG SOURCE_URL=https://github.com/alanThiago/guess_game

LABEL org.opencontainers.image.title="Guess Game Frontend" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.source="${SOURCE_URL}"

RUN rm /etc/nginx/conf.d/default.conf
COPY nginx/default.conf /etc/nginx/conf.d/default.conf
COPY --from=build /app/build /usr/share/nginx/html

EXPOSE 80
