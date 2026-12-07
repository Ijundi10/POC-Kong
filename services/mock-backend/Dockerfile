# Base UBI (Red Hat) de proposito: o banco varre toda imagem que entra no
# JFrog e reprova CVE critica -- a imagem do backend de teste passa pelo mesmo
# crivo que a do Kong. A UBI tambem roda com UID arbitrario (SCC restricted-v2
# do OpenShift) sem ajuste.
FROM registry.access.redhat.com/ubi9/nodejs-20-minimal:latest
WORKDIR /opt/app-root/src
COPY server.js .
ENV PORT=8080
EXPOSE 8080
USER 1001
CMD ["node", "server.js"]
