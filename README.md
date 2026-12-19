# ICTW / LinoI

ICTW / LinoI 是一个个人小说写作工作台，由 SwiftUI iOS、macOS App 和 FastAPI 后端组成。已发布版本与安装状态见 [PROJECT_PLAN.md](PROJECT_PLAN.md)。写作流程为：

```text
Memory Selector → Writer → Checker → 用户接受 → Extractor
```

## 项目结构

- `App/LinoI/`：iOS App 与双端共享源码，target `LinoI`，Bundle ID `com.lino.linoi`。
- `App/LinoI/Models/` 按业务组织模型和展示规则，`Stores/` 管理会话、书库、人物、编辑、灵感与设置。两端共用切书时的草稿保护逻辑。
- `App/LinoIMac/`：macOS App，target `LinoIMac`，产品名 `ICTW`，Bundle ID `com.lino.linoi.mac`。
- `Backend/`：FastAPI、SQLAlchemy、Alembic 和 SQLite 后端。
- `Backend/app/routers/chapters.py` 注册章节接口。写作、检查和归档分别在 `chapter_writing.py`、`chapter_checks.py` 和 `chapter_archives.py`，共用并发控制与返回值处理。
- `Backend/alembic/`：生产数据库迁移；生产启动不会自动修改表结构。
- `AGENTS.md`：Codex 的项目级操作规范。
- `PROJECT_PLAN.md`：项目唯一权威计划入口。
- `archive/` 保存历史资料。旧界面源码保存在 `archive/legacy-ui/`，已移出两个 App 的编译目标。当前界面入口是 `V2IOSRootView` 和 `V2MacDeskRoot`。

仓库目录已从 `LinoI` 改名为 `Ictw`。工程名、target、Bundle ID、Keychain/UserDefaults 键和本地草稿目录仍保留历史标识，不应批量改名。

## 当前能力

- 写作与提取均为后台任务：`POST /write`、`POST /accept` 立即返回 `WriteJobStatus`，通过 `GET /chapters/{id}/job` 轮询到终态；任务状态持久化到 `job_runs`，重启后非终态任务标记 failed。客户端加载章节时会主动对账最新任务，后端用 `job_id` / `outcome_current` 区分当前终态与已失效旧结果。
- 字数按去空白字符计，只要求正文不少于 4000 字且正常结束，不设产品上限；首次长度或截断失败最多从同一输入完整重写一次。
- Memory Selector 从同书已完成历史中召回较多候选，按本章相关性排序后压缩成最多 8 条、合计最多 16 个来源的记忆简报；逐章复述会被程序退回纠偏一次，上一章尾段独立提供开场衔接。
- Writer 使用人物白名单，历史记忆不会自动授予人物本章出场权限；短名校验对单字名走左边界启发式（“森林”不再误命中“林”），并支持章级豁免。
- Writer 每次从同一份 Bible 与记忆上下文完整生成整章，不扩写旧稿；所有候选只在后端完整留档，双端不拉取或渲染候选全文。
- Checker 只举证 Bible 遗漏、矛盾和剧情越界，不修改正文或评价文风；Writer 新稿只有明确通过后才进入正文区，存疑、越界或检查不可用的稿件保持后台留档，但具体失败原因和必要证据仍会展示。用户手动编辑当前正文后仍可复查，并对当前可见正文明确覆盖接受。
- 用户接受正文后章节立即 finalized，Extractor 独立生成 v2 `summary + canonical facts + end_state_delta`；只有整体通过确定性校验的 revision 才能原子激活，失败不会撤销正文接受。
- Selector 与人物状态按历史章节只消费一个事实来源：活跃 v2 优先，否则使用仍具资格的 legacy adapter，避免新旧归档叠加。
- 每次 LLM 调用写入 `llm_call_audits`（role/model/耗时/usage/finish_reason/error_code），绝不记录 API Key、prompt 或正文。
- 五个现役 Agent 可独立绑定模型并编辑人格；不可编辑程序协议始终生效。Extractor 与灵感创造师为保证结构化输出和同步时延，由程序固定关闭思考模式。
- 独立的“灵感创造师”可读取当前章节标题、Bible、所选人物和有效历史，正常请求固定返回 3 张正文为 200–300 个去空白字符的灵感卡（公开协议与逐卡校验仍兼容 3–5 张）；已定标题只作构思锚点，卡片统一显示固定方向标签。用户可选写一句“这一章最多推进到哪里”，约束关系、主线和整体节奏；未填写时默认只推进最小但有意义的一步。Agent 可通过若干自然衔接的互动、动作、内心、回忆、环境或意象场景来构思连贯章节进程，也可只用一个文学性持续场景；不输出场景编号或固定剧情栏目。有效历史足够时承接真实来源，不足时自动自由发想。打开界面不会读取或请求，只有点击明确按钮才开始；采用只写入本地 Bible 草稿，不进入 Writer／Checker／Extractor 流程，也不会自动保存。
- 支持 DeepSeek V4 Pro/Flash、GLM 5/5.1/5.2、Gemini 3.5 Flash 的显式推理能力。
- 双端主层展示 Writer 实际记忆简报、上一章尾段、冲突提示和 Checker 双侧证据；原始审计来源默认折叠，长候选全文不进入 SwiftUI 视图树。
- 支持章节删除、人物事件级联和章节序号收拢。
- 旧 `chapter_style` wire 字段在兼容期继续可读写，内部统一为 `author_note`。

