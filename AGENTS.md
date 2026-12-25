# AGENTS.md — fn-postgresql

面向本仓库开发与审查 AI Agent 的工程规范。本项目目标是构建**不依赖 Docker** 的飞牛 fnOS 原生 PostgreSQL `.fpk` 应用，支持在安装/配置向导中自定义监听主机（`listen_addresses`）与端口（`port`）。

> 依据快照：fnOS 文档快照 `2026-12-06`（来源：`fnos-developer` skill / https://developer.fnnas.com/llms.txt）。涉及字段、最低系统版本、`fnpack` 行为或上架规则变化时，务必先核对官方最新文档与更新日志（https://developer.fnnas.com/docs/update-log）。

---

## 1. 架构决策与不可违背约束

### 1.1 应用模型与打包规则
- **运行模型**：原生 `.fpk` 守护服务，**禁止引入 Docker 依赖**。
- **`manifest` 格式**：根目录无扩展名平铺 `key=value` 文件（不是 JSON，也不得添加 `[app]` 等 INI 分节）。
- **关键 `manifest` 字段基线**：
  - `source=thirdparty`
  - `ctl_stop=true`（PostgreSQL 为常驻服务，保留启停控制）
  - `checkport=true`（启动前检查端口冲突）
  - `service_port=${wizard_port}`
  - `os_min_version=1.2.1200`（`service_port` 引用向导变量与读取 `TRIM_SYS_TIMEZONE` 均要求 fnOS `>= 1.2.1200`）
  - `platform=x86` 或 `platform=arm`（**按架构分别打包，严禁使用 `platform=all`**，因为 PostgreSQL 二进制及 `.so` 绑定 CPU 架构）
  - `appname` 一经发布必须保持稳定，升级间不得变更。
- **底层环境基线**：fnOS 基于 Debian 12 (Bookworm)，内置 `glibc 2.36`（默认不内置 `musl`）。所有打包的原生二进制必须在该 ABI 兼容范围内验证。

### 1.2 最小权限与安全红线
- **`config/privilege`**：默认 `"run-as": "package"`，使用专用包用户与组（PostgreSQL 本身拒绝以 `root` 启动，且长期 root 服务无法上架 fnOS）。
- 禁止添加无关 `join-groups`；禁止使用 `chmod 777` 绕过权限问题。
- **端口限制**：非 root 用户无法绑定 `< 1024` 端口，向导与脚本均须校验端口为 `1024-65535` 整数。
- **主机监听（`wizard_host` / `listen_addresses`）**：
  - 默认建议 `127.0.0.1`（仅本机）；向导中须明确提示填写 `0.0.0.0` 或 `*` 会暴露到局域网/潜在公网。
  - 严格校验允许字符（合法 IPv4、IPv6、`localhost`、`*` 或逗号分隔列表），拒绝引号、换行、空白、分号与任何 shell 元字符，防止 `postgresql.conf` 注入与命令注入。
- **认证与密码**：
  - `pg_hba.conf` 默认使用 `scram-sha-256`，**禁止**为远程 TCP 地址生成 `trust` 规则。
  - 向导中的超级用户密码使用 `password` 字段；不得回显、不得写入日志、不得以命令行参数形式传给 `initdb`/`psql`。
  - `initdb` 必须通过临时 `--pwfile` 传密，并在 `trap` 中立即删除临时文件（权限 `0600`）。
  - 包含账号、密码或 Token 的测试用 `config.env` 禁止提交到 Git。
- **UI 与网关边界**：
  - 首期默认采用无桌面 Web UI 的纯服务包（可省略 `desktop_uidir` / `desktop_applaunchname`）。
  - 若后续增加状态/管理 Web UI，**必须**走 fnOS 统一网关（`gatewayPrefix=/app/{appname}`、`gatewaySocket=app.sock`），并严格校验可信网关 Header（`X-Trim-Userid`、`X-Trim-Isadmin`、`X-Trim-Username`）；管理接口必须校验管理员身份。
  - **禁止**新建或使用官方已移除的 `index.cgi` / `/cgi/ThirdParty/` 方案；禁止在前端调用 `/api/v1/trimapp`；禁止将未鉴权的管理页面暴露到独立端口。
