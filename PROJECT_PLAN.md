# ICTW PROJECT_PLAN

> 唯一现行版本记录。这里只保留产品目标、关键决定、当前发布状态和升级方向。历史施工与验证按下方里程碑索引查阅。

## 当前目标

**ICTW 3.1（客户端 Build83，宁波后端 Build82）** 按作者确认的第二版原型，让 iPhone 和 Mac 都能从书架进入创作、读稿、删改和定稿，也能独立沉浸阅读。旧书保留供阅读，清除 2.x 历史记忆，创作依据统一为作者资料和定稿原文。

## 关键决定

- 书架提供最近打开、继续创作或阅读和全部书籍。目录按章序倒排，可进入人物卡、世界观、书内搜索、导出和设置。Mac 可收起目录，iPhone 分层返回，两端都有完整创作能力。
- 每章在单栏 Bible 与正文间切换。标题、自由输入的 Bible、手选参考人物、背景和找灵感集中在创作面，保留作者备注、已有稿件导入及草稿保护。格式提示不改写输入。
- Reader 按章序通读同书此前全部定稿，排除草稿、当前章及后文。没有前文可直接创作，容量不足或内容缺失须提示，禁止静默截短、跳章或用旧摘要替代。
- Reader 整理因果、人物认知、关系变化、承接位置和未决事项，不安排剧情。有效背景可复用，前文、取材或生效配置改变后失效。查看不调用模型，主动刷新不改正文。
- Writer 与 Checker 共用同一份背景和原始世界观、已选人物卡、Bible。人物出场以 Bible 为准，变化以定稿为准，允许自然引入或沿用配角，不自动建卡或补选。尊重叙述顺序、倒叙、插叙及收束边界。
- Writer 须正常结束且正文至少 4000 个去空白字符，不设产品上限。首次不足或截断最多按相同输入完整重写一次。程序校验和任务归属通过即显示新稿，可边读边等审稿。
- 未定稿正文支持多选删段、全文编辑、取消及撤销上次删改。重新生成须确认，成功替换前取消或失败保留原稿，替换后不可找回上一稿。旧拒稿、未通过校验的候选及其逐字引证始终不公开。
- 审稿有疑点、服务失败或修改后结论失效，均保留正文，可复查或明确确认后定稿。定稿独立复检正文，空稿不放行，作者短稿另需明确确认。定稿只读，重新编辑保留正文并提示后续背景可能变化。
- 阅读支持隐藏界面、章节切换、进度与续读、字号、行距和暖纸、白色、浅绿、夜间主题。书架和本书搜索按命中内容分类并定位，编辑后及时更新。TXT 可导出本章、全书、各章 Bible 或人物卡与世界观，保留其他有效导出能力。
- Reader、Writer、Checker、灵感创造师各用一页编辑人格与模型参数，一次保存全部生效，任一冲突或校验失败都保留待改内容。单书可分别跟随全局，也能恢复整个角色的继承。展示实际能力和只读系统规则，保留有效自定义配置。
- Reader 支持自动跟随 Writer，固定开启深度思考，默认取可用最高档。灵感创造师固定关闭思考，打开页面不发请求，主动生成才取此前定稿节选。至少两章有有效来源可承接，否则自由发想。人物仅作参考，空 Bible 或未选人物不阻断。
- 灵感保留标题锚点、可选推进边界及每条 200–300 个去空白字符的约束，默认三条。推进边界仅用于本次请求。全部角色取消姓名白名单、身份准入和姓名豁免。
- 退役 2.x 写作、检查、筛选、提取、归档和旧角色，清除旧记忆、人物动态投影及其冗余副本。保留所有书、章节顺序与标题、正文、定稿与草稿、Bible、人物设定及关联、世界观、作者备注和有效设置。旧包恢复为新书，不恢复旧记忆。
- 保持 3.0 客户端过渡可用。精简写作快照，取消旧归档影响预演，保留输入完整性、任务所有权与跨端版本保护。迟到响应、取消、切书或切章不得覆盖新编辑。离线阅读、本地草稿、备份恢复、导出保护和错误脱敏继续有效。