## 后端本地启动

```bash
cd Backend
python3.12 -m venv .venv
.venv/bin/python -m pip install -e '.[dev]'
cp .env.example .env
# 必填：APP_TOKEN 与 KEK_SECRET 仍是 change-me 占位值时后端拒绝启动
#   python -c "import secrets; print(secrets.token_urlsafe(32))"
.venv/bin/python -m alembic upgrade head
.venv/bin/python -m uvicorn app.main:app --host localhost --port 8787 --reload
```

必须在 `.env` 中设置高强度的 `APP_TOKEN` 与 `KEK_SECRET`。`.env`、SQLite 数据库和部署密钥均被 `.gitignore` 排除。

## App 构建

```bash
# iOS
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project App/LinoI.xcodeproj \
  -scheme LinoI \
  -configuration Debug \
  -sdk iphonesimulator \
  CODE_SIGNING_ALLOWED=NO \
  build

# macOS
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project App/LinoI.xcodeproj \
  -scheme LinoIMac \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

App 首次启动需要填写后端 HTTPS 地址和 Bearer Token，Token 保存在 Keychain。Debug 构建也可通过 Scheme 环境变量 `LINOI_DEBUG_TOKEN` 注入本地 Token；仓库不包含任何真实凭证。

## 测试

```bash
cd Backend
.venv/bin/python -m pytest -q

cd ..
App/Tests/run_client_state_tests.sh
```

测试覆盖数据库迁移、SQLite 外键、模型 capability、记忆压缩与来源、人物预检、Writer 单次完整重写上限、候选保留、Checker 三档结论与显式覆盖、Extractor 归档事务、章节删除，以及客户端冷启动/跨设备终态对账与失败缓存失效等场景。

## 生产部署

推荐顺序：

1. 确认没有运行中的写作任务。
2. 停止后端并备份数据库与代码。
3. 部署兼容后端。
4. 执行 `.venv/bin/python -m alembic upgrade head`。
5. 启动服务并检查 `/api/v1/health`。
6. 完成 Memory Selector、Writer、Checker、Extractor 烟测。

生产入口、服务器位置、网络地址及完整运维拓扑不在公开文档中披露。生产服务器配置、`.env`、SQLite 数据、SSH 凭证和发布二进制均不进入仓库；完整运维事实只保存在仓库外的私有运维文档中。

### 生产回退

常规回退是停止服务、恢复已核验的停服前 `linoi.db` 备份和旧代码包；不要把 `alembic downgrade` 当作常规回退。所有会删除逻辑数据的 downgrade 默认拒绝执行，并且在第一条 DDL 前退出。

只有已经得到单次人工授权、且演练或事故处置确实需要跨越受保护 migration 时，才可在停止服务、SQLite checkpoint 完成、独立备份通过 `integrity_check` 与 `foreign_key_check`、且备份与源库逐字节一致后，使用下列只读脚本创建一个不超过一小时的 manifest：

```bash
cd Backend
.venv/bin/python scripts/create_destructive_downgrade_manifest.py \
  --database /absolute/path/to/linoi.db \
  --backup /absolute/path/to/linoi-pre-downgrade.db \
  --output /secure/outside-repo/downgrade-manifest.json \
  --revision 20260814_0012 \
  --service-stopped

ICTW_DESTRUCTIVE_DOWNGRADE_CONFIRM=ICTW_ALLOW_DESTRUCTIVE_DOWNGRADE_ONCE \
ICTW_DESTRUCTIVE_DOWNGRADE_MANIFEST=/secure/outside-repo/downgrade-manifest.json \
.venv/bin/python -m alembic downgrade 20260809_0011
```

跨越多个受保护 revision 时，同一条 Alembic 命令必须为每个 revision 重复传入 `--revision`。manifest 是短时、单次命令的恢复证明，不得提交到 Git；脚本和迁移都不会输出数据库正文、密钥或备份内容。
