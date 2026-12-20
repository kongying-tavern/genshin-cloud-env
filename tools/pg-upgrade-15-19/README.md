# PostgreSQL 15 → 19 数据库升级操作说明

本目录是空荧酒馆部署环境做 PostgreSQL 15 → 19 升级的**一次性操作方案**，适用于各个部署实例，具体库和数据因实例而异。它不适用于其它版本组合。

上手前先读懂三点：

1. **升级用 pg_upgrade，不走导出/导入。** 停机、备份与目录改名仍要做：改名阶段把原 `postgresql/` 改为 `postgresql15/`（旧集群），腾出 `postgresql/` 给新集群，这正是 pg_upgrade 要求的目录布局。数据复制用 `--copy`，需占用更多磁盘空间。
2. **谁是主库由部署的配置版本决定，脚本不改 compose。** 升级配置里 PG 15 / 19 并存，19 使用 `postgresql` 这个服务名（应用写死连 `postgresql:5432`），15 由 profile 隔离、默认不启动；升级前的旧配置只有 15。因此 `migrate.sh` 不动配置，只做数据准备与验证，`cutover` 也只做收尾清理。
3. **只有初次停机和上线验收需要人工。** 其余阶段的临时容器由脚本启停与清理，遵循统一的清理规范（见"容器清理规范"一节）。

数据目录终态只有两个：`postgresql/`（PG19）和 `postgresql15-backup/`（回退源，始终保留，可按需清理）。旧集群 `postgresql15/` 由 `cutover` 删除，回退靠备份、不靠旧集群。配置与数据如何分工，见"PG 15 / 19 定义并存"一节。

### 目录结构

```
tools/pg-upgrade-15-19/
  README.md               # 本文：操作说明 + 迁移验证标准
  migrate.sh              # 全流程入口：rename/repair/check/upgrade/verify/stats/cutover/rollback
  helpers/                # 辅助脚本：由 migrate.sh 调用，不直接对操作者暴露
    upgrade.sh            # 升级驱动：由 migrate.sh 调用
    docker-compose.yaml   # 迁移各阶段容器的编排
    pg-upgrade-entry.sh   # 容器内入口
    verify-objects.sh     # 定义级对象比对
```

所有命令都从**项目根**执行；`helpers/` 下的脚本由 `migrate.sh` 调用，无需直接执行。

### 路径转换约定

- 脚本用 bash 执行，Linux 与 Windows（如 Git Bash）都可以运行，Docker 不限具体实现。
- `.env` 里 `DATA_DIR` 按当前系统的路径写法填写；Windows 路径用双反斜杠转义（如 `E:\\path\\to\\data\\`）。
- 挂载路径由脚本转换后传给 Docker，无需手工换算。

---

## 一、关键约定

`DATA_DIR`、`PGSQL_USER`、`PGSQL_PASS`、`PROJECT_NAME` 从项目根 `.env` 读取，也可用 `--env-file <path>` 覆盖。

两端 `initdb` 的 bootstrap superuser（也是 pg_upgrade 的 `-U`）由入口脚本从旧集群 `pg_authid` 的 oid 10 自动探测，无需配置。它必须与旧集群同名且同为 oid 10，与业务用户 `PGSQL_USER` 不同。业务用户由 pg_upgrade 迁移角色带到新集群，无需在此配置。探测失败会直接报错，不做回退。

### 容器清理规范

迁移各阶段用的都是独立临时容器，不启动正式容器 `${PROJECT_NAME}-postgres`（由 `cargo make` 启停）。清理遵循一条原则——**谁启动谁清理，用完即销毁**：

- 每个阶段结束前销毁自己启动的临时容器，下次使用时重新创建，不复用、不残留。
- 无论阶段成功还是失败（含中途异常退出）都会清理，无需人工介入。

### PG15 连接认证

PG15 集群 `postgresql15/` 来自正式服务器的原始数据目录，其 `pg_hba.conf` 的 `local` 规则是 `peer`。容器内系统用户与业务用户 `PGSQL_USER` 不同名，走 Unix socket 会被 peer 认证拒绝。PG19 集群由官方镜像 `initdb` 生成，`local` 规则是 `trust`，不受此约束。

两类连接分别处理：

