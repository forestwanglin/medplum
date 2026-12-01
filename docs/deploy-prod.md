# 使用 Docker Compose 部署 Medplum Server + App（生产环境）

本文假设 **PostgreSQL 和 Redis 已经准备好**（宿主机、其他容器或独立服务器均可），
`docker-compose.prod.yml` 只负责构建并启动两个服务：

| 服务 | 镜像 | 容器端口 | 说明 |
|------|------|----------|------|
| `medplum-server` | `medplum-server:prod` | 8103 | API / FHIR 服务端，启动时自动执行数据库迁移 |
| `medplum-app` | `medplum-app:prod` | 3103 | 管理后台前端（nginx 托管静态文件） |

构建文件：

- `Dockerfile.prod` — 基于 `node:24-alpine`，`npm ci` 后用 turbo 构建 server 及其依赖
- `Dockerfile.app` — 多阶段构建：Node 构建前端 → nginx 托管，运行时用 `packages/app/docker-entrypoint.sh` 注入配置
- `deploy/nginx-app.conf` — 前端 nginx 配置（SPA 路由回退、静态资源缓存）

## 1. 准备配置

```bash
cd medplum
cp .env.prod.example .env.prod
vi .env.prod
```

必须修改的项：

```dotenv
# 浏览器实际访问的地址，不是容器内的 hostname
MEDPLUM_BASE_URL=https://shpapi.felh.tech/
MEDPLUM_APP_BASE_URL=https://shpapp.felh.tech/
MEDPLUM_STORAGE_BASE_URL=https://shpapi.felh.tech/storage/

# 已存在的数据库 / Redis
MEDPLUM_DATABASE_HOST=host.docker.internal   # 见下方“网络说明”
MEDPLUM_DATABASE_PORT=5432
MEDPLUM_DATABASE_DBNAME=medplum
MEDPLUM_DATABASE_USERNAME=medplum
MEDPLUM_DATABASE_PASSWORD=***

MEDPLUM_REDIS_HOST=host.docker.internal
MEDPLUM_REDIS_PORT=6379
MEDPLUM_REDIS_PASSWORD=

MEDPLUM_ALLOWED_ORIGINS=https://shpapp.felh.tech
```

`.env.prod` 已加入 `.gitignore`，不会被提交。

## 2. 构建并启动

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --build
```

- `api`（8103）和 `app`（3103）只映射到宿主机，对外建议再加一层反向代理和 HTTPS。
- 首次构建会执行 `npm ci` 和前端/后端编译，通常需要 5～15 分钟，取决于机器性能。
- server 启动时会自动跑数据库迁移（`database.runMigrations` 默认开启），首次启动会慢一些。
- 附件默认存到容器内 `file:./binary/`，由 `medplum-binary` 卷持久化。

查看状态和日志：

```bash
docker compose -f docker-compose.prod.yml ps
docker compose -f docker-compose.prod.yml logs -f medplum-server
docker compose -f docker-compose.prod.yml logs -f medplum-app
```

## 3. 验证

```bash
curl -fsS http://127.0.0.1:8103/healthcheck
curl -fsSI http://127.0.0.1:3103/
```

- `healthcheck` 返回 `ok` 表示 server 已连上 PostgreSQL / Redis。
- 浏览器打开 `MEDPLUM_APP_BASE_URL`，首次访问注册第一个用户（即超级管理员），
  然后在该项目下创建 Client Application 供其他系统接入。
- 如果 `MEDPLUM_REGISTER_ENABLED=false`，需要临时改为 `true` 完成首次注册后再改回去重启 app 容器。

## 4. 网络说明（PostgreSQL / Redis 在哪里）

### A. 数据库跑在宿主机上（或宿主机可达的独立服务器）

直接使用 `host.docker.internal`（compose 已配置 `extra_hosts: host-gateway`），
或填数据库服务器的 IP / 域名。注意数据库要监听 `0.0.0.0` 并放行对应端口。

### B. 数据库是同一台机器上的其他容器

把 server 接入它们所在的 Docker 网络，然后 `MEDPLUM_DATABASE_HOST` 填容器名。
新建一个 override 文件 `docker-compose.prod.override.yml`：

```yaml
services:
  medplum-server:
    networks:
      - shared

  medplum-app:
    networks:
      - shared

networks:
  shared:
    external: true
    name: your-existing-network   # docker network ls 查看
```

启动时叠加：

```bash
docker compose -f docker-compose.prod.yml -f docker-compose.prod.override.yml \
  --env-file .env.prod up -d --build
