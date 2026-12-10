# Silvarô SIRH : site statique (nginx) + script de remise à zéro nocturne de la démo (python, sans dépendance)
FROM nginx:1.27-alpine
RUN apk add --no-cache python3 tzdata ca-certificates
ENV TZ=Europe/Paris
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html config.js recettes.js manifest.webmanifest /usr/share/nginx/html/
COPY assets/ /usr/share/nginx/html/assets/
COPY vendor/ /usr/share/nginx/html/vendor/
COPY serveur/demo.py serveur/reset.py /opt/silvaro/
EXPOSE 80