- **repair / verify 的 psql**：显式 `-h 127.0.0.1` 走 TCP，命中 `scram-sha-256` 规则，`PGPASSWORD` 才会生效。
- **check / upgrade 的 pg_upgrade**：工具强制以 Unix socket 连接旧集群，`-h` 对其内部连接无效。入口脚本在启动阶段把 PG15 的 `local all all` 规则从 `peer` 改为 `trust`，`host` 的 scram 规则不变。改动写在宿主机 `postgresql15/pg_hba.conf`，保留到 cutover 删除旧集群。回退用的 `postgresql15-backup` 是 rename 时的干净副本，不受影响。

### PG18+ 挂载点差异

`postgres:18` 起官方镜像改了数据目录布局（`docker-library/postgres#1259`），`PGDATA` 默认值从 `/var/lib/postgresql/data` 变为按主版本分的 `/var/lib/postgresql/<major>/docker`。本方案里两个集群的挂载如下：

| 容器 | 宿主机目录挂到容器 | 容器内 PGDATA | 宿主机数据实际落在 |
|---|---|---|---|
| PG15（旧集群） | `${DATA_DIR}/postgresql15:/var/lib/postgresql/data` | `/var/lib/postgresql/data` | `postgresql15/` 根 |
| PG19（新集群） | `${DATA_DIR}/postgresql:/var/lib/postgresql/19/docker` | `/var/lib/postgresql/19/docker`（即挂载点本身） | `postgresql/` 根 |

- **PG19 直接挂到 `/var/lib/postgresql/19/docker`**：这正是 PG18+ 官方镜像的默认 `PGDATA`。挂载点即 `PGDATA`，宿主 `postgresql/` 根下直接就是 `PG_VERSION`、`base/` 等，不再多一层 `docker/`。宿主目录结构直观，且与官方镜像布局完全一致。路径中的 `19` 对应目标主版本，换版本时需同步改这一层。
- 挂错路径的后果：把 PG19 挂到 `/var/lib/postgresql/data`，镜像 entrypoint 报 `Error: in 18+, these Docker images are configured ...` 并 `Exited (1)`；把 PG19 挂到 `/var/lib/postgresql/19`（不含 `docker`），则镜像仍按默认 `PGDATA` 在挂载点内自建 `docker/` 子目录，数据落到 `postgresql/docker/`，与本方案不符。

### PG 15 / 19 定义并存

这个工具要在 main 分支的 git tag `db/pg-upgrade-15-19` 上运行：这份 tag 对应的配置里 PG 15 / 19 并存，起点是 PG15 的数据和环境。换用其他版本的配置，不保证脚本能跑。

这里的 tag 指 git tag，与镜像 tag 无关；部署机上不必装 git，拿到这个 tag 对应的配置内容即可。

"谁是主库"由部署的配置决定，脚本不改 compose。配置和数据分开处理：tag 管的是仓库里的代码和 compose 配置；`DATA_DIR` 下的 `postgresql/` 等是本地持久化文件，不在仓库里，当前是 PG15 还是 PG19 由本地的 `PG_VERSION` 决定，靠 `migrate.sh` 的文件操作推进。所以升级时部署 PG 15 / 19 并存配置、数据由脚本升成 PG19；回退时部署旧配置、数据用备份恢复，两件事各做各的。

配置对比如下：

| | 升级前版本（旧配置） | 升级版本（PG 15 / 19 并存配置） |
|---|---|---|
| service `postgresql` | `postgres:15` + `postgresql:/var/lib/postgresql/data` | `postgres:19` + `postgresql:/var/lib/postgresql/19/docker` |
| service `postgresql15`（兜底） | 无 | `postgres:15` + `postgresql15:/var/lib/postgresql/data`，带 `profiles: [legacy15]`，默认不启动 |
| 应用连接串 | `jdbc:postgresql://postgresql:5432/...` | 不变，仍连 service 名 `postgresql`（此时指向 19） |
| `depends_on` | `postgresql: service_healthy` | 不变，服务名仍是 `postgresql` |

配置要点：

- **service 名恒定**：应用连接串和 `depends_on` 都使用服务名 `postgresql`，靠 Docker DNS 解析，不是容器名或 IP。19 使用这个名字，应用无感、`depends_on` 不会指向空服务；`cargo make` 启动 19 时应用会自动等它就绪。
- **15 用 profile 隔离**：`profiles: [legacy15]` 让 `postgresql15` 默认不启动——`docker compose up` 不带 `--profile` 时只会启动 `postgresql`（19），满足"启动 19 时不启动 15"。
- **切换靠配置、不靠脚本**：脚本只处理数据文件，不改动 compose，避免和配置互相覆盖。
- **注意网络别名（alias）**：不要给 `postgresql15` 配置 `postgresql` 的网络别名，否则 Docker DNS 里同名会有两个解析目标，应用可能连错库。

