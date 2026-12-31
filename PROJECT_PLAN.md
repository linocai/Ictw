# ICTW PROJECT_PLAN

> 唯一现行版本记录。这里只保留产品目标、关键决定、当前发布状态和升级方向。历史施工与验证按下方里程碑索引查阅。

## 当前目标

**ICTW 3.0（Build80，已立项，尚未发布）** 让 Reader 通读本书此前所有定稿原文，为当前章整理背景。Writer 按作者任务创作，通过程序校验即把新稿交给作者。Checker 提供审稿意见，作者决定如何处理，接受后直接定稿。

## 关键决定

- 3.0 用 Reader 替代记忆筛选。按章序读本书当前章之前的全部定稿原文，排除草稿、当前章及后文，不依赖旧归档是否齐全。没有前文时可以直接创作。
- 前文保持稳定顺序和格式，本章任务放在其后。容量不足或读取不完整时说明原因，不静默截短、不跳章、不用旧摘要顶替原文。
- Reader 默认开启深度思考，支持时默认使用最高档 max。双端显示实际可用能力，保留全局与单书设置、已有模型和自定义人格。
- 背景按主题用自然语言整理已发生的事、人物已知与现状、承接位置、相关未决事项和不确定之处。Reader 不改写 Bible，不安排本章剧情，不把推测当成事实。
- 同一章的有效背景可复用，相关前文或本章取材依据变化后重新读取，作者也可主动刷新。只查看已有背景不发起模型请求，刷新不改正文。
- Writer 与 Checker 共用同一份背景，各自直接收到原始世界观、已选人物卡和 Bible。人物出场仅以本章授权及明确豁免为准，前文或背景不能额外授权。
- 作者的本章任务、叙述顺序和收束边界优先。鼓励在当前情节中横向展开动作、感受、互动和细节，避免靠越过终点或重复推进凑字。允许倒叙、插叙和渐进变化。
- Bible 仍自由输入，格式提示只作提醒。Writer 正文正常结束且至少 4000 个去空白字符，不设产品上限。首次不足或截断时最多以完全相同输入重写一次，不追加反馈。
- 程序校验通过且任务仍有效时，新稿立即成为当前正文。审稿发现问题时以自然语言说明依据和原因，作者可修改、重写或明确忽略后接受。审稿服务故障表示尚无结论，可单独重查当前稿。
- 接受时独立校验当前正文，空稿、未选或重名人物等硬性问题不能绕过，作者自带短稿须明确确认。3.0 接受后直接定稿，不调用 Extractor，下一章即可读取原文。
- 保留旧数据、人物时间线和项目包恢复能力，旧客户端原流程过渡可用。新流程不公开旧拒稿及其逐字引证，不提供候选选择入口，不批量重提，不将未归档的新定稿视为写作障碍。
- 操作与原书、原章和发起时的编辑内容绑定。旧任务、跨端响应和取消操作均不得覆盖后续编辑。设置、草稿、离线阅读、导出保护与错误脱敏保持有效。

## 当前状态

- 已授权实施 3.0（Build80）、独立内部审查及完整发布。当前没有需用户决定的产品事项。
- 已记录的生产后端与本机 Mac 版本为 **v2.4.0（Build79）**，标签 `v2.4.0-build79` 指向 `afaf76f`。[发布及恢复核验记录](archive/plans/2026-12-19-structure_execution.md)。
- 开工基线为 main 的 `e1fb0e9`，相对 Build79 标签仅补充发布记录。既有错误记录、项目规范和工程排序改动须保护，发布前复核实际在用版本。
- Build79 的 macOS 成稿与空白草稿编辑页已验证，iOS 签名构建已通过。真机安装和用户文学体验未核验。
- 3.0 首要目标是让同书此前定稿原文完整进入 Reader，并使作者能在双端查看和刷新本章背景。
- 新稿可见时点、后台审稿、单独复查和定稿须在双端保持一致，防止故障、取消或迟到结果恢复旧稿。
- 3.0 验收只用合成数据和模拟模型。禁止查看真实书籍内容、生成或重提真书、调用真实模型；文学效果由作者自行验收。
- 旧版恢复集保留。上线后产生新数据时，不得用发布前整库覆盖，回退须保留新写入并核对兼容性。
- [3.0 执行记录](archive/plans/v3.0-build80_execution.md)已登记基线与接口约定。工程验证、内部审查、部署、签名和资源收尾均待核验。

## 本轮交付目标与后续升级方向

- 读写承接可追溯，历史变化能使旧背景失效，重复写作按需复用。容量或模型故障能定位到环节，失败后仍可安全恢复。
- 双端能区分整理背景、写作、审稿、作者决定与已定稿。当前稿审稿结果和故障恢复只作用于对应正文，作者编辑、切书、切章或重启后仍安全。
- 灵感创造师适配不再自动归档的新定稿，保留主动触发、来源可核对、无历史自由发想及现有简洁操作。
- 旧客户端、旧项目包、历史时间线可继续使用。新项目包可恢复定稿、草稿和单书配置，旧资料无需重新提取。
- 工程验收以合成流程、兼容性、双端构建和签名、独立内部审查及生产就绪为准。Mac 换装验证使用隔离的合成内容，iOS 真机由用户通过 Xcode 安装。

## 里程碑索引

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