```

此时 `MEDPLUM_DATABASE_HOST=postgres`、`MEDPLUM_REDIS_HOST=redis`（按实际容器名）。

### C. 数据库在远程

填公网/内网地址并确保安全组放行；数据库要求 TLS 时加 `MEDPLUM_DATABASE_SSL_REQUIRE=true`。

## 5. 反向代理（HTTPS）

仓库里已经按 `shpapi.felh.tech` / `shpapp.felh.tech` 写好了宿主机 nginx 配置：

- `deploy/host-nginx/shpapi.felh.tech.conf` → `127.0.0.1:8103`
- `deploy/host-nginx/shpapp.felh.tech.conf` → `127.0.0.1:3103`

```bash
cp deploy/host-nginx/shpapi.felh.tech.conf  /etc/nginx/conf.d/
cp deploy/host-nginx/shpapp.felh.tech.conf /etc/nginx/conf.d/
nginx -t && nginx -s reload
```

### 证书

`shpapi.felh.tech` / `shpapp.felh.tech` 都是 `felh.tech` 的一级子域名，
已有的 `*.felh.tech` 泛域名证书可以直接覆盖，仓库配置默认引用：

```text
/etc/letsencrypt/live/felh.tech/{fullchain,privkey}.pem
```

先确认现有证书包含通配符：

```bash
openssl x509 -in /etc/letsencrypt/live/felh.tech/fullchain.pem -noout -text \
  | grep -A1 'Subject Alternative Name'
# 期望看到 DNS:*.felh.tech
```

如果证书没有 `*.felh.tech`，需要单独签发。先只启用 80 端口，避免
`nginx -t` 因证书不存在而失败：

```bash
# 0. 确认 DNS 已解析到本机，且 80 端口可从公网访问
dig +short shpapi.felh.tech
dig +short shpapp.felh.tech

# 1. 如果 443 配置已经复制进 conf.d，先移出去
mkdir -p /root/medplum-nginx-backup
mv /etc/nginx/conf.d/shpapi.felh.tech.conf /root/medplum-nginx-backup/ 2>/dev/null
mv /etc/nginx/conf.d/shpapp.felh.tech.conf /root/medplum-nginx-backup/ 2>/dev/null

# 2. 临时 80 端口 server，用于 ACME HTTP-01 校验
mkdir -p /var/www/html/.well-known/acme-challenge
cat > /etc/nginx/conf.d/medplum-acme.conf <<'EOF'
server {
    listen 80;
    server_name shpapi.felh.tech shpapp.felh.tech;
    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
}
EOF
nginx -t && nginx -s reload

# 3. 签发证书（第一个 -d 决定 lineage 目录名）
certbot certonly --webroot -w /var/www/html \
  -d shpapi.felh.tech -d shpapp.felh.tech

# 4. 把两个配置里的证书路径改为 live/shpapi.felh.tech/
#    ssl_certificate     /etc/letsencrypt/live/shpapi.felh.tech/fullchain.pem;
#    ssl_certificate_key /etc/letsencrypt/live/shpapi.felh.tech/privkey.pem;

# 5. 启用正式配置
rm -f /etc/nginx/conf.d/medplum-acme.conf
cp deploy/host-nginx/shpapi.felh.tech.conf  /etc/nginx/conf.d/
cp deploy/host-nginx/shpapp.felh.tech.conf /etc/nginx/conf.d/
nginx -t && nginx -s reload
```

说明：

- 如果两个域名走 Cloudflare 等 CDN，签发时先把 DNS 改成「仅 DNS / 灰云」，
  否则 CDN 的 HTTPS 跳转会导致 HTTP-01 校验失败。
- 复用 `*.felh.tech` 时不需要签发新证书，直接复制两个 conf 并 reload 即可。
- 单独签发后记得同步修改两个 conf 里的证书路径。

### 配置要点

- **API**：`X-Forwarded-Proto`、`X-Forwarded-For` 必须透传，server 默认信任一层代理
  （`trust proxy = 1`）；`client_max_body_size` 要能容纳 FHIR batch 和附件上传（示例 200m）。
- **流式接口**：Bot `$execute`、`$ai` 返回 `text/event-stream`，API 的 `location /` 关闭了
  `proxy_buffering` / `proxy_request_buffering`，否则流式结果会被 nginx 缓冲。
- **WebSocket**：`/ws/` 单独配置 `Upgrade` / `Connection`，用于 FHIR Subscription、Agent、
  AI realtime。
- **前端**：`MEDPLUM_BASE_URL` 填 API 的公网地址
  （`https://shpapi.felh.tech/`），`MEDPLUM_ALLOWED_ORIGINS` 填
  `https://shpapp.felh.tech`。
- 外层 nginx 与容器内 nginx 都会开启 gzip，重复压缩不会叠加（已压缩响应不会被再次压缩），
  但如需完全由外层控制，可删掉 `deploy/nginx-app.conf` 里的 gzip 配置。

## 6. 升级

```bash
git pull
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --build
```

