# fn-postgresql

飞牛 fnOS 原生 PostgreSQL **19.0** `.fpk` 应用工程，**不依赖 Docker**，在 `debian:bookworm`（`glibc 2.36`）容器矩阵中自编译可重定位二进制包（含 `contrib` 扩展与可选 `pgvector`）。

## 特性

- **无 Docker 原生运行**：以专用非 root 包用户 `fn-postgresql` 运行（`run-as=package`）。
- **无 Web UI 纯服务模式**：通过 fnOS 安装/配置向导管理参数，最小暴露面。
- **可配置监听地址与端口**：安装与配置向导均支持修改 `listen_addresses`（默认 `127.0.0.1`）与 `port`（`1024-65535`，默认 `5432`）。
- **安全的账号初始化**：安装向导支持设置超级用户密码，并可按需开关创建普通业务账号（`NOSUPERUSER NOCREATEDB NOCREATEROLE`）及专属数据库；密码不写入日志、不通过命令行参数传递。
- **默认强认证**：`pg_hba.conf` 仅使用 `scram-sha-256`，禁用远程 `trust`。
- **预装扩展**：保留内置 `contrib` 模块（默认预加载 `pg_stat_statements`，支持 `pg_trgm`、`pgcrypto`、`uuid-ossp` 等），默认尝试构建并预装 `pgvector`（`v1.0.0`，通过 `OPTFLAGS=""` 避免 `-march=native` 跨 CPU 指令集崩溃）。
- **数据安全与升级保护**：数据目录按主版本隔离（`$TRIM_PKGVAR/data/pg19`），配置通过 `conf.d/99-fnos.conf` 原子写入与失败回滚，跨主版本升级自动阻断保护，卸载默认保留数据。

## 目录说明

- `manifest` / `config/privilege` / `config/resource` / `ICON.PNG` / `ICON_256.PNG`
- `wizard/`：`install`、`config`、`upgrade`、`uninstall`
- `cmd/`：`main`、`common.sh` 及全部安装/升级/配置/卸载生命周期脚本
- `app/templates/`：`postgresql.conf.tmpl`、`99-fnos.conf.tmpl`、`pg_hba.conf.tmpl`
- `docker/Dockerfile.pgsql`：在 `debian:bookworm` 编译 PostgreSQL 19.0 + `pgvector`，收敛第三方动态库并设置相对 `RPATH`（`$ORIGIN/../lib` 与 `$ORIGIN`），在干净的 `debian:bookworm-slim` 镜像中从重定位路径执行冒烟验证
- `scripts/build-pgsql.sh`：按架构（`amd64` / `arm64` / `all`）调用 Docker 构建并触发校验
- `scripts/verify-binaries.sh`：校验架构、`RPATH`/`RUNPATH`、`ldd` 与 `GLIBC <= 2.36`
- `scripts/build-fpk.sh`：按 `x86` / `arm` 组装并调用 `fnpack build`

## 构建流程

### 1. 编译 PostgreSQL 二进制

```bash
# 仅构建 x86_64
./scripts/build-pgsql.sh amd64

# 仅构建 arm64
./scripts/build-pgsql.sh arm64

# 双架构构建
./scripts/build-pgsql.sh all

# 如需跳过 pgvector
WITH_PGVECTOR=0 ./scripts/build-pgsql.sh arm64
```

### 2. 打包 `.fpk`

```bash
# 本地调试（未签名，禁止用于上架）
./scripts/build-fpk.sh x86 --nosign
./scripts/build-fpk.sh arm --nosign

# 正式发布签名包（先导入有效开发者证书）
fnpack cert import -key /path/to/developer.key -crt /path/to/developer.crt
fnpack cert status
./scripts/build-fpk.sh x86
./scripts/build-fpk.sh arm
```

> 正式上架前请补全 `manifest` 中的 `maintainer` 与 `maintainer_url`，并按需替换为正式图标素材。

## fnOS 设备测试