- **路径与共享目录**：
  - 所有生命周期脚本和服务配置禁止硬编码 `/vol1/...` 等存储卷路径，一律使用 `TRIM_APPDEST`、`TRIM_PKGETC`、`TRIM_PKGVAR`、`TRIM_PKGTMP`、`TRIM_PKGHOME`。
  - 禁止将 `PGDATA`、配置文件、私有日志暴露为 `config/resource` 的 `data-share`。
  - 若未来增加文件/备份导入导出能力，必须按完整目录边界执行 `realpath` 校验 + 对应 `checkUserACL` 检查，拒绝 `startsWith('/vol')`、符号链接逃逸和 TOCTOU。
- **供应链与签名**：
  - 禁止在 `install_callback` 中联网无校验下载二进制或执行远程脚本；PostgreSQL 运行时须在**构建/打包阶段**完成校验并随 `.fpk` 离线内置。
  - 本地调试可用 `fnpack build --nosign`；发布/上架包必须使用有效开发者证书执行 `fnpack build`。私钥 `developer.key` 绝不入库、不进入项目目录或 `.fpk`。

---

## 2. 规划目录结构

```text
fn-postgresql/
├── AGENTS.md
├── .gitignore                 # 忽略构建产物、*.fpk、config.env、app/pgsql/ 等
├── manifest                   # 无扩展名 key=value 配置
├── ICON.PNG                   # 64x64 sRGB PNG
├── ICON_256.PNG               # 256x256 sRGB PNG
├── config/
│   ├── privilege              # run-as=package 及专用用户/组
│   └── resource               # 仅声明 usr-local-linker（暴露 *19 后缀 CLI，避免与系统 PG15 冲突）
├── cmd/
│   ├── main                   # start / stop / status
│   ├── install_init
│   ├── install_callback       # 幂等 initdb、生成初始配置
│   ├── upgrade_init
│   ├── upgrade_callback       # 保护旧集群、禁止破坏性覆盖
│   ├── config_init            # 校验 wizard_host / wizard_port 等
│   ├── config_callback        # 原子更新 99-fnos.conf 并平滑应用
│   ├── uninstall_init
│   └── uninstall_callback     # 严格按保留/删除选项清理
├── wizard/
│   ├── install                # 主机、端口、初始超级用户与密码
│   ├── config                 # 主机、端口（可选性能/日志项）
│   ├── upgrade                # 升级确认/备份提示
│   └── uninstall              # 是否保留数据库数据（默认保留）
├── app/
│   ├── pgsql/                 # 构建期注入，不建议直接提交大二进制到 Git
│   │   ├── bin/
│   │   ├── lib/
│   │   └── share/
│   ├── templates/
│   │   ├── postgresql.conf.tmpl
│   │   ├── pg_hba.conf.tmpl
│   │   └── 99-fnos.conf.tmpl
│   └── ui/                    # 可选：仅第二阶段增加统一网关管理面板时创建
└── scripts/
    ├── fetch-pgsql.sh         # 可选：拉取并校验预编译归档（锁定版本+SHA-256）
    ├── build-pgsql.sh         # 可选：在 debian:bookworm 容器编译可重定位包
    ├── verify-binaries.sh     # 检查架构、ldd、RPATH/RUNPATH、GLIBC 符号上限
    └── build-fpk.sh           # 按 x86 / arm 组装并调用 fnpack build
```

---

## 3. PostgreSQL 二进制策略

### 3.1 核心原则
- PostgreSQL **不是**单个静态可执行文件，而是依赖相对目录布局的**可重定位（relocatable）动态加载套件**：`bin/`（服务端与客户端工具）+ `lib/`（`plpgsql.so`、字符集转换模块、`contrib` 扩展及第三方运行时 `.so`）+ `share/`（`postgres.bki`、时区、全文检索字典、扩展 `.control`/`.sql`）。
- 依赖动态 `dlopen()` 加载扩展和编码转换库，因此不追求强行 `-static` 链接；正确做法是保持 `app/pgsql/{bin,lib,share}` 标准布局并使用相对 `RPATH`/`RUNPATH`（`$ORIGIN/../lib`），让 PostgreSQL 自身的相对路径解析机制生效。
- **不需要**手工逐个编译 `pg_*` 二进制；源码构建通过一次 `make world-bin && make install-world-bin` 即可同时产出核心服务、客户端工具、`contrib` 扩展、`lib/` 和 `share/`。