## 当前状态

- **客户端 ICTW 3.1（Build83）已于 2027-01-01 发布并完成 Mac 换装。** 不可变标签 `v3.1-build83` 对应 `dba5d48`。[客户端发布记录](archive/plans/v3.1-build83_execution.md)
- Build83 仅换用深青底、翻页书和朱红书签图标，递增双端构建号。创作、阅读、模型设置和数据处理行为保持不变。
- 双端签名 Release、iOS 描述文件及图标像素核对通过。Mac 用隔离样书实测全文编辑与定稿阅读，正式包启动、签名和图标复核通过。
- iOS 3.1（Build83）待作者通过 Xcode 安装。设备支持 `iPhone18,4` 待现场核验，保留相关缓存。
- **宁波后端维持 3.1（Build82）**，对应 `v3.1-build82`、`944b9ee`，Alembic `20270101_0017`。本次未连接服务器或变更数据库。[上次后端发布与恢复记录](archive/plans/v3.1-build82_execution.md)
- Build82 已完成创作与阅读分离、合并角色设置和旧记忆退役。保留旧书及作者资料，3.0 客户端可过渡使用。界面对照见 `.deploy/Build82/screens/index.html`。
- Build82 上线时验证了迁移前后两个恢复点和受保护数据的一致性，保留原有恢复集。客户端回退可使用 `.deploy/Build82/ICTW.app`。
- 经确认的 Build83 四项测试输出已移入废纸篓，原路径无残留。正式包、验收与清点记录在 `.deploy/Build83/`。
- 工作区原有学习记录、规范路径和工程排序改动保留。本轮没有进行真实书稿或模型测试。

## 下一步与验收

- 由作者在 iOS 真机安装并试写，评价交互和生成质量。尚无已知阻断问题。
- 如需回退，先保护升级后数据。已有新增写入时禁止用旧库直接覆盖。

## 里程碑索引

- 3.1（Build83）双端更换应用图标，仅客户端发布。[发布记录](archive/plans/v3.1-build83_execution.md)
- 3.1（Build82）双端创作与阅读重做、旧记忆退役，后端与 Mac 已上线。[发布记录](archive/plans/v3.1-build82_execution.md)
- 3.0（Build81）人物卡改为参考，精简 Reader、Writer、Checker 的任务说明。[发布记录](archive/plans/v3.0-build81_execution.md)
- 3.0（Build80）Reader、可见稿审稿与直接定稿。后端、Mac 已发布，iOS 签名通过。[发布记录](archive/plans/v3.0-build80_execution.md)
- v2.4.0（Build79）完成代码结构整理和双端构建，后端与 Mac 已上线，无数据库迁移。[发布记录](archive/plans/2026-12-19-structure_execution.md)。
- v2.4.0（Build78）：归档承接分类错放改为程序剔除并补全中文原因，后端两文件上线、Mac换装，无迁移；[发布记录](archive/operations/2026-11-02-build78-deployment.json)。
- v2.4.0（Build77）：Bible自由输入格式提醒、Writer精简及Checker叙述顺序/收束边界对齐已发布，Extractor不变，Mac换装完成，iOS待Xcode覆盖安装；[发布记录](archive/operations/2026-10-09-build77-deployment.json)。

