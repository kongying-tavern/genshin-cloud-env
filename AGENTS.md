# AGENTS.md

本仓库给 AI 编码助手的约定。动手前先读 `README.md` 与 `tools/README.md`，本文件只写这两处没有的约定。

## Compose 格式

`services/**/compose.yaml` 遵守以下格式：

- 字段按相对顺序排列，缺失字段跳过：`container_name` → `hostname` → `image` → `depends_on` → `networks` → `ports` → `environment` → `volumes` → `restart` → `healthcheck`。
- 同一 `services` 下的服务之间保留一行空行，服务注释随其服务块。
- 顶层块（`name` / `include` / `services`）之间留一个空行。
- `volumes` 先按路径来源分组：本地路径（`./`）在前，`${DATA_DIR}` 在后。
- 每组内按重要性从主要到次要排列。分组优先于组内排序。

## .env.example 说明

- 注释只写必要信息，例如硬校验约束（长度、字符限制）、默认值风险。
- 建议性表述不写，例如「独立强随机值」。
- 变量名已表意或信息重复的不写注释。

## 本地配置

- 本仓库只认 `.env.example` 与 `services/**/templates/` 下的模板；`.env` 及后端项目里的本地配置文件视为不存在。
- 改动只依据受控文件，不读取本地 `.env` 作为基准，也不修改或提交本地配置。

## 文档格式

- 用真实的标题层级表达结构，不用单独一行的加粗文本充当伪标题。
- 标题层级随内容层级递进，不跳级。
- README 目录树只列含被跟踪文件的目录；探查时以 git 跟踪的文件为准，忽略本地残留的空目录（git 不跟踪空目录，clone 后不会出现）。

## 提交

- 按功能点拆分提交，遵循 Angular Commit 格式：`<type>(<scope>): <subject>`，type 用 `feat` / `fix` / `docs` / `refactor` 等约定值。
- 正文细节用 Markdown 无序列表逐条描述，列表项之间不加空行。
- 正文放在单个 `-m` 内，列表项用真实换行分隔（Bash 单引号里写 `\n` 只会得到字面字符）；不要用多个 `-m`，git 会在参数之间插入空行。
- 功能提交通过 GitHub PR 处理，AI 不操作 PR。
- 用户要求做 PR 时，AI 判断功能是否齐全、能否合并，可合并时给出 PR 标题与描述。
- 不主动推送，不打 tag。
