# Redis 8 on Alpine, with base packages upgraded to current patches.
# Redis only uses this container as cache/counters; no disk persistence.
FROM redis:8-alpine
RUN apk upgrade --no-cache