- v2.4.0（Build75–76）：跨章承接、原文选择与显式质量优先设置已发布；两项review问题修复闭环，生产迁移、Mac换装及资源收尾完成，iOS待Xcode安装；[施工与验收记录](archive/plans/v2.4.0-build75-chapter-continuity-plan.md)。
- v2.3.4（Build73–74）：iOS交互与重写归属修复已发布，Mac换装完成，iOS待Xcode安装；[施工与验收记录](archive/plans/v2.3.4-build73-ios-interaction-plan.md)。
- v2.3.3（Build72）：写作SOP错误诊断与恢复说明已发布，Mac换装和资源收尾完成，iOS待Xcode安装；[施工记录](archive/plans/v2.3.3-build72-error-recovery-plan.md)。
- v2.3.2（Build71）：累计Build65–71修复已发布，Mac换装、后端升级及资源收尾完成，iOS待Xcode安装；[版本记录](archive/plans/v2.3.2-build70-sop-plan.md)。
- v2.3.1（Build69，已随Build71发布）：17项整体Review及当时复查边界本地修复验收完成，新发现13项纳入Build70；[版本记录](archive/plans/v2.3.1-build69-reliability-plan.md)。
- v2.3.0（Build68）：整体SOP复审5项快修，作者编辑保护与检查/归档恢复；[版本记录](archive/plans/v2.3.0-sop-reliability-plan.md#build68快修)。

- v2.3.0（Build67）：重写资料稳定复用、Bible人格提示词补充与姓名协议冲突快修；[版本记录](archive/plans/v2.3.0-sop-reliability-plan.md#build67快修)。
- v2.3.0（Build66）：SOP复审6项及复验边界快修，承接未发布Build65；[版本记录](archive/plans/v2.3.0-sop-reliability-plan.md#build66快修)。
- v2.3.0（Build65）：发布后独立复审7项快修，已并入Build66；[版本记录](archive/plans/v2.3.0-sop-reliability-plan.md#build65快修)。

- v2.3.0（Build64）：Checker、复查恢复、章节所有权与历史记忆衔接修复已发布，双端统一版本；[施工记录](archive/plans/v2.3.0-sop-reliability-plan.md)、[发布证据](archive/operations/2026-09-25-build64-deployment.json)。

- v2.2.0（Build63，后端已部署）：Writer提示词加强Bible内过程展开与防凑字指导；保留4000字校验及既有重试，客户端仍Build62；[部署证据](archive/operations/2026-09-24-build63-deployment.json)。
- v2.2.0（Build62）：生产Review快修及关联问题已发布，Backend更新及Mac换装完成；[修复与验证记录](archive/operations/2026-09-24-build61-sop-flow-review.md#build62快修)。
- v2.2.0（Build61）：生成协议与SOP恢复11项修复已发布，Backend更新及Mac换装完成；[Review与发布记录](archive/operations/2026-09-24-build61-sop-flow-review.md)、[Release](https://github.com/linocai/Ictw/releases/tag/v2.2.0-build61)。
- v2.2.0（Build60）：Checker与生产SOP修复已发布，Backend迁移及Mac换装完成；[执行记录](archive/plans/v2.2.0-production-sop-plan.md)、[Release](https://github.com/linocai/Ictw/releases/tag/v2.2.0-build60)。
- v2.1.1（Build53–59）：错误可见性、空Bible、创作边界提示词和完全相同状态去重已发布；[执行记录](archive/plans/v2.1.1-error-visibility-plan.md)、[Build59发布](https://github.com/linocai/Ictw/releases/tag/v2.1.1-build59)。
- v2.1.0（Build47–52）：跨端revision、离线阅读/草稿、项目备份恢复、搜索、单书模型与Checker既有事实上下文；[完成记录](archive/plans/v2.1.0-unified-reliability-plan.md)。
- v2.0.4（Build46）：恢复重写与删除本章；[完成记录](archive/plans/v2.0.4-rewrite-and-delete-plan.md)。
- v2.0.2（Build44）：iOS交互与导出修复；[完成记录](archive/plans/v2.0.2-ios-interaction-plan.md)。
- v1.9.2（Build39）：灵感篇幅与推进边界；[完成记录](archive/plans/PROJECT_PLAN-v1.9.2-completed.md)。
- v1.8.3（Build34）：写作所有权、归档生命周期与终态事务；[完成记录](archive/plans/PROJECT_PLAN-v1.8.3-completed.md)。
- v1.8.1（Build32）：正文接受与归档分离、每章单一有效记忆来源；[完成记录](archive/plans/PROJECT_PLAN-v1.8.1-completed.md)。

## 后续 Backlog

- 标签、分卷、手动排序与推送按已有产品决定移除，不作为未来项保留。