回退就是把备份恢复到 `postgresql/`：`verify` 阶段 PG19 从没接过流量、没有新数据可丢，恢复后旧版本配置的 `postgresql` service 读到的就是 PG15 数据（详见第四节）。

## 二、完整时序

> 总原则：先停机 → 改名 → 修索引 → 只读预检 → 正式升级 → 定义级验证 → 收尾清理 → 部署升级版本、启 19。

### 步骤 0 — 停机

1. 停止**所有会写库的应用**（如 `cargo make api-down`，或用 `cargo make app-java-down` 停整个应用栈）。
2. 停止正式 PostgreSQL 容器（`cargo make dataenv-down`，确认 `${PROJECT_NAME}-postgres` 已退出（Exited））。
3. 确认这段窗口内没有其它进程在写入数据库。

> 升级用的是独立的临时容器，不使用旧容器。改名后**不要**再去 `docker start ${PROJECT_NAME}-postgres`——它会挂到空路径、把目录当空库处理。

### 步骤 1 — rename

```bash
bash tools/pg-upgrade-15-19/migrate.sh rename
```

先把 `${DATA_DIR}/postgresql` 完整复制到 `postgresql15-backup/`，再改名为 `postgresql15/`；校验源是 PG15、目标不存在、正式容器已停止。幂等：若已改名且备份就位则跳过。

> 备份要在 `mv` 之前做：后续临时容器会往 `postgresql15/` 写 `postmaster.pid`、`pg_stat` 等运行元数据；`postgresql15-backup/` 不被任何容器挂载，才是干净的恢复源。

### 步骤 2 — repair

```bash
bash tools/pg-upgrade-15-19/migrate.sh repair
```

源库可能因临时崩溃丢过索引文件（表现为 `pg_dump` 报 `could not open file`，pg_upgrade 也会因缺索引失败）。脚本逐库找出物理文件缺失的索引并重建：

1. **前置**：`postgresql15-backup/` 必须存在且是 PG15 数据目录。
2. **发现**：临时启动 PG15 容器，查出"catalog 有记录、物理文件缺失"的索引。
3. **重建**：对受影响库执行 `REINDEX DATABASE`（整库重建，覆盖系统+用户索引）。
4. **复查**：仍缺失就中止，不要继续 `upgrade`。

> `REINDEX` 会写 `postgresql15/`（迁移来源），`postgresql15-backup/` 不动。

### 步骤 3 — check

```bash
bash tools/pg-upgrade-15-19/migrate.sh check
```

执行 `pg_upgrade --check` 只读预检。命令以退出码 0 结束即表示预检通过，可直接执行 `upgrade`；失败脚本会报错退出。安全、可反复执行，不迁移数据。

`check` 生成的空目录会在结束后自动清理，`upgrade` 无需人工清空。若新目录里已有数据，脚本不会删，见第五节处理。

### 步骤 4 — upgrade

```bash
bash tools/pg-upgrade-15-19/migrate.sh upgrade
```

执行 `pg_upgrade --copy`：在 `postgresql/` 初始化 PG19 新集群，再把旧集群数据文件复制进去。

### 步骤 5 — verify

```bash
bash tools/pg-upgrade-15-19/migrate.sh verify
```

启动源端（`postgresql15/`，PG15）与目标端（`postgresql/`，PG19）两个容器，逐库比对两端的库、对象定义与表数据行数，确认迁移过来的对象在新集群里一致。比对项与通过标准见第七节；任一项不一致就停止，不要执行 `cutover`。

### 步骤 6 — 升级收尾：删旧集群与补统计

`pg_upgrade` 运行结束后有两类收尾：

- **删旧集群**：由 `cutover` 统一完成（步骤 7），不要执行 `delete_old_cluster.sh`。它删除的正是宿主 `postgresql15/`。`cutover` 删旧集群前会先确认备份就位。
- **补统计信息**：`pg_upgrade` 不迁移统计信息，新库首次启动后计划器只能靠默认估算；`vacuumdb` 需连到已启动的新集群，所以等 19 启动之后（步骤 8）再做。

### 步骤 7 — cutover

```bash
bash tools/pg-upgrade-15-19/migrate.sh cutover --yes
```

`verify` 通过后执行。`cutover` 不改 compose、不启动正式容器——谁是主库由部署的配置版本决定（见"PG 15 / 19 定义并存"）。它做三件事：