只重建某个服务：

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --build medplum-app
```

## 7. 常用运维命令

```bash
# 停止（保留数据卷）
docker compose -f docker-compose.prod.yml down

# 停止并删除附件卷（谨慎：会丢附件）
docker compose -f docker-compose.prod.yml down -v

# 修改 .env.prod 后重启使配置生效（app 的配置在容器启动时注入）
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d
```

注意：`app` 的配置是在容器启动时由 entrypoint 替换进静态文件的，改了 `.env.prod` 中
`MEDPLUM_BASE_URL` / `MEDPLUM_REGISTER_ENABLED` 等前端变量后，需要重建或至少重启
`medplum-app` 容器，仅刷新浏览器无效。

## 8. 构建问题

### `npm ci` 报 ECONNRESET（github.com/smart-health-checkin/client）

完整 `npm ci` 会安装所有 workspace，其中 `examples/foomedical` 依赖
`@smart-health-checkin/client`，该包从 GitHub Releases 下载，网络受限时会失败：

```text
npm error network request to https://github.com/smart-health-checkin/client/releases/download/... failed
```

`Dockerfile.prod` / `Dockerfile.app` 已改为安装 `packages/*` 下的 workspace，
但跳过 `packages/docs` 和 `examples/*`：

```bash
set --; for d in packages/*/; do \
  [ "$d" = "packages/docs/" ] || set -- "$@" "--workspace=${d%/}"; \
done
npm ci --no-audit --no-fund "$@" --include-workspace-root
```

- 跳过 `examples/*`：foomedical 依赖 GitHub Releases 上的 tarball。
- 跳过 `packages/docs`：它的 `hugo-bin` 在 postinstall 阶段从 GitHub 下载 Hugo 二进制，
  受限网络下同样会 `socket hang up`，而 server / app 镜像不需要文档站。

因此构建 server / app 不再访问这些 GitHub 地址。这里没有只挑 server/app 的少量依赖，
是因为 monorepo 里有跨 package 的提升依赖（例如 `@medplum/core` 的测试编译需要
`@medplum/mock` 带来的 `@types/pdfmake`，`@medplum/server` 需要 `@medplum/cli`
带来的 `@types/semver`），只装子集会缺少这些类型包。安装全部 `packages/*`
可以保持和完整 `npm ci` 一致的提升结果。

如果确实需要在 Docker 中安装 examples（例如构建 foomedical），则需要让构建容器能访问
GitHub，可通过 Docker 构建代理：

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod \
  build --build-arg HTTPS_PROXY=http://127.0.0.1:7890 \
        --build-arg HTTP_PROXY=http://127.0.0.1:7890 medplum-server
```

或在宿主机 `~/.docker/config.json` 的 `proxies.default` 中配置代理。

### 使用国内 npm 镜像

两个 Dockerfile 默认使用腾讯云镜像：

```dockerfile
ARG NPM_REGISTRY=https://mirrors.cloud.tencent.com/npm/
RUN npm config set registry "$NPM_REGISTRY" && npm ci ...
```

`docker-compose.prod.yml` 会把 `.env.prod` 里的 `NPM_REGISTRY` 作为构建参数传入，
默认值即上面的腾讯云地址。可在 `.env.prod` 中覆盖：

```dotenv
# 官方源
# NPM_REGISTRY=https://registry.npmjs.org

# 华为云镜像
# NPM_REGISTRY=https://repo.huaweicloud.com/repository/npm/
```

**不要用阿里云 npmmirror**：它缺少 `dcmjs-dimse@0.4.0`，`npm ci` 会报
`404 GET https://cdn.npmmirror.com/packages/dcmjs-dimse/0.4.0/...`。
实测结果（2026-12）：

| 源 | dcmjs-dimse-0.4.0.tgz |
|----|-----------------------|
| registry.npmjs.org | 200 |
| registry.npmmirror.com（阿里云） | 404 |
| mirrors.cloud.tencent.com/npm/ | 200 |
| repo.huaweicloud.com/repository/npm/ | 200 |

如果以后 npmmirror 补齐了这个包，可以再切回：

```dotenv
NPM_REGISTRY=https://registry.npmmirror.com
```

`package-lock.json` 里的 `resolved` 仍然是 `registry.npmjs.org`，不需要改：
npm 的 `replace-registry-host` 默认会把 `registry.npmjs.org` 替换成当前配置的 registry，
只有 GitHub tarball 这类非 registry 地址不受影响（已通过跳过 examples 规避）。

如果连 `node:24-alpine` / `nginxinc/nginx-unprivileged` 基础镜像拉取也慢，需要在宿主机
Docker 配置镜像加速，例如 `/etc/docker/daemon.json`：

```json
{
  "registry-mirrors": ["https://<你的容器镜像加速地址>.mirror.aliyuncs.com"]
}
```

改完执行 `systemctl restart docker`。