### 3.2 选型约定（按优先级）
1. **生产/长期推荐：在 `debian:bookworm` 容器矩阵（`linux/amd64` + `linux/arm64`）自编译**
   - 直接对齐 fnOS 的 Debian 12 / `glibc 2.36` 环境，版本、编译选项、扩展和体积完全可控。
   - `./configure` 使用 `--disable-rpath` 配合 `LD_RUN_PATH='$ORIGIN/../lib'`（或构建后 `patchelf --set-rpath '$ORIGIN/../lib'`），常用选项按需开启 `--with-openssl --with-icu --with-libxml --with-lz4 --with-zstd --with-uuid=e2fs`。
   - 将非 glibc 第三方动态库（如 `libicu*`、`libssl*`、`libcrypto*`、`libxml2`、`liblz4`、`libzstd`、`libreadline`/`libedit` 等）按需收敛到 `app/pgsql/lib/` 并修正 RPATH，降低 fnOS 宿主库升级带来的兼容性风险。
2. **MVP/快速验证备选：复用 `theseus-rs/postgresql-binaries` 的 `linux-gnu` 归档**
   - 目标元组：`x86_64-unknown-linux-gnu`、`aarch64-unknown-linux-gnu`（注意锁定版本号与 SHA-256，校验 `GLIBC_` 符号版本 `<= 2.36`、所需 `contrib` 扩展及编码转换库）。
   - 不优先选择 `musl` 包（fnOS 为 glibc 环境，无内置 musl 加载器）；且需确认上游包本身为动态链接可重定位包而非纯静态单文件。
3. **不推荐默认方案：解包 Debian / PGDG `.deb`**
   - 默认路径与系统 `/usr/lib/postgresql/<ver>`、`/etc/postgresql`、`postgresql-common` 强耦合，重定位维护成本高。

### 3.3 保留与裁剪清单
- **必须保留**：
  - `bin/`：`postgres`、`initdb`、`pg_ctl`、`pg_isready`、`psql`
  - `lib/`：`plpgsql.so`、字符集转换 `.so`（如 `utf8_and_*.so`）、打包进来的第三方依赖 `.so`、启用的 `contrib` 扩展 `.so`
  - `share/`：`postgres.bki`、`*.sample`、`sql_features.txt`、`information_schema.sql`、`system_*.sql`、`timezone/`、`timezonesets/`、`tsearch_data/`、`extension/`
- **强烈建议保留（运维、备份与未来升级）**：
  - `pg_dump`、`pg_dumpall`、`pg_restore`、`pg_basebackup`、`pg_receivewal`、`pg_checksums`、`pg_resetwal`、`pg_rewind`、`pg_controldata`、`pg_config`、`pg_upgrade`、`createdb`、`dropdb`、`createuser`、`dropuser`、`vacuumdb`、`reindexdb`、`clusterdb`
- **可按体积需要裁剪**：
  - `include/`、`doc/`、`man/`、`lib/*.a`、`lib/pgxs/`、`lib/pkgconfig/`（若不要求用户在 NAS 上现场编译扩展）
  - `lib/bitcode/`（若未启用 LLVM JIT）
  - 非必需 `share/locale/*`（保留 `zh_CN` 及默认/英文）
  - `pgbench`、`ecpg`、`oid2name`、`vacuumlo`、`pg_test_fsync`、`pg_test_timing` 等非核心工具
  - 执行 `strip --strip-unneeded` 剥离调试符号

---

## 4. 目录落点与配置分层

| 用途 | 路径约定 | 说明 |
| --- | --- | --- |
| 二进制与运行资源 | `$TRIM_APPDEST/pgsql/{bin,lib,share}` | 随 `.fpk` 安装，升级可替换 |
| 主配置 | `$TRIM_PKGETC/postgresql.conf` | 通过 `include_dir = 'conf.d'` 加载托管覆盖 |
| 托管覆盖配置 | `$TRIM_PKGETC/conf.d/99-fnos.conf` | 由向导/回调**原子写入**（写临时文件后 `mv`），包含 `listen_addresses`、`port`、`unix_socket_directories` 等 |
| 认证配置 | `$TRIM_PKGETC/pg_hba.conf` | 默认 `scram-sha-256`，禁止远程 `trust` |
| 数据目录（PGDATA） | `$TRIM_PKGVAR/data/pg${PG_MAJOR}` | **按主版本分目录**，防止未来跨主版本升级误覆写 |
| Unix Socket / PID | `$TRIM_PKGVAR/run` | 应用私有运行目录，权限收紧（如 `0700`），避免与系统 `/run/postgresql` 冲突 |
| 日志目录 | `$TRIM_PKGVAR/logs` | 配置轮转或大小上限，避免撑满存储卷 |
| 临时文件 | `$TRIM_PKGTMP` | 临时 `--pwfile`、锁文件等，使用后立即清理 |

