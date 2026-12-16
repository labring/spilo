# KubeBlocks 0.8 / 0.9 PostgreSQL 镜像：pgvector 0.8.7

给 KubeBlocks 0.8 postgresql addon 的各个 ClusterVersion 镜像，以及 KubeBlocks 0.9 的 14.8.0 镜像
加上 pgvector 0.8.7。
每个 CV 的基础镜像、PG 包版本都记录在 [`versions.tsv`](versions.tsv)，构建脚本、测试和发布
workflow 都只读这一份表。

## 版本对照

| KB 0.8 CV | 基础镜像（按 digest 固定） | 镜像内实际 PG | `server_version_num` | 原 pgvector | 新镜像 |
| --- | --- | --- | --- | --- | --- |
| `postgresql-14.7.2` | `apecloud/spilo:14.7.2-pgvector-v0.5.0` | 14.10 | 140010 | 0.5.0 | `ghcr.io/labring/spilo:14.7.2-pgvector-v0.8.7` |
| `postgresql-14.8.0` | `apecloud/spilo:14.8.0-pgvector-v0.5.0` | 14.10 | 140010 | 0.5.0 | `ghcr.io/labring/spilo:14.8.0-pgvector-v0.8.7` |
| `postgresql-15.7.0` | `apecloud/spilo:15.7.0` | 15.7 | 150007 | 0.6.1 | `ghcr.io/labring/spilo:15.7.0-pgvector-v0.8.7` |
| `postgresql-16.4.0` | `apecloud/spilo:16.4.0` | 16.4 | 160004 | 0.7.4 | `ghcr.io/labring/spilo:16.4.0-pgvector-v0.8.7` |
| `postgresql-12.14.0` / `12.14.1` / `12.15.0` | `apecloud/spilo:12.x-pgvector-v0.5.0` | 12.17 | — | 0.5.0 | **不提供**，见下文 |

注意：14.x 镜像 tag 写的是 14.7.2 / 14.8.0，但镜像内实际都是 PostgreSQL 14.10，验收时检查
`server_version_num=140010`。

### KubeBlocks 0.9

| KB 0.9 版本 | 基础镜像（按 digest 固定） | 镜像内实际 PG | `server_version_num` | 原 pgvector | 新镜像 |
| --- | --- | --- | --- | --- | --- |
| `14.8.0` | `apecloud/spilo:14.8.0-pgvector-v0.6.1` | 14.11 | 140011 | 0.6.1 | `ghcr.io/labring/spilo:14.8.0-kb09-pgvector-v0.8.7` |

KB 0.9 的 14.8.0 基础镜像是 PG 14.11，KB 0.8 的是 14.10，所以两者不能混用，构建时用 `14.8.0-kb09`
作为 CV 名。KB 0.9 的 15.7.0、16.4.0 与 KB 0.8 用的是同一个基础镜像（digest 相同），不需要单独构建。

PG12：pgvector 从 0.8.0 起不再支持 PostgreSQL 12，0.8.7 源码在 PG12 上直接 `#error`，去掉这个检查后
HNSW/IVFFlat 代码还用到了一批 PG13 才有的内核接口（`IndexAmRoutine` 新字段、reloptions 新接口、
`common/hashfn.h`、`tuplesort_reset` 等），没有官方支持的 PG12 版本。

镜像只覆盖 pgvector 的 `vector.so`、bitcode、`vector.control`、SQL 升级脚本和头文件；PostgreSQL
二进制、Patroni、Spilo 脚本、ENV、CMD 都和原 CV 镜像一致。默认只构建 linux/amd64，
可按需加 linux/arm64（见「发布」）。

## 本地构建与验证

```bash
postgres-appliance/kb08-pgvector/build.sh --test            # 全部 CV
postgres-appliance/kb08-pgvector/build.sh --test 16.4.0     # 指定 CV
```

`test.sh` 对每个 CV 检查：镜像 label/ENV/CMD 与基础镜像一致、PG 版本不变、没有残留编译工具；
用原 CV 镜像建旧版 pgvector 的数据和 HNSW/IVFFlat 索引，换新镜像后在 `ALTER EXTENSION vector UPDATE`
前后索引查询都正确；新库 `CREATE EXTENSION vector` 直接得到 0.8.7。

## 发布

在 labring/spilo 上推送 tag，`.github/workflows/release-kb08-pgvector.yml` 会对表里每个 CV
分别构建、测试，测试通过才推送；镜像 tag 已存在时拒绝覆盖：

```bash
git tag -a release-kb08-pgvector-v0.8.7 -m "Release KB 0.8 pgvector 0.8.7 images"
git push labring release-kb08-pgvector-v0.8.7
```

某个 CV 发布失败时，在 Actions 页面手动运行该 workflow，`cvs` 填失败的 CV（如 `15.7.0`）重试。

每个 CV 的 digest 写在 workflow 的 Summary 里，也可以用
`docker buildx imagetools inspect ghcr.io/labring/spilo:<cv>-pgvector-v0.8.7` 查看。

手动运行时还有两个选项：

- `platforms` 选 `linux/amd64,linux/arm64` 发布多架构镜像。arm64 在 QEMU 里构建，并同样跑一遍 `test.sh`。
- `overwrite` 勾选后会重建并覆盖已存在的 tag，被替换的旧 digest 写在 Summary 里，仍可按 digest 拉取。
  重建后的镜像 digest 一定会变；节点上已缓存旧镜像且 `imagePullPolicy: IfNotPresent` 的 Pod 不受影响，
  新调度到其他节点的 Pod 会拉到新镜像。

```bash
gh workflow run release-kb08-pgvector.yml --repo labring/spilo \
  -f cvs="14.7.2 14.8.0" -f platforms=linux/amd64,linux/arm64 -f overwrite=true
```

## 在 KB 0.8 集群上启用

沿用《镜像升级、插件启用和独立验证》工单流程，按目标 CV 替换取值：

| 流程变量 | 取值 |
| --- | --- |
| `old_cv` / `from_cv` | `postgresql-<cv>`，如 `postgresql-15.7.0` |
| `new_cv` / `cv` | `postgresql-<cv>-pgvector-v0.8.7` |
| `image` / `expected_image` | `ghcr.io/labring/spilo:<cv>-pgvector-v0.8.7` |
| `expected_version_num` | 见上表 `server_version_num` |
| `expected_digest` | 发布后该 CV 镜像的 digest |

KB 0.8 这几个 CV 都只有 4 处 Spilo 镜像（pg-init-container、postgresql、systemAccount、
switchover），CV 派生脚本可直接使用，pgbouncer 保持原值。

Upgrade 只替换 `.so` 和 SQL 脚本，**已有库里的 vector 仍是旧版本**（0.5.0 / 0.6.1 / 0.7.4），
需要在每个装了 vector 的 database 里执行一次（不需要重启、不需要重建索引）：

```sql
SELECT extversion FROM pg_extension WHERE extname = 'vector';
ALTER EXTENSION vector UPDATE;
SELECT extversion FROM pg_extension WHERE extname = 'vector';   -- 0.8.7
```

没装过 vector 的库按工单 7.1 节执行 `CREATE EXTENSION IF NOT EXISTS vector;` 即可得到 0.8.7。
