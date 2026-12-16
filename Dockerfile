# syntax=docker/dockerfile:1

# 공식 nginx(stable)를 digest로 고정한다. 버전을 올릴 때 태그와 digest를 함께 바꾼다
FROM nginx:1.30.8-alpine@sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3

# envsubst는 이 이름들만 바꾼다. nginx 변수($uri 등)와 우연히 같은 환경 변수가 있어도 설정이 깨지지 않게 한다
ENV NGINX_ENVSUBST_FILTER='^(EDGE|ORIGIN|CACHE|SLICE|CDN_URL_SIGNING)_'

RUN rm -f /etc/nginx/conf.d/default.conf \
 && mkdir -p /var/cache/nginx/firmware \
 && chown -R nginx:nginx /var/cache/nginx /etc/nginx/conf.d

COPY nginx/nginx.conf /etc/nginx/nginx.conf
COPY nginx/templates/ /etc/nginx/templates/
COPY nginx/njs/ /etc/nginx/njs/
COPY --chmod=755 docker-entrypoint.d/05-orbit-edge-env.envsh /docker-entrypoint.d/

USER nginx
EXPOSE 8080 8082