---

## 5. 向导字段与环境变量约定

向导字段以同名环境变量（**无 `TRIM_` 前缀**）传入生命周期脚本：

| 字段名 | 用途 | 校验与默认值 |
| --- | --- | --- |
| `wizard_host` | `listen_addresses` | 默认 `127.0.0.1`；严格校验 IPv4/IPv6/`localhost`/`*`/逗号分隔列表，禁换行/引号/空格 |
| `wizard_port` | `port`（并供 `manifest` `service_port=${wizard_port}` 引用） | 默认 `5432`；仅允许 `1024-65535` 纯数字 |
| `wizard_superuser` | 初始超级用户（仅安装向导） | 默认 `postgres`；仅允许 `^[a-z_][a-z0-9_]{0,62}$` |
| `wizard_password` | 初始超级用户密码（仅安装向导，`password` 类型） | 必填、至少 8 位且禁换行/控制字符；禁止日志回显与落盘留存 |
| `wizard_create_user` | 是否同时创建普通业务账号（仅安装向导，`switch`） | 默认 `"false"`；开启时校验新账号与密码 |
| `wizard_new_user` | 新账号用户名（仅安装向导） | 开启开关时必填；`^[a-z_][a-z0-9_]{0,62}$`，不得与超级用户重名 |
| `wizard_new_password` | 新账号密码（仅安装向导，`password` 类型） | 开启开关时必填、至少 8 位且禁换行/控制字符；禁止日志回显与落盘留存 |
| `wizard_new_db` | 新账号默认数据库名（仅安装向导，可选） | 留空默认与 `wizard_new_user` 同名；仅允许 `^[a-z_][a-z0-9_]{0,62}$` |
| `wizard_keep_data` | 卸载时是否保留数据库数据（仅卸载向导） | 默认保留，明确风险提示 |

如使用 `TRIM_SYS_TIMEZONE` 初始化 `timezone` / `log_timezone`，须确保 `os_min_version=1.2.1200` 并提供无效/空值回退（如 `UTC`）。

---

## 6. 生命周期脚本契约（`cmd/*`）

- 所有脚本均须具备可执行权限、保持幂等、使用严格错误处理，避免拼接不可信字符串到 `sh -c`。
- 面向用户的错误原因先写入 `$TRIM_TEMP_LOGFILE`，再以非零状态码退出。
- **`cmd/main`**：
  - `start`：防重复启动；检测并安全处理陈旧 PID；使用 `$TRIM_APPDEST/pgsql/bin/pg_ctl` 启动并指定明确配置路径；在合理超时内循环调用 `pg_isready`（使用私有 Socket/端口参数）验证真正就绪，而非仅检查 PID。
  - `stop`：优雅执行 `pg_ctl -m fast stop`，超时后按受控策略终止并清理残留状态；重复停止安全返回 `0`。
  - `status`：实例真实运行且可用返回 `0`，未运行返回 `3`（PID 过期不得误报运行）。
  - 未知参数返回 `1`。
- **`cmd/install_callback`**：
  - 仅在 `$PGDATA/PG_VERSION` 不存在时执行 `initdb`（可重复执行不破坏已有数据）；使用 UTF-8 编码并兼容 locale。
  - 以临时 `0600` `--pwfile` 设置超级用户密码并在 `trap` 中清理。
  - 创建 `$TRIM_PKGVAR/run`、`$TRIM_PKGVAR/logs` 与 `$TRIM_PKGETC/conf.d/99-fnos.conf`，保证归属与最小权限。