- 先确认 `postgresql15-backup/PG_VERSION` 是 15（备份是删旧集群后唯一的回退源，必须就位才继续）；
- 兜底清理可能残留的临时容器（遵循统一清理规范），再校验 `postgresql/PG_VERSION` 确为 19；
- 删除旧集群 `postgresql15/`。删除前备份已确认；回退靠备份，不靠旧集群。

数据层终态只剩 `postgresql/`（PG19）和 `postgresql15-backup/`（回退源，始终保留）。

### 步骤 8 — 启动 19 并验收

本流程部署的是升级配置，本地数据目录已由前面各阶段升成 PG19。启动应用（如 `cargo make app-java-up`）——`dataenv-up` 启动的就是 `postgres:19`，应用仍连 `postgresql:5432`（连接串不变）。

19 启动后补做统计。两条 `vacuumdb` 命令在 19 容器内执行：

```bash
/usr/lib/postgresql/19/bin/vacuumdb -U <业务用户> --all --analyze-in-stages --missing-stats-only
/usr/lib/postgresql/19/bin/vacuumdb -U <业务用户> --all --analyze-only
```

也可调用脚本，幂等，失败或想再刷新随时重新运行：

```bash
bash tools/pg-upgrade-15-19/migrate.sh stats
```

按验收清单核对核心接口、数据，并用 `SHOW server_version;` 确认是 19。若新库报告 collation 版本警告（源库与镜像 libc 版本不同），可执行 `REFRESH COLLATION VERSION` 刷新，不影响升级。

## 三、命令速查

| 阶段 | 命令 | 前置条件 | 需 --yes |
|---|---|---|---|
| rename | `migrate.sh rename` | 已停机、`postgresql/` 是 PG15 且 `postgresql15/` 不存在 | 否 |
| repair | `migrate.sh repair` | `rename` 完成、`postgresql15-backup/` 存在 | 否 |
| check | `migrate.sh check` | `rename` 完成 | 否 |
| upgrade | `migrate.sh upgrade` | `check` 通过、新目录为空、磁盘空间充足 | 否 |
| verify | `migrate.sh verify` | `upgrade` 完成 | 否 |
| cutover | `migrate.sh cutover --yes` | `verify` 通过、备份就位；收尾清理并删旧集群 `postgresql15/`，不改 compose | 是 |
| stats | `migrate.sh stats` | 19 已由 `cargo make` 启动、容器运行中 | 否 |
| rollback | `migrate.sh rollback --yes` | 已停止容器；用备份恢复 `postgresql/` 数据目录 | 是 |

`migrate.sh` 通用参数：`--env-file <path>`（默认项目根 `.env`）、`--yes`（`cutover`/`rollback` 确认）、`--verbose`/`-v`（详细输出，默认不显示底层命令，密码一律不回显）。不带 stage 或 `--help` 输出完整帮助。

## 四、回退

回退是配置 + 数据两件事：

- **配置回退**：部署升级前的版本配置（旧 compose），`postgresql` service 变回 `postgres:15` + `postgresql:/var/lib/postgresql/data`。这一步由部署流程完成（将旧版配置发布上去，手段依环境而定，不要求部署机有 git），不由脚本改文件。
- **数据回退**：`migrate.sh rollback` 用历史备份 `postgresql15-backup/` 替换当前数据——先删除当前的 PG19 数据目录 `postgresql/`（回退就是因为数据有问题，不保留现场），再把备份复制成 `postgresql/`，使其重新成为 PG15 数据目录。备份本身不删，保持原样。

`rollback` 前先停止容器（应用 + 挂载 `postgresql/` 的容器），否则数据目录被占用无法安全替换。完整顺序：

1. 停止应用、停止挂载 `postgresql/` 的容器；
2. `bash tools/pg-upgrade-15-19/migrate.sh rollback --yes`（脚本停止临时容器、删除当前 PG19 数据、从 `postgresql15-backup/` 覆盖恢复成 `postgresql/`、备份保留；正式容器若仍在运行脚本会报错退出，所以第 1 步必须先停）；
3. 部署升级前的版本配置（旧 compose；把旧版配置发布上去，不要求部署机有 git）；
4. `cargo make app-java-up` 启动，按旧版本验收。

几点说明：

- 数据能回到升级前，是因为 `postgresql15-backup/` 是 `rename` 阶段从原目录完整复制、且从未被任何容器挂载的干净 PG15 数据（见步骤 1）。
- 新集群 `postgresql/`（PG19 数据）由 `rollback` 直接删除、不保留现场——回退正是因为数据有问题，保留也没有意义；备份 `postgresql15-backup/` 始终保留。
- 数据是否丢失：在 `verify` 阶段回退时，PG19 从没接过流量、没有新写入，备份恢复不丢业务数据。若已启动 19 运行一段时间后才回退，会丢这段时间的新数据。

