# Distroless Node 24 LTS on Debian 13. No shell, no npm, no perl, no apt:
# the service has zero npm dependencies, and fewer installed packages means
# fewer CVEs. Debian (not Alpine) because musl getaddrinfo fails with
# EAI_AGAIN on large DNS replies (api.deezer.com has 55 A records).
FROM gcr.io/distroless/nodejs24-debian13:nonroot
WORKDIR /app
COPY --chown=65532:65532 . .
ENV NODE_ENV=production PORT=8080
EXPOSE 8080
# Entrypoint is /nodejs/bin/node, so CMD is just the script.
CMD ["server.mjs"]