- **`cmd/config_init` / `cmd/config_callback`**：
  - 先严格校验新参数与端口可用性；校验失败直接报错并保留旧配置。
  - 原子替换 `99-fnos.conf`（保留用户自定义参数）。
  - `listen_addresses` 或 `port` 变更需重启 PostgreSQL（仅 `reload` 不生效），变更后验证 `pg_isready`；若启动失败，自动回滚旧的 `99-fnos.conf` 并写入可执行错误说明到 `$TRIM_TEMP_LOGFILE`。
- **`cmd/upgrade_init` / `cmd/upgrade_callback`**：
  - 检查现有 `PG_VERSION`；若遇跨主版本变更，不得直接用新版本覆盖启动旧目录，须明确阻断或按可回滚流程引导迁移/备份（如 `pg_upgrade` / `pg_dumpall`）。
- **`cmd/uninstall_callback`**：
  - 仅在用户于卸载向导明确选择删除数据时清理 `$TRIM_PKGVAR/data` 等应用自有数据目录；默认保留。绝不删除应用目录之外未明确拥有的数据。

---

## 7. 构建、验证与验收清单

### 7.1 二进制与静态检查
- 架构与依赖检查（由 `scripts/verify-binaries.sh` 固化）：
  - `file app/pgsql/bin/postgres` 确认目标架构（`x86-64` / `aarch64`）。
  - `readelf -d app/pgsql/bin/postgres` 确认 `RPATH`/`RUNPATH` 包含 `$ORIGIN/../lib`。
  - `ldd` 检查无 `not found`，除系统基础库（`libc`/`libm`/`libpthread`/`libdl`/`librt` 等）外无意外宿主耦合。
  - `readelf -V` 检查最高 `GLIBC_` 版本符号 `<= 2.36`。
- 在干净的 `debian:bookworm-slim` 对应架构容器内冒烟执行 `initdb` -> `pg_ctl start` -> `pg_isready` -> `psql -c "SELECT version();"` -> `pg_ctl stop`。
- 若环境可访问 `fnos-developer` skill 脚本，执行：`python scripts/validate_fnos_project.py .`（启发式检查，不替代官方构建与真机验证）。

### 7.2 打包与签名
- 本地调试：`fnpack build --nosign`（仅限本地测试，**禁止用于上架**）。
- 正式构建：`fnpack cert status && fnpack build`（确认生成签名元数据，私钥不进仓库）。

### 7.3 真机验收矩阵（`appcenter-cli` / 应用中心）
分别在 `x86` 与 `arm` 目标设备上测试：
1. **安装与向导**：默认 `127.0.0.1:5432`、自定义主机/端口、带特殊字符密码、`config.env` 命令行安装。
2. **生命周期**：`start`、重复 `start`、`status`（运行 `0` / 停止 `3`）、`stop`、重复 `stop`、设备重启后自启/恢复。
3. **异常与边界**：端口被占用阻断启动；越界/非数字端口（如 `80`、`70000`、`abc`）拒绝；非法 `wizard_host`（含引号/换行/空格）拒绝且旧配置可用。
4. **配置变更**：通过配置向导修改主机（`127.0.0.1` <-> `0.0.0.0`）和端口并确认新地址生效、旧端口释放。
5. **安全审查**：确认进程以包用户而非 `root` 运行；`ps`、日志、配置文件不含明文密码；远程 TCP 拒绝无密码/`trust` 连接；数据目录权限收紧且未暴露为共享目录。
6. **升级与卸载**：同主版本覆盖升级数据无损；卸载“保留数据”与“删除数据”两种分支符合预期。

---

## 8. 已确认决策与剩余待补项

已确认：
1. `appname`：`fn-postgresql`；`display_name`：`PostgreSQL`。
2. PostgreSQL 主版本：`19.x`（首版锁定 `19.0`，并保留完整 `contrib` 模块）。
3. 二进制方案：`debian:bookworm` 容器矩阵（`linux/amd64` + `linux/arm64`）自编译可重定位包。
4. 首期形态：无桌面 Web UI 的纯原生服务 + 安装/配置向导（支持超级用户密码及可选创建普通业务账号与专属数据库）。
5. 预装扩展：构建期尝试集成 `pgvector`（默认锁定 `v1.0.0`，通过构建开关控制，并保留内置 `contrib` 扩展如 `pg_stat_statements`、`pg_trgm`、`pgcrypto`、`uuid-ossp` 等）。
6. `maintainer` 与 `maintainer_url`：暂留空（正式提交上架前按平台要求补全）。
