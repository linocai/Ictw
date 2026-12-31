# ICTW / LinoI

ICTW / LinoI 是一个个人小说写作工作台，由 SwiftUI iOS、macOS App 和 FastAPI 后端组成。已发布版本与安装状态见 [PROJECT_PLAN.md](PROJECT_PLAN.md)。写作流程为：

```text
Reader → Writer → 程序校验 → 显示新稿 → Checker → 作者接受
```

## 项目结构

- `App/LinoI/`：iOS App 与双端共享源码，target `LinoI`，Bundle ID `com.lino.linoi`。
- `App/LinoI/Models/` 按业务组织模型和展示规则，`Stores/` 管理会话、书库、人物、编辑、灵感与设置。两端共用切书时的草稿保护逻辑。
- `App/LinoIMac/`：macOS App，target `LinoIMac`，产品名 `ICTW`，Bundle ID `com.lino.linoi.mac`。
- `Backend/`：FastAPI、SQLAlchemy、Alembic 和 SQLite 后端。
- `Backend/app/routers/chapters.py` 注册章节接口。3.0 在 `writing_v3.py` 和 `accept_v3.py` 提供写作、复查、背景和直接定稿接口。兼容端点保留对旧客户端及旧记录的支持。
- `Backend/alembic/`：生产数据库迁移；生产启动不会自动修改表结构。
- `AGENTS.md`：Codex 的项目级操作规范。
- `PROJECT_PLAN.md`：项目唯一权威计划入口。
- `archive/` 保存历史资料。旧界面源码保存在 `archive/legacy-ui/`，已移出两个 App 的编译目标。当前界面入口是 `V2IOSRootView` 和 `V2MacDeskRoot`。

仓库目录已从 `LinoI` 改名为 `Ictw`。工程名、target、Bundle ID、Keychain/UserDefaults 键和本地草稿目录仍保留历史标识，不应批量改名。

## 当前能力

- Reader 以同书当前章节之前的全部定稿为依据整理本章背景。没有前文时无需调用，背景可查看、可主动刷新，依赖变化后重新准备。查看资料本身不会触发模型调用。
- Writer 围绕本章任务创作，直接使用作者原始 Bible、世界观和已选人物卡，参考 Reader 整理的背景。保留作者的全局和单书人格设置。
- Writer 必须正常结束且至少 4000 个去空白字符。首次长度或截断失败最多按相同输入完整重写一次。
- 符合要求的新稿在检查期间即可阅读。Checker 用自然语言提示问题，检查服务失败可单独重查，不会自动重写或退回上一稿。编辑后原检查失效。
- 作者明确接受后直接定稿。人物卡由作者自行选择作参考，出场以 Bible 为准，人物变化以既有定稿为准。允许临时或再次出现的配角，不自动建卡或补选，写作、审稿和定稿均不按姓名拦截。旧归档和时间线只作历史资料，直接定稿不依赖 Extractor。支持恢复旧项目包和 3.0 直接定稿。
- Reader、Writer、Checker 和灵感创造师可独立配置。模型调用审计不得记录提示词、API Key 或正文。
- 独立的“灵感创造师”可读取当前章节标题、Bible、所选人物和有效历史，正常请求固定返回 3 张正文为 200–300 个去空白字符的灵感卡（公开协议与逐卡校验仍兼容 3–5 张）；已定标题只作构思锚点，卡片统一显示固定方向标签。用户可选写一句“这一章最多推进到哪里”，约束关系、主线和整体节奏；未填写时默认只推进最小但有意义的一步。Agent 可通过若干自然衔接的互动、动作、内心、回忆、环境或意象场景来构思连贯章节进程，也可只用一个文学性持续场景；不输出场景编号或固定剧情栏目。有效历史足够时承接真实来源，不足时自动自由发想。打开界面不会读取或请求，只有点击明确按钮才开始；采用只写入本地 Bible 草稿，不进入写作流程，也不会自动保存。
- 支持 DeepSeek V4 Pro/Flash、GLM 5/5.1/5.2、Gemini 3.5 Flash 的显式推理能力。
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
6. 验证鉴权健康、数据库版本、单实例与代码一致性。开发测试仅使用合成资料与模拟模型。

生产入口、服务器位置、网络地址及完整运维拓扑不在公开文档中披露。生产服务器配置、`.env`、SQLite 数据、SSH 凭证和发布二进制均不进入仓库；完整运维事实只保存在仓库外的私有运维文档中。

### 生产回退

回退前停止服务并核对新写入及数据库兼容性。优先回退代码，禁止以旧整库直接覆盖发布后的业务数据。所有会删除逻辑数据的 downgrade 默认拒绝执行，并且在第一条 DDL 前退出。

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
