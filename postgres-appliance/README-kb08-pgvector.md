# KubeBlocks 0.8 PostgreSQL 14 镜像：pgvector 0.8.7

本镜像给 KubeBlocks 0.8 的 `postgresql-14.8.0` ClusterVersion 提供 pgvector 0.8.7。

| 项 | 值 |
| --- | --- |
| 基础镜像 | `docker.io/apecloud/spilo:14.8.0-pgvector-v0.5.0@sha256:f79b43e4…3868`（KB 0.8 addon `postgresql-14.8.0` CV 使用的镜像） |
| 镜像内 PostgreSQL | **14.10**（`postgresql-14=14.10-1.pgdg22.04+1`），`server_version_num=140010`；tag 里的 14.8.0 只是 CV 名称沿用 |
| 发布镜像 | `ghcr.io/labring/spilo:14.8.0-pgvector-v0.8.7`（仅 linux/amd64） |
| pgvector | 0.8.7，源码 commit `f37c13f68b57d2c3472b2214fbcff699d6d34876`，tarball sha256 校验 |
| 变化范围 | 只覆盖 pgvector 的 `vector.so`、bitcode、`vector.control`、SQL 升级脚本和头文件；PostgreSQL 二进制、Patroni、Spilo 脚本、ENV、CMD 均与基础镜像一致 |

不适用范围：

- KB 0.8 的 PG12 CV（12.14.0 / 12.14.1 / 12.15.0）：pgvector 0.8.0 起不再支持 PostgreSQL 12。
- `postgresql-14.7.2` CV：它的基础镜像层与 14.8.0 不同，需要另行确认 PG 包版本后再用 `BASE_IMAGE`、`POSTGRES_PACKAGE_VERSION`、`LIBPQ_PACKAGE_VERSION` 构建参数单独出镜像。
- KB 0.9 的 `14.8.0-extensions-v1`（PG 14.16）是另一条镜像线，不要混用。

## 构建与验证

```bash
docker buildx build --platform linux/amd64 --load \
  -f postgres-appliance/Dockerfile.pg14-kb08-pgvector \
  -t local/spilo-pg14-kb08-pgvector:amd64 postgres-appliance
SPILO_TEST_IMAGE=local/spilo-pg14-kb08-pgvector:amd64 \
  postgres-appliance/tests/test_kb08_pgvector.sh
```

测试会校验：镜像 label/ENV/CMD 与基础镜像一致、PG 仍是 14.10、没有残留编译工具；用 KB 0.8 原镜像
建 pgvector 0.5.0 数据和 HNSW/IVFFlat 索引，切到新镜像后在 `ALTER EXTENSION vector UPDATE`
前后索引查询都正确；新库 `CREATE EXTENSION vector` 直接得到 0.8.7。

## 发布

推送 tag 触发 `.github/workflows/release-pg14-kb08-pgvector.yml`，tag 已存在时 workflow 拒绝覆盖：

```bash
git tag -a release-kb08-14.8.0-pgvector-v0.8.7 -m "Release 14.8.0-pgvector-v0.8.7"
git push labring release-kb08-14.8.0-pgvector-v0.8.7
docker buildx imagetools inspect ghcr.io/labring/spilo:14.8.0-pgvector-v0.8.7
```

## 在 KB 0.8 集群上启用

沿用《镜像升级、插件启用和独立验证》工单流程，只替换以下取值：

| 流程变量 | KB 0.8 取值 |
| --- | --- |
| `old_cv` / `from_cv` | `postgresql-14.8.0` |
| `new_cv` / `cv` | `postgresql-14.8.0-pgvector-v0.8.7` |
| `image` / `expected_image` | `ghcr.io/labring/spilo:14.8.0-pgvector-v0.8.7` |
| `expected_version_num` | `140010` |
| `expected_digest` | 发布后 `imagetools inspect` 得到的 amd64 digest |

KB 0.8 的 `postgresql-14.8.0` CV 同样只有 4 处 Spilo 镜像（pg-init-container、postgresql、
systemAccount、switchover），CV 派生脚本可直接使用，pgbouncer 保持原值。

Upgrade 只替换 `.so` 和 SQL 脚本，**已有库里的 vector 仍是 0.5.0**，需要在每个装了 vector 的
database 里执行一次升级（不需要重启、不需要重建索引）：

```sql
SELECT extversion FROM pg_extension WHERE extname = 'vector';   -- 0.5.0
ALTER EXTENSION vector UPDATE;                                   -- 升到 0.8.7
SELECT extversion FROM pg_extension WHERE extname = 'vector';   -- 0.8.7
```

没装过 vector 的库按工单 7.1 节执行 `CREATE EXTENSION IF NOT EXISTS vector;` 即可得到 0.8.7。
独立验证脚本中可额外断言 `extversion = '0.8.7'`。