```bash
# 使用真实密码复制 config.env.example -> config.env（勿提交 Git）
appcenter-cli install-fpk dist/fn-postgresql-19.0.0-x86.fpk --env config.env
appcenter-cli list
appcenter-cli start fn-postgresql
appcenter-cli stop fn-postgresql
```

如需启用 `pgvector` 或其他扩展，在目标数据库内由超级用户执行：

```sql
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
```

## 全局命令行工具（`*19`）

由于 fnOS 内置了 PostgreSQL 15，本应用通过 `config/resource` 的 `usr-local-linker` 将命令行工具以 `19` 后缀软链接到 `/usr/local/bin/`，避免与系统自带的 `psql` 等命令冲突：

- 常用连接与检查：`psql19`、`pg_isready19`、`pg_config19`
- 备份与恢复：`pg_dump19`、`pg_dumpall19`、`pg_restore19`、`pg_basebackup19`
- 运维与升级：`pg_ctl19`、`initdb19`、`pg_upgrade19`、`pg_checksums19`、`pg_controldata19`、`pg_resetwal19`、`pg_rewind19`
- 库/角色与维护：`createdb19`、`dropdb19`、`createuser19`、`dropuser19`、`vacuumdb19`、`reindexdb19`、`clusterdb19`

使用示例：

```bash
# 通过 TCP 连接本地实例（替换为实际端口）
psql19 -h 127.0.0.1 -p 15432 -U postgres -d postgres

# 通过私有 Unix Socket 连接（目录权限为 0700，需切换到包用户）
sudo -u fn-postgresql psql19 -h /var/apps/fn-postgresql/var/run -p 15432 -U postgres -d postgres
```

## GitHub Actions

仓库已配置三条解耦的工作流：

- **`.github/workflows/ci.yml`**：在 `main` 分支 push 与 PR 时自动校验 `manifest`、JSON、PNG 图标、`cmd/*`（`sh`/`dash`）、`scripts/*.sh`、`shellcheck` 以及全部单元/生命周期模拟测试。
- **`.github/workflows/build-pgsql.yml`**：仅在 `docker/Dockerfile.pgsql`、`scripts/build-pgsql.sh`、`scripts/verify-binaries.sh`、该 workflow 变动或手动触发时运行；在原生 `ubuntu-24.04`（`amd64`）与 `ubuntu-24.04-arm`（`arm64`）Runner 上编译并校验 PostgreSQL 19，并将 `pgsql-x86.tar.gz`、`pgsql-arm.tar.gz` 和 `SHA256SUMS.txt` 发布到专属预编译 Release（如 `pgsql-v19.0-pgvector-v1.0.0`，`make_latest: false` 不覆盖正式版 Latest）。
- **`.github/workflows/build-release.yml`**：推送 `v*` 标签或手动触发时，自动将标签去掉前缀 `v` 写入打包暂存区的 `manifest`（例如 `v19.0.0-3` → `version=19.0.0-3`，不改动仓库文件），并直接从对应 `pgsql-*` 预编译 Release 下载二进制并校验 SHA-256（支持同时固定 `DEFAULT_PGSQL_X86_SHA256` / `DEFAULT_PGSQL_ARM_SHA256`），秒级打包生成 `x86` 与 `arm` 两个 `.fpk` 文件及 `SHA256SUMS.txt`；标签触发时自动发布 GitHub Release。本地也可通过 `APP_VERSION=19.0.0-3 ./scripts/build-fpk.sh x86 --nosign` 覆盖版本号。

如需 CI 生成正式签名包，在仓库 **Settings -> Secrets and variables -> Actions -> Repository secrets** 中配置：

- `FNPACK_DEVELOPER_KEY`：开发者私钥 PEM 内容
- `FNPACK_DEVELOPER_CRT`：开发者证书 PEM 内容

未配置上述 Secrets 时，工作流会自动退回 `--nosign` 生成调试包并给出警告。

## 工程规范

详见 [AGENTS.md](./AGENTS.md)。
