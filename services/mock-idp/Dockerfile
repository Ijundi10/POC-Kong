FROM registry.access.redhat.com/ubi9/nodejs-20-minimal:latest
WORKDIR /opt/app-root/src
COPY server.js .
ENV PORT=8080
EXPOSE 8080
USER 1001
CMD ["node", "server.js"]
