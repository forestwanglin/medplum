# 使用 Docker Compose 部署 Medplum Server + App（生产环境）

本文假设 **PostgreSQL 和 Redis 已经准备好**（宿主机、其他容器或独立服务器均可），
`docker-compose.prod.yml` 只负责构建并启动两个服务：

| 服务 | 镜像 | 容器端口 | 说明 |
|------|------|----------|------|
| `medplum-server` | `medplum-server:prod` | 8103 | API / FHIR 服务端，启动时自动执行数据库迁移 |
| `medplum-app` | `medplum-app:prod` | 3000 | 管理后台前端（nginx 托管静态文件） |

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
MEDPLUM_BASE_URL=https://api.shp.felh.tech/
MEDPLUM_APP_BASE_URL=https://mapp.shp.felh.tech/
MEDPLUM_STORAGE_BASE_URL=https://api.shp.felh.tech/storage/

# 已存在的数据库 / Redis
MEDPLUM_DATABASE_HOST=host.docker.internal   # 见下方“网络说明”
MEDPLUM_DATABASE_PORT=5432
MEDPLUM_DATABASE_DBNAME=medplum
MEDPLUM_DATABASE_USERNAME=medplum
MEDPLUM_DATABASE_PASSWORD=***

MEDPLUM_REDIS_HOST=host.docker.internal
MEDPLUM_REDIS_PORT=6379
MEDPLUM_REDIS_PASSWORD=

MEDPLUM_ALLOWED_ORIGINS=https://mapp.shp.felh.tech
```

`.env.prod` 已加入 `.gitignore`，不会被提交。

## 2. 构建并启动

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --build
```

- `api`（8103）和 `app`（3000）只映射到宿主机，对外建议再加一层反向代理和 HTTPS。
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
curl -fsSI http://127.0.0.1:3000/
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

仓库里已经按 `api.shp.felh.tech` / `mapp.shp.felh.tech` 写好了宿主机 nginx 配置：

- `deploy/host-nginx/api.shp.felh.tech.conf` → `127.0.0.1:8103`
- `deploy/host-nginx/mapp.shp.felh.tech.conf` → `127.0.0.1:3000`

```bash
cp deploy/host-nginx/api.shp.felh.tech.conf  /etc/nginx/conf.d/
cp deploy/host-nginx/mapp.shp.felh.tech.conf /etc/nginx/conf.d/
nginx -t && nginx -s reload
```

### 证书

`/etc/letsencrypt/live/felh.tech/` 下的证书通常只覆盖 `felh.tech` / `*.felh.tech`，
**不覆盖 `api.shp.felh.tech` 这种三级域名**。先确认：

```bash
certbot certificates
```

没有覆盖这两个域名时，签发一张同时包含两个域名的证书（DNS 需已解析到本机）：

```bash
certbot certonly --nginx -d api.shp.felh.tech -d mapp.shp.felh.tech
# 证书路径为 /etc/letsencrypt/live/api.shp.felh.tech/
```

> 首次部署时的顺序：证书还不存在时，443 server 块会因找不到证书导致 `nginx -t` 失败。
> 先把两个配置文件里的 443 server 块注释掉，只保留 80 端口块，
> `nginx -t && nginx -s reload` 后执行 certbot，签发成功后再取消注释并 reload。

配置里两个文件都引用 `live/api.shp.felh.tech/`；如果使用 `*.shp.felh.tech` 泛域名证书，
把路径改成对应的 lineage 即可。

### 配置要点

- **API**：`X-Forwarded-Proto`、`X-Forwarded-For` 必须透传，server 默认信任一层代理
  （`trust proxy = 1`）；`client_max_body_size` 要能容纳 FHIR batch 和附件上传（示例 200m）。
- **流式接口**：Bot `$execute`、`$ai` 返回 `text/event-stream`，API 的 `location /` 关闭了
  `proxy_buffering` / `proxy_request_buffering`，否则流式结果会被 nginx 缓冲。
- **WebSocket**：`/ws/` 单独配置 `Upgrade` / `Connection`，用于 FHIR Subscription、Agent、
  AI realtime。
- **前端**：`MEDPLUM_BASE_URL` 填 API 的公网地址
  （`https://api.shp.felh.tech/`），`MEDPLUM_ALLOWED_ORIGINS` 填
  `https://mapp.shp.felh.tech`。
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
