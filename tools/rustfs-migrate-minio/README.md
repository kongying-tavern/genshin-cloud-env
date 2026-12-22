# MinIO 到 RustFS 数据迁移

把 MinIO 桶里的对象复制到 RustFS，并校验两端是否一致。脚本 `migrate.sh` 在宿主机运行，依赖 `docker` 和 `jq`。

本工具只搬对象数据。桶策略、服务账号、通知等初始化项不在迁移范围内，由 `rustfs-init` 从 `.env` 重建。

本工具绑定 `s3/rustfs-migrate-minio`，专属 tag 的绑定规则见 `tools/README.md`。该 tag 对应的配置里 MinIO 与 RustFS 两端并存，源端 MinIO 存有待迁移数据。

## 迁移流程

### 迁移前

```bash
cargo make img-down
cargo make minio-up
cargo make rustfs-up
```

- `img-down`：停止全部图片相关服务，从干净状态开始。
- `minio-up` / `rustfs-up`：只启动 MinIO 与 RustFS 两端对象存储本体，不启动 proxy 与两个 img2webp，避免迁移复制写入触发转换与队列积压。
- 两个 up 任务会连带启动各自 compose 内的初始化与权限服务，保证存储、桶与服务账号就绪。

### 执行迁移

脚本没有一次完成复制和校验的子命令，按顺序分别执行：

- `migrate --dry-run`：只预览复制计划，不执行复制。
- `migrate`：复制对象，只补差异，不删除目标端独有对象，重复执行安全。运行时输出进度与汇总。
- `verify`：逐对象对比两端，输出差异与汇总。退出码 0 表示一致，1 表示有差异，其他非零表示校验出错，便于 CI 判断。

### 迁移后

确认切换后按顺序执行：

```bash
cargo make img-down
cargo make rustfs
cargo make rustfs-img2webp
cargo make rustfs-proxy
```

- `img-down`：停止全部图片相关服务，包括迁移前启动的两端对象存储。
- `rustfs` / `rustfs-img2webp` / `rustfs-proxy`：三个任务都包含构建与启动，只重建 RustFS 一侧。img2webp 与 proxy 用本地源码构建，rustfs 本体使用公共镜像。
- 图片访问改走 rustfs-proxy，MinIO 一侧不再启动。

## 连接配置

两端连接信息全部从 `.env` 读取，缺少必要变量直接报错，不做交互输入，也不接受逐个连接参数。对应变量：

- 源端 MinIO：`MINIO_PORT_API`、`MINIO_BUCKET_IMAGE`、`MINIO_KEY`、`MINIO_SECRET`。
- 目标端 RustFS：`RUSTFS_PORT_API`、`RUSTFS_BUCKET_IMAGE`、`RUSTFS_SVC_KEY`、`RUSTFS_SVC_SECRET`。

凭证用服务账号，管理员凭证留给控制台登录。
