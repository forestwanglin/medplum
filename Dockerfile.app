# Custom Dockerfile for the Medplum app (web UI) in production
#
# Stage 1 builds the SPA from this monorepo. The MEDPLUM_*/GOOGLE_*/RECAPTCHA_*
# values are baked as placeholders, and packages/app/docker-entrypoint.sh
# replaces them with the real values when the container starts. That way one
# image can be reused across environments.

FROM node:24-alpine AS build

WORKDIR /usr/src/medplum

ENV MEDPLUM_BASE_URL=__MEDPLUM_BASE_URL__ \
    MEDPLUM_CLIENT_ID=__MEDPLUM_CLIENT_ID__ \
    GOOGLE_CLIENT_ID=__GOOGLE_CLIENT_ID__ \
    RECAPTCHA_SITE_KEY=__RECAPTCHA_SITE_KEY__ \
    MEDPLUM_REGISTER_ENABLED=__MEDPLUM_REGISTER_ENABLED__ \
    MEDPLUM_AWS_TEXTRACT_ENABLED=__MEDPLUM_AWS_TEXTRACT_ENABLED__

COPY . .

# npm 镜像。默认腾讯云：阿里云 npmmirror 缺少 dcmjs-dimse@0.4.0（404），会导致安装失败。
# 可用 --build-arg NPM_REGISTRY=https://registry.npmjs.org 覆盖回官方源。
ARG NPM_REGISTRY=https://mirrors.cloud.tencent.com/npm/

# Install all packages/* workspaces except packages/docs (hugo-bin downloads
# Hugo from GitHub) and examples/* (foomedical downloads a GitHub release
# tarball); both fail on restricted networks.
RUN npm config set registry "$NPM_REGISTRY" \
 && set --; \
    for d in packages/*/; do \
      [ "$d" = "packages/docs/" ] || set -- "$@" "--workspace=${d%/}"; \
    done; \
    npm ci --no-audit --no-fund "$@" --include-workspace-root \
 && npx turbo run build --filter=@medplum/app --env-mode=loose

FROM nginxinc/nginx-unprivileged:1.31-alpine

# Start off as root so we can place files in the nginx config/html directories
USER root

COPY deploy/nginx-app.conf /etc/nginx/conf.d/default.conf
COPY --from=build /usr/src/medplum/packages/app/dist /usr/share/nginx/html
COPY packages/app/docker-entrypoint.sh /docker-entrypoint.sh

RUN chown -R 101:101 /usr/share/nginx/html && \
    chown 101:101 /docker-entrypoint.sh && \
    chmod +x /docker-entrypoint.sh

EXPOSE 3103

# Drop to the nginx unprivileged user (UID 101)
USER 101

ENTRYPOINT ["/docker-entrypoint.sh"]