**还没部署升级配置就想中止**：不用 `rollback`（数据目录还是 PG15）。停止临时容器、清空 PG19 目录 `postgresql/`；旧目录 `postgresql15/` 和备份都不要动。回退后想重新升级：清空 `postgresql/`、删除残留临时容器，再从 `repair → check → upgrade → verify → cutover` 重新开始。

## 五、失败处理与注意事项

- **`check`/`upgrade` 报旧集群有 `postmaster.pid`**：脚本会自动停止源端服务并清理残留 pid；若仍失败，确认没有其它容器挂 `postgresql15/`。
- **`upgrade` 报 `已初始化`**：`postgresql/PG_VERSION` 存在，说明 `check` 阶段留下的空壳没被清掉（正常由 `check` 自动清理）。若确认是上次真实升级的数据且无需保留，手动清空 `postgresql/` 再执行。
- **PG19 容器报 `in 18+, these Docker images are configured ...` 并 Exited (1)**：挂载点错了——挂到了 `/var/lib/postgresql/data`。必须挂 `/var/lib/postgresql/19/docker`，数据落 `postgresql/` 根（见"PG18+ 挂载点差异"）。
- **`verify` 报差异**：不要部署升级配置、不要启动 19。定义级差异打印在 `.cache/pg-upgrade-15-19/verify/`，按第七节定位。
- **`repair` 重建后复查仍有缺失**：不是单纯索引丢失，用备份恢复：停止容器、把 `postgresql15/` 移走保留现场、从 `postgresql15-backup/` 完整复制回 `postgresql15/`、重新执行 `repair`。
- **临时容器已存在**：无需手动清理，脚本按统一清理规范处理。
- **compose 不用脚本改**：主库版本由部署的配置版本决定，脚本不改动 compose；切换/回退前确认已部署目标版本的配置。
- **`rollback` 前没停止容器**：会报数据目录被占用——先停止应用和挂载 `postgresql/` 的容器，再 `rollback`。
- **改名后别启动旧容器**：正式容器 `${PROJECT_NAME}-postgres` 挂载写死在 `postgresql`，改名后启动会挂空目录。

## 六、脚本的边界

- 不改 compose（主库版本由部署的配置决定）；
- 不启动正式容器（由 `cargo make` 启动）、不停止应用、不自动判断"应用是否已完全停止"（靠人按步骤 0 保证）；
- 不删备份 `postgresql15-backup/`，不执行 `delete_old_cluster.sh`；
- 正式容器需人工先停：`rollback` 检测到它仍在运行会报错退出。

---

## 七、迁移验证标准

`pg_upgrade` 按数据文件迁移：库、表及数据、sequence 当前值随数据文件复制到 19；视图、函数、序列、触发器等对象定义随系统 catalog 一起迁移。统计信息不迁移（步骤 8 补），collation 版本因镜像 libc 不同可能需要刷新。验证针对的正是这些迁移过来的对象，确认它们在新集群里一致。

### 7.1 逐对象标准

| 对象 | 校验内容 | 为什么验到这一级 |
|---|---|---|
| 库 + owner | `pg_database` 清单 + `datdba` | owner 影响权限，需一致 |
| 表 | `pg_tables` 的 `schema.table` | — |
| 表数据 | 每表 `count(*)`（不用 `reltuples` 估算） | 行数是最低限度的数据完整性证据 |
| 视图 | `pg_get_viewdef()` 定义 | 名字相同但定义被改，一样是错 |
| 序列 | `last_value` / `is_called` | sequence 当前值：不验当前值就发现不了差异 |
| 函数 / procedure | `prokind`（f/p 区分）、`prosrc`（函数体）、`prolang`、`prosecdef`、`proowner` | 签名相同但函数体被改，验证会误报通过；procedure 与 function 要分开核对 |
| 触发器 | 所属表 + 名称 + 启用状态 + `pg_get_triggerdef()` | `pg_get_triggerdef` 已含完整事件定义 |

### 7.2 通过条件

库清单 + owner 一致，且 7.1 每一类对象在目标端与源端一致（行数、函数体、sequence 当前值、视图定义、触发器定义全部对齐），才允许部署升级版本、启动 19。任何一项不一致：停止，不要切换，按第五节排查。库大小仅作参考——版本间存储格式不同，大小可不同。
