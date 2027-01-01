import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case assertion(String)

    var description: String {
        switch self {
        case .assertion(let message): return message
        }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw TestFailure.assertion(message) }
}

private func makeChapter(status: String = "draft_ready") throws -> Chapter {
    let object: [String: Any] = [
        "id": "chapter-1",
        "book_id": "book-1",
        "index": 1,
        "title": "第一章",
        "user_prompt": "林夕进入废城",
        "target_word_count": 3000,
        "author_note": "冷静克制",
        "draft_text": "正文",
        "summary": "",
        "headline": "",
        "status": status,
        "source": "agent",
        "updated_at": "2026-07-28T12:00:00.000000",
        "character_links": [["character_id": "character-1"]],
        "exempted_character_names": [],
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    return try JSONDecoder().decode(Chapter.self, from: data)
}

private func makeChapterSummary(
    id: String,
    index: Int,
    title: String,
    status: String
) throws -> ChapterSummary {
    let object: [String: Any] = [
        "id": id,
        "book_id": "book-1",
        "index": index,
        "title": title,
        "status": status,
        "source": "agent",
        "updated_at": "2026-08-14T12:00:00.000000",
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    return try JSONDecoder().decode(ChapterSummary.self, from: data)
}

private func testProtocolErrorReasonsRemainVisible() throws {
    let checker = WriteJobStatus(chapterId: "chapter-1", kind: "check", phase: "failed", errorCode: "checker_invalid_response", errorMessage: "name_use 引用了候选外的来源")
    let message = LinoErrorPresenter.present(jobFailure: checker).message
    try expect(message.contains("尚未得到可用结论") && !message.contains("name_use"), "Checker protocol details must be mapped to safe recovery copy")
}

private func testLegacyChapterDropsRetiredMemory() throws {
    let object: [String: Any] = [
        "id": "chapter-legacy",
        "book_id": "book-1",
        "index": 1,
        "title": "旧章",
        "user_prompt": "",
        "draft_text": "正文",
        "summary": "旧版梗概原文",
        "headline": "",
        "status": "finalized",
        "source": "agent",
        "updated_at": "2026-07-28T12:00:00.000000",
        "character_links": [],
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    let chapter = try JSONDecoder().decode(Chapter.self, from: data)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chapter)) as? [String: Any]
    try expect(chapter.draftText == "正文" && chapter.status == "finalized", "old cached prose must remain readable")
    try expect(encoded?["summary"] == nil && encoded?["headline"] == nil, "retired memory must not travel into the new chapter cache")
}

private func testConnectionDefaultMigrationPreservesCustomEndpoint() throws {
    let missing = ConnectionEndpoint.migratedBaseURL(saved: nil)
    try expect(missing.value == "https://ictw.linotsai.top" && missing.shouldPersist, "missing endpoint must migrate to Ningbo default")

    let legacy = ConnectionEndpoint.migratedBaseURL(saved: "https://linoi.neluvee.top")
    try expect(legacy.value == "https://ictw.linotsai.top" && legacy.shouldPersist, "only exact legacy default must migrate")

    let custom = ConnectionEndpoint.migratedBaseURL(saved: "https://writer.example.test/custom")
    try expect(custom.value == "https://writer.example.test/custom" && !custom.shouldPersist, "custom endpoint must remain untouched")

    let nearLegacy = ConnectionEndpoint.migratedBaseURL(saved: "https://linoi.neluvee.top/")
    try expect(nearLegacy.value == "https://linoi.neluvee.top/" && !nearLegacy.shouldPersist, "non-exact saved address must remain user-owned")
}

private func testAPIEndpointBearerAndStructuredConfigurationError() throws {
    let api = APIClient(baseURL: "https://ictw.linotsai.top/", token: "test-token")
    try expect(api.apiRoot == "https://ictw.linotsai.top/api/v1", "API root must normalize one trailing slash")
    let request = try api.preparedRequest("/chapters/chapter-1/job")
    try expect(request.url?.absoluteString == "https://ictw.linotsai.top/api/v1/chapters/chapter-1/job", "API path must use current endpoint")
    try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token", "Bearer header must be retained")

    let body = try JSONSerialization.data(withJSONObject: [
        "detail": [
            "code": "checker_preflight_failed",
            "message": "接受前的程序校验未通过：正文3字，少于4000",
            "details": ["agent_role": "writer"],
            "violations": [["code": "word_count", "message": "正文3字，少于4000", "current_chars": 3]],
        ],
    ])
    let structured = APIClient.structuredError(from: body)
    try expect(structured?.code == "checker_preflight_failed", "preflight code must decode as structured API error")
    try expect(structured?.violations.first?.currentChars == 3, "preflight violations must keep the safe current-character count")
    if let structured {
        let presented = LinoErrorPresenter.present(error: APIError.validation(
            statusCode: 409, code: structured.code, message: structured.message,
            names: structured.names, violations: structured.violations
        ))
        try expect(presented.message.contains("正文3字，少于4000"), "preflight presentation must name the failing safe rule")
        try expect(!presented.message.contains("HTTP"), "preflight presentation must not discard structured detail into a generic HTTP failure")
    } else {
        throw TestFailure.assertion("structured preflight response must decode")
    }

    let conditional = try api.preparedRequest("/chapters/chapter-1", method: "PATCH", ifMatch: 7)
    try expect(conditional.value(forHTTPHeaderField: "If-Match") == "\"7\"", "v2.1 writes must send a quoted content revision")
    let legacy = try api.preparedRequest("/chapters/chapter-1", method: "PATCH", ifMatch: 0)
    try expect(legacy.value(forHTTPHeaderField: "If-Match") == nil, "pre-v2.1 responses must remain additive-compatible")
    let personaCreate = try api.preparedRequest(
        "/books/book-1/agent-personas/writer", method: "PUT", ifMatch: 0, allowZeroRevision: true
    )
    try expect(personaCreate.value(forHTTPHeaderField: "If-Match") == "\"0\"", "book persona creation must conditionally claim an absent override")
    let bindingCreate = try api.preparedRequest(
        "/books/book-1/agent-model-bindings/writer", method: "PUT", ifMatch: 0, allowZeroRevision: true
    )
    try expect(bindingCreate.value(forHTTPHeaderField: "If-Match") == "\"0\"", "book model override creation must conditionally claim an absent row")
}

private func testRevisionAndSearchContractsDecode() throws {
    var chapter = try makeChapter()
    chapter.contentRevision = 7
    let local = LocalChapterDraft(chapter: chapter, dirty: true)
    try expect(local.shouldRestore(over: chapter), "a local draft may restore only onto its exact revision baseline")
    var newerServer = chapter
    newerServer.contentRevision = 8
    try expect(!local.shouldRestore(over: newerServer), "a server revision change must never be ordered by device time")

    let data = try JSONSerialization.data(withJSONObject: [
        "query": "废城",
        "total": 1,
        "items": [[
            "id": "chapter-1:body", "result_type": "chapter", "book_id": "book-1",
            "chapter_id": "chapter-1", "title": "第一章", "snippet": "进入废城",
        ]],
    ])
    let response = try JSONDecoder().decode(SearchResponse.self, from: data)
    try expect(response.query == "废城" && response.items.first?.type == "chapter", "search must decode server result_type and bounded snippet")
}

private func testLegacyCharactersDefaultMissingRevisions() throws {
    let data = try JSONSerialization.data(withJSONObject: [
        "id": "character-1", "book_id": "book-1", "name": "蒋语笛",
        "role": "主角", "fixed_profile": "冷静", "dynamic_fields": [:],
        "events": [[
            "id": "event-1", "book_id": "book-1", "character_id": "character-1",
            "chapter_id": "chapter-1", "event_type": "relationship",
            "event_text": "与朋友重逢", "chapter_index": 1,
        ]],
    ])
    let character = try JSONDecoder().decode(Character.self, from: data)
    try expect(character.contentRevision == 0, "pre-v2.1 characters must decode without content_revision")
    _ = try JSONEncoder().encode(character)

    let profileData = try JSONSerialization.data(withJSONObject: [
        "id": "profile-1", "name": "默认模型", "provider": "openai_compatible",
        "base_url": "https://example.test/v1", "model_name": "writer-model",
    ])
    let profile = try JSONDecoder().decode(LLMProfile.self, from: profileData)
    try expect(profile.contentRevision == 0, "pre-v2.1 model profiles must decode without content_revision")
}

private func testAuthorFacingCompatibilityErrorsAndShelfDates() throws {
    let oldBackend = LinoErrorPresenter.present(error: APIError.http(404, "Not Found"))
    try expect(oldBackend.message.contains("升级后端"), "a missing new endpoint must explain the rolling-upgrade action")
    try expect(!oldBackend.message.contains("Not Found"), "raw English 404 copy must not reach the author")

    do {
        _ = try JSONDecoder().decode(SearchResult.self, from: Data("{}".utf8))
        throw TestFailure.assertion("invalid server JSON should fail decoding")
    } catch let failure as TestFailure {
        throw failure
    } catch {
        let presented = LinoErrorPresenter.present(error: error)
        try expect(presented.message.contains("数据") && presented.message.contains("后端"), "decoding failures must become actionable Chinese copy")
        try expect(!presented.message.contains("couldn’t be read"), "Foundation decoding text must not reach the author")
    }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let current = calendar.date(from: DateComponents(year: 2026, month: 8, day: 30, hour: 12))!
    try expect(
        BookUpdatedAtPresentation.label("2026-08-30T11:23:41.662723", currentDate: current, calendar: calendar) == "今天更新",
        "today's timezone-less backend timestamp must read as today"
    )
    try expect(
        BookUpdatedAtPresentation.label("2026-08-21T11:23:41", currentDate: current, calendar: calendar) == "8月21日更新",
        "same-year shelf dates must stay compact"
    )
    try expect(
        BookUpdatedAtPresentation.label("legacy", currentDate: current, calendar: calendar) == "最近更新",
        "malformed legacy timestamps must never leak raw wire text"
    )
}

private func testPendingMutationReplaysOriginalJSONShape() throws {
    let original = try JSONSerialization.data(withJSONObject: [
        "title": "离线标题",
        "world_setting": "雨夜",
    ])
    let replayed = try JSONEncoder.lino.encode(RawJSONPayload(data: original))
    let object = try JSONSerialization.jsonObject(with: replayed) as? [String: Any]
    try expect(object?["title"] as? String == "离线标题", "pending replay must keep the original top-level fields")
    try expect(object?["value"] == nil, "pending replay must not wrap the payload in a synthetic value field")
}

private func testPendingMutationShowsSafeResourceLocation() throws {
    let payload = try JSONSerialization.data(withJSONObject: ["title": "雨夜来信"])
    let baseline = try JSONSerialization.data(withJSONObject: [
        "book_id": "book-1", "index": 4, "title": "旧标题",
    ])
    let chapter = PendingMutation(
        id: UUID(), resourceKind: .chapter, resourceID: "chapter-1",
        path: "/chapters/chapter-1", method: "PATCH",
        readPath: "/chapters/chapter-1", readStrategy: .direct,
        baseRevision: 7, payload: payload, baseSnapshot: baseline, createdAt: Date()
    )
    try expect(
        chapter.resourceLabel(bookTitle: "故障验收") == "《故障验收》章节：第 4 章《雨夜来信》",
        "a failed queued chapter write must identify its book and chapter without exposing prose"
    )

    let book = PendingMutation(
        id: UUID(), resourceKind: .book, resourceID: "book-2",
        path: "/books/book-2", method: "PATCH",
        readPath: "/books/book-2", readStrategy: .direct,
        baseRevision: 4,
        payload: try JSONSerialization.data(withJSONObject: ["title": "第二本书"]),
        baseSnapshot: Data("{}".utf8), createdAt: Date()
    )
    try expect(book.resourceLabel == "书籍：第二本书", "a failed queued book write must identify the affected title")
}

private func testLocalDraftRoundTripPreservesAuthorInputs() throws {
    var chapter = try makeChapter()
    chapter.title = "雨夜"
    chapter.userPrompt = "只让关系前进一步"
    chapter.authorNote = "避免直白解释"
    chapter.draftText = "离线正文"
    chapter.characterLinks = [ChapterLink(characterId: "character-2")]
    chapter.contentRevision = 9

    let original = LocalChapterDraft(chapter: chapter, dirty: true)
    let data = try JSONEncoder().encode(original)
    let restored = try JSONDecoder().decode(LocalChapterDraft.self, from: data)
    let applied = restored.apply(to: try makeChapter())

    try expect(restored.version == LocalChapterDraft.currentVersion, "new local drafts must write their schema version")
    try expect(applied.title == chapter.title && applied.userPrompt == chapter.userPrompt, "local draft must restore author title and intent")
    try expect(applied.authorNote == chapter.authorNote && applied.draftText == chapter.draftText, "local draft must restore author note and prose")
    try expect(applied.characterLinks == chapter.characterLinks, "local draft must restore character selection")
}

private func testOfflineSnapshotCacheKeepsResourcesSeparate() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ictw-sync-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let bookData = try JSONSerialization.data(withJSONObject: [
        "id": "book-1", "title": "离线书", "world_setting": "", "chapter_count": 1,
        "character_count": 0, "archive_pending_count": 0, "archive_attention_count": 0,
        "updated_at": "2026-08-30T00:00:00", "content_revision": 4,
    ])
    let book = try JSONDecoder().decode(Book.self, from: bookData)
    var chapter = try makeChapter()
    chapter.contentRevision = 4
    let cache = ClientSnapshotCache(root: root)
    cache.saveBooks([book])
    cache.saveChapter(chapter)
    cache.saveChapters([try makeChapterSummary(id: chapter.id, index: 1, title: chapter.title, status: chapter.status)], bookID: book.id)
    try expect(cache.books().first?.contentRevision == 4, "bookshelf snapshot must survive a cold launch")
    try expect(cache.chapter(id: chapter.id)?.contentRevision == 4, "reading snapshot must persist independently of its directory row")
    try expect(cache.chapters(bookID: book.id).count == 1, "chapter directory must persist independently of prose")
}

private func testSyncCacheReportsWriteFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ictw-sync-cache-blocked-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("not a directory".utf8).write(to: root)
    let cache = ClientSnapshotCache(root: root)
    try expect(!cache.saveMutations([]), "pending mutation persistence must report a blocked cache path")
    try expect(!cache.saveConflicts([]), "conflict persistence must report a blocked cache path")
}

private func testRetiredCacheProjectionMigration() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("ictw-retired-projections-\(UUID().uuidString)")
    let syncRoot = root.appendingPathComponent("sync")
    let chapters = syncRoot.appendingPathComponent("chapters")
    let people = syncRoot.appendingPathComponent("characters")
    let drafts = root.appendingPathComponent("drafts")
    let chapterFile = chapters.appendingPathComponent("chapter-1.json")
    let wrongName = chapters.appendingPathComponent("different-id.json")
    let badChapter = chapters.appendingPathComponent("broken.json")
    let linkedChapter = chapters.appendingPathComponent("linked.json")
    let unrelated = root.appendingPathComponent("unrelated.json")
    let peopleFile = people.appendingPathComponent("book-1.json")
    let checkedFile = drafts.appendingPathComponent("chapter-1.checked-v1.json")
    let badChecked = drafts.appendingPathComponent("bad.checked-v1.json")
    let authorDraft = drafts.appendingPathComponent("chapter-1.json")
    let retryMarker = root.appendingPathComponent("retry-marker")
    defer {
        let leafFiles = [chapterFile, wrongName, badChapter, linkedChapter, unrelated, peopleFile, checkedFile, badChecked, authorDraft,
                         syncRoot.appendingPathComponent(".v31-snapshot-projections-cleaned"),
                         drafts.appendingPathComponent(".v31-checked-projections-cleaned"), retryMarker]
        for file in leafFiles { try? files.removeItem(at: file) }
        for directory in [chapters, people, syncRoot, drafts, root] {
            if (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true { try? files.removeItem(at: directory) }
        }
    }
    for directory in [chapters, people, drafts] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }

    var chapter = try makeChapter()
    chapter.contentRevision = 17
    var chapterJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chapter)) as! [String: Any]
    chapterJSON["archive"] = ["summary": "retired"]
    chapterJSON["summary"] = "old generated summary"
    chapterJSON["future"] = ["archive": "unrecognized extension"]
    let oldChapter = try JSONSerialization.data(withJSONObject: chapterJSON)
    try oldChapter.write(to: chapterFile)
    try oldChapter.write(to: wrongName)
    try Data("broken".utf8).write(to: badChapter)
    chapterJSON["id"] = "linked"
    let linkedData = try JSONSerialization.data(withJSONObject: chapterJSON)
    try linkedData.write(to: unrelated)
    try files.createSymbolicLink(at: linkedChapter, withDestinationURL: unrelated)
    try JSONSerialization.data(withJSONObject: [[
        "id": "person-1", "book_id": "book-1", "name": "角色", "fixed_profile": "作者原文",
        "content_revision": 9, "events": [["legacy": true]], "dynamic_fields": ["old": "state"], "future": true,
    ]]).write(to: peopleFile)

    let snapshot = CheckedDraftSnapshot(chapter: chapter, checkerResult: CheckerResult(verdict: "suspect"))
    var snapshotJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
    snapshotJSON["checkerResult"] = ["verdict": "suspect", "future": "checker extension", "issues": [
        ["source_kind": "history", "source_id": "retired", "source_evidence": "old quotation", "draft_evidence": "current line", "reason": "check reason"],
        ["source_kind": "prior_state", "source_evidence": "old state"],
        ["source_kind": "world", "source_evidence": "author world", "future": "issue extension"],
    ]]
    try JSONSerialization.data(withJSONObject: snapshotJSON).write(to: checkedFile)
    try Data("broken checker".utf8).write(to: badChecked)
    let dirty = try JSONEncoder().encode(LocalChapterDraft(chapter: chapter, dirty: true))
    try dirty.write(to: authorDraft)

    let cache = ClientSnapshotCache(root: syncRoot)
    let draftCache = ChapterDraftCache(directory: drafts)
    let currentChapter = try JSONSerialization.jsonObject(with: Data(contentsOf: chapterFile)) as! [String: Any]
    let currentPeople = try JSONSerialization.jsonObject(with: Data(contentsOf: peopleFile)) as! [[String: Any]]
    let checkerFile = try JSONSerialization.jsonObject(with: Data(contentsOf: checkedFile)) as! [String: Any]
    let checker = checkerFile["checkerResult"] as! [String: Any]
    let issues = checker["issues"] as! [[String: Any]]
    try expect(cache.chapter(id: chapter.id) == chapter && currentChapter["archive"] == nil && currentChapter["summary"] == nil,
               "migration must preserve the chapter and remove generated projections")
    try expect((currentChapter["future"] as? [String: String])?["archive"] == "unrecognized extension",
               "retired keys must only be removed at their known schema location")
    try expect(cache.characters(bookID: "book-1").first?.fixedProfile == "作者原文" && currentPeople[0]["content_revision"] as? Int == 9
               && currentPeople[0]["events"] == nil && currentPeople[0]["dynamic_fields"] == nil && currentPeople[0]["future"] as? Bool == true,
               "migration must retain fixed profiles, revisions and unknown extensions")
    try expect(issues[0]["source_evidence"] == nil && issues[1]["source_evidence"] == nil && issues[0]["draft_evidence"] as? String == "current line"
               && issues[2]["source_evidence"] as? String == "author world" && checker["future"] as? String == "checker extension",
               "migration must remove retired Checker quotations without erasing current evidence")
    try expect(draftCache.loadCheckedSnapshot(chapterId: chapter.id)?.applies(to: chapter) == true,
               "a cleaned Checker snapshot must retain its baseline and attribution")
    let untouched = try [authorDraft, wrongName, unrelated, badChecked, badChapter].map { try Data(contentsOf: $0) }
    try expect(untouched == [dirty, oldChapter, linkedData, Data("broken checker".utf8), Data("broken".utf8)],
               "migration must leave dirty drafts, unknown identities, symlink targets and malformed records untouched")

    var attempts = 0
    RetiredCacheProjectionMigration.runOnce(in: root, marker: retryMarker.lastPathComponent) {
        attempts += 1
        throw CocoaError(.fileWriteNoPermission)
    }
    try expect(!files.fileExists(atPath: retryMarker.path), "failed migrations must keep the retry pending")
    RetiredCacheProjectionMigration.runOnce(in: root, marker: retryMarker.lastPathComponent) { attempts += 1 }
    RetiredCacheProjectionMigration.runOnce(in: root, marker: retryMarker.lastPathComponent) { attempts += 1 }
    try expect(attempts == 2 && files.fileExists(atPath: retryMarker.path), "a successful retry must mark the migration complete exactly once")
}

private func testInspirationResponseAndEmptySnapshotRequestDecode() throws {
    let data = try JSONSerialization.data(withJSONObject: [
        "cards": [
            [
                "title": "潮水之前",
                "body": "让人物在道路消失前做出选择。",
                "history_basis": "上一章留下了未关闭的闸门。",
                "note": "可以保持结尾开放。",
                "history_chapter_indexes": [2, 3],
            ],
            [
                "title": "空房间",
                "body": "从一个本应有人却空着的房间开始。",
                "history_basis": NSNull(),
                "note": NSNull(),
                "history_chapter_indexes": [],
            ],
            [
                "title": "错误答案",
                "body": "先让最合理的答案被相信，再展示它的代价。",
                "history_basis": NSNull(),
                "note": NSNull(),
                "history_chapter_indexes": [],
            ],
        ],
    ])
    let response = try JSONDecoder().decode(InspirationResponse.self, from: data)
    try expect(response.cards.count == 3, "inspiration response must decode all cards")
    try expect(response.cards[0].historyChapterIndexes == [2, 3], "history chapter indexes must remain visible")
    try expect(response.cards[1].historyBasis == nil, "optional history basis must decode")

    let api = APIClient(baseURL: "https://ictw.linotsai.top", token: "test-token")
    let request = try api.preparedRequest(
        "/chapters/chapter-1/inspirations",
        method: "POST",
        body: InspirationRequestPayload(
            title: "",
            bible: "",
            selectedCharacterIds: [],
            pacingBoundary: "只推进到开始熟络，不确认关系。"
        )
    )
    let payload = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    try expect(payload?["title"] as? String == "", "empty title must remain a valid inspiration snapshot")
    try expect(payload?["bible"] as? String == "", "empty Bible must remain a valid inspiration snapshot")
    try expect((payload?["selected_character_ids"] as? [String]) == [], "empty character selection must remain valid")
    try expect(payload?["pacing_boundary"] as? String == "只推进到开始熟络，不确认关系。", "pacing boundary must use its wire key")
}

private func testInspirationSnapshotStalenessAppendAndUndo() throws {
    let chapter = try makeChapter()
    let snapshot = InspirationSnapshot(chapter)
    try expect(!InspirationDraftPolicy.isStale(snapshot: snapshot, current: chapter), "unchanged inspiration snapshot must stay current")

    var edited = chapter
    edited.userPrompt = "新的 Bible"
    try expect(InspirationDraftPolicy.isStale(snapshot: snapshot, current: edited), "Bible edits during generation must mark results stale")
    edited = chapter
    edited.characterLinks = [ChapterLink(characterId: "character-2")]
    try expect(InspirationDraftPolicy.isStale(snapshot: snapshot, current: edited), "character changes during generation must mark results stale")
    let boundedSnapshot = InspirationSnapshot(chapter, pacingBoundary: "只推进到熟络")
    try expect(
        !InspirationDraftPolicy.isStale(snapshot: boundedSnapshot, current: chapter, pacingBoundary: "  只推进到熟络  "),
        "boundary whitespace must normalize before staleness comparison"
    )
    try expect(
        InspirationDraftPolicy.isStale(snapshot: boundedSnapshot, current: chapter, pacingBoundary: "推进到确认关系"),
        "changed pacing boundary must mark results stale"
    )
    let longBoundary = String(repeating: "界", count: 510)
    try expect(
        InspirationDraftPolicy.normalizedPacingBoundary(longBoundary).count == 500,
        "pacing boundary must stay within the backend request limit"
    )

    let emptyInsertion = InspirationDraftPolicy.appending(body: "新的灵感", to: "  \n")
    try expect(emptyInsertion == "新的灵感", "an empty Bible must receive only the idea body")
    let appended = InspirationDraftPolicy.appending(body: "新的灵感", to: "已有内容")
    try expect(appended == "已有内容\n\n新的灵感", "a non-empty Bible must append without overwriting")
    let undo = InspirationUndo(chapterID: chapter.id, before: "已有内容", after: appended)
    try expect(undo.canApply(chapterID: chapter.id, currentBible: appended), "unchanged insertion must offer one undo")
    try expect(!undo.canApply(chapterID: chapter.id, currentBible: appended + "手改"), "manual edits must invalidate inspiration undo")
}

private func testInspirationErrorsUseAuthorFacingCopy() throws {
    let configuration = InspirationErrorCopy.message(
        for: APIError.validation(
            statusCode: 409,
            code: "llm_profile_not_configured",
            message: "该 Agent 尚未完成可用模型配置",
            names: [],
            violations: []
        )
    )
    try expect(configuration.contains("角色设置"), "configuration copy must tell the author where to act")
    try expect(!configuration.contains("llm_profile"), "configuration copy must hide internal error codes")

    let oldBackend = InspirationErrorCopy.message(for: APIError.http(404, "Not Found"))
    try expect(oldBackend.contains("更新后端"), "old backend copy must explain the required action")
    try expect(!oldBackend.contains("Not Found"), "old backend copy must not expose raw transport wording")
}

private func makeStatus(
    phase: String,
    outcomeCurrent: Bool?,
    kind: String? = nil
) -> WriteJobStatus {
    WriteJobStatus(
        chapterId: "chapter-1",
        jobId: "job-1",
        outcomeCurrent: outcomeCurrent,
        kind: kind ?? "write",
        phase: phase,
        attempt: nil,
        errorCode: phase == "failed" ? "revision_failed" : nil,
        errorMessage: nil,
        errorContext: nil,
        violations: nil,
        chapter: nil
    )
}

private func testCurrentServerFailureIsApplied() throws {
    let chapter = try makeChapter()
    let decision = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: true),
        chapter: chapter,
        hasLocalInputDivergence: false
    )
    try expect(decision == .currentTerminal, "current cross-device failure must be applied")
}

private func testDoneJobRequiresCurrentnessBeforeItCanRepaintTheDesk() throws {
    let draft = try makeChapter()
    try expect(
        ChapterJobReconciler.decide(
            status: makeStatus(phase: "done", outcomeCurrent: true),
            chapter: draft,
            hasLocalInputDivergence: false
        ) == .currentTerminal,
        "a current terminal completion may update the current draft"
    )
    try expect(
        ChapterJobReconciler.decide(
            status: makeStatus(phase: "done", outcomeCurrent: false),
            chapter: draft,
            hasLocalInputDivergence: false
        ) == .obsoleteTerminal,
        "a stale terminal completion must not repaint a newer cross-device draft"
    )
    try expect(
        ChapterJobReconciler.decide(
            status: makeStatus(phase: "done", outcomeCurrent: nil),
            chapter: draft,
            hasLocalInputDivergence: false
        ) == .unverifiedTerminal,
        "a legacy terminal completion without currentness proof must remain unverified"
    )

    let accepted = try makeChapter(status: "finalized")
    try expect(
        ChapterJobReconciler.decide(
            status: makeStatus(phase: "done", outcomeCurrent: true, kind: "write"),
            chapter: accepted,
            hasLocalInputDivergence: false
        ) == .obsoleteTerminal,
        "a Writer completion must never reopen finalized prose"
    )
    try expect(
        ChapterJobReconciler.decide(
            status: makeStatus(phase: "done", outcomeCurrent: true, kind: "check"),
            chapter: accepted,
            hasLocalInputDivergence: false
        ) == .currentTerminal,
        "a current visible Checker completion may update finalized evidence"
    )
}

private func testInterruptedJobUsesRecordedPhase() throws {
    var validating = makeStatus(phase: "failed", outcomeCurrent: true)
    validating.errorCode = "interrupted"
    validating.errorContext = JobErrorContext(
        agentRole: "writer", modelName: "writer-model", upstreamReason: nil,
        finishReason: nil, blockReason: nil, httpStatus: nil,
        interruptedPhase: "validating"
    )
    try expect(
        ChapterJobFailureStage.resolve(validating) == .deterministicValidation,
        "an interrupted validation must not be presented as Writer generation"
    )

    var unknown = validating
    unknown.errorContext?.interruptedPhase = "future_phase"
    try expect(
        ChapterJobFailureStage.resolve(unknown) == nil,
        "an unknown interrupted phase must remain unknown instead of guessing Writer"
    )

    var legacy = validating
    legacy.errorContext?.interruptedPhase = nil
    try expect(
        ChapterJobFailureStage.resolve(legacy) == nil,
        "a legacy interruption without phase must remain unknown"
    )

    var visibleChecker = makeStatus(phase: "failed", outcomeCurrent: true, kind: "check")
    visibleChecker.errorCode = "interrupted"
    visibleChecker.errorContext = JobErrorContext(
        agentRole: "checker", modelName: "checker-model", upstreamReason: nil,
        finishReason: nil, blockReason: nil, httpStatus: nil,
        interruptedPhase: "checking"
    )
    visibleChecker.checkerTarget = "visible_draft"
    try expect(LinoErrorPresenter.present(jobFailure: visibleChecker).message.contains("请重新复查"), "a visible Checker interruption must guide the author back to recheck")

    var hiddenChecker = visibleChecker
    hiddenChecker.checkerTarget = "generated_candidate"
    try expect(LinoErrorPresenter.present(jobFailure: hiddenChecker).message.contains("刷新当前任务状态"), "a historical hidden check must use read-only recovery")
}

private func testBuild72SafeCheckerReasonAndLocation() throws {
    let data = Data("""
        {"chapter_id":"synthetic-chapter","job_id":"synthetic-attempt-72", "outcome_current":true,
         "kind":"check","phase":"failed","error_code":"checker_invalid_response",
         "error_message":"检查器结果无效，尚未形成结论", "checker_target":"visible_draft",
         "error_context":{"agent_role":"checker","reason_code":"draft_evidence_not_found",
           "failure_stage":"checking","manuscript_state":"visible_draft"}}
        """.utf8)
    let status = try JSONDecoder.lino.decode(WriteJobStatus.self, from: data)
    let explanation = LinoErrorPresenter.present(jobFailure: status).message
    try expect(explanation.contains("引用的文字与正文原文不一致"), "known Checker evidence error must be specific")
    try expect(explanation.contains("这不代表文章违规"), "protocol failure must not become a story verdict")
    try expect(explanation.contains("当前正文已保留"), "the current manuscript state must be explicit")
    try expect(explanation.contains("请重新复查"), "recovery must recheck the current draft")
    try expect(explanation.contains("服务端记录编号：synthetic-attempt-72"), "job identifier must survive presentation")
    try expect(ChapterJobFailureStage.resolve(status) == .bibleChecking, "reported stage must drive the task UI")

    var noPermission = status
    noPermission.outcomeCurrent = false
    try expect(LinoErrorPresenter.present(jobFailure: noPermission).message.contains("刷新当前任务状态"),
        "a stale review must first reconcile current task state")
    var old = status
    old.errorContext = nil
    old.jobId = nil
    let oldExplanation = LinoErrorPresenter.present(jobFailure: old).message
    try expect(oldExplanation.contains("未取得服务端记录编号") && !oldExplanation.contains("引文与原文不一致"),
        "legacy failures must not invent a precise reason or identifier")

    for (reason, expected) in [("source_evidence_not_found", "历史资料引文不一致"),
                                ("invalid_verdict_issues", "前后矛盾"),
                                ("invalid_protocol", "旧记录没有保存具体失败规则")] {
        var variant = status
        variant.errorContext?.reasonCode = reason
        try expect(LinoErrorPresenter.present(jobFailure: variant).message.contains(expected),
            "reason \(reason) must remain distinguishable")
    }
    var persisting = status
    persisting.errorContext?.failureStage = "persisting"
    persisting.errorContext?.manuscriptState = "unknown"
    let savingExplanation = LinoErrorPresenter.present(jobFailure: persisting).message
    try expect(savingExplanation.hasPrefix("保存结果"),
        "a persistence failure must name result saving, not blame the Checker model")
    try expect(ChapterJobFailureStage.resolve(persisting) == nil,
        "persistence must not masquerade as a model phase")
    let savingBanner = V2DeskPresentation.make(makeV2DeskSource(
        chapter: try makeChapter(),
        writingPhase: .failed(code: persisting.errorCode, message: savingExplanation, stage: nil)
    ))
    try expect(savingBanner.taskBanner?.text == "保存结果未完成，结果尚待确认"
        && savingBanner.taskBanner?.action == .refreshTaskStatus,
        "a saving failure offers read-only verification and its real stage")
}

private func testOldOrFinalizedServerFailureIsDiscarded() throws {
    let draft = try makeChapter()
    let stale = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: false),
        chapter: draft,
        hasLocalInputDivergence: false
    )
    try expect(stale == .obsoleteTerminal, "server-marked stale failure must be discarded")

    let finalized = try makeChapter(status: "finalized")
    let finalizedWriteFailure = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: true),
        chapter: finalized,
        hasLocalInputDivergence: false
    )
    try expect(finalizedWriteFailure == .obsoleteTerminal, "old write failure must never override finalized prose")

    let finalizedExtractFailure = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: true, kind: "extract"),
        chapter: finalized,
        hasLocalInputDivergence: false
    )
    try expect(finalizedExtractFailure == .none, "historical extract jobs must be ignored by current chapter recovery")
}

private func testOldServerFailureRemainsLocalOnly() throws {
    let chapter = try makeChapter()
    let decision = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: nil),
        chapter: chapter,
        hasLocalInputDivergence: false
    )
    try expect(decision == .unverifiedTerminal, "old server failure must not be replayed as current")
}

private func testNewerLocalInputsDiscardServerTerminal() throws {
    let chapter = try makeChapter()
    let failure = ChapterJobReconciler.decide(
        status: makeStatus(phase: "failed", outcomeCurrent: true),
        chapter: chapter,
        hasLocalInputDivergence: true
    )
    try expect(failure == .obsoleteTerminal, "server failure must not bind to newer local inputs")

    let done = ChapterJobReconciler.decide(
        status: makeStatus(phase: "done", outcomeCurrent: true),
        chapter: chapter,
        hasLocalInputDivergence: true
    )
    try expect(done == .obsoleteTerminal, "server completion must not replace newer local inputs")
}

private func testCachedFailureRestoresSafeDetails() throws {
    let suite = "ictw.client-state-tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw TestFailure.assertion("unable to create isolated UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suite) }

    let chapter = try makeChapter()
    let phase = ChapterWritingPhase.failed(
        code: "checker_failed",
        message: "Bible 检查未完成",
        stage: .bibleChecking
    )
    ChapterTaskOutcomeStore.save(
        phase: phase,
        chapter: chapter,
        validationReason: "正文没有正常结束",
        jobID: "job-1",
        defaults: defaults
    )

    guard let restored = ChapterTaskOutcomeStore.load(chapter: chapter, defaults: defaults) else {
        throw TestFailure.assertion("cached failure was not restored")
    }
    try expect(restored.phase == phase, "failure phase must survive restart")
    try expect(restored.validationReason == "正文没有正常结束", "validation detail must survive restart")
    try expect(restored.jobID == "job-1", "job identity must survive restart")
}

private func testCachedFailureInvalidatesOnAnyInputChangeOrFinalization() throws {
    let suite = "ictw.client-state-tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw TestFailure.assertion("unable to create isolated UserDefaults")
    }
    defer { defaults.removePersistentDomain(forName: suite) }

    let chapter = try makeChapter()
    ChapterTaskOutcomeStore.save(
        phase: .failed(code: "write_failed", message: "失败", stage: .drafting),
        chapter: chapter,
        defaults: defaults
    )

    var changedBible = chapter
    changedBible.userPrompt = "已经调整的剧情"
    try expect(
        ChapterTaskOutcomeStore.load(chapter: changedBible, defaults: defaults) == nil,
        "body-only matching must not survive Bible changes"
    )
    try expect(
        ChapterTaskOutcomeStore.load(chapter: chapter, defaults: defaults) == nil,
        "an invalidated outcome must not resurrect when inputs change back"
    )

    ChapterTaskOutcomeStore.save(
        phase: .failed(code: "writer_failed", message: "失败", stage: .drafting),
        chapter: chapter,
        defaults: defaults
    )
    var changedNote = chapter
    changedNote.authorNote = "下一稿的备注"
    try expect(ChapterTaskOutcomeStore.load(chapter: changedNote, defaults: defaults) == nil,
               "a changed author note must invalidate a previous job outcome")

    ChapterTaskOutcomeStore.save(
        phase: .failed(code: "writer_failed", message: "失败", stage: .drafting),
        chapter: chapter,
        defaults: defaults
    )
    var finalized = chapter
    finalized.status = "finalized"
    try expect(ChapterTaskOutcomeStore.load(chapter: finalized, defaults: defaults) == nil,
               "a finalized chapter must discard a prior Writer failure")
}

private func testRejectedCandidateKeepsSpecificCheckerReasonsSeparate() throws {
    let object: [String: Any] = [
        "chapter_id": "chapter-1", "kind": "write", "phase": "failed",
        "error_code": "checker_rejected",
        "error_message": "Checker 未通过；请修改",
        "checker_result": [
            "verdict": "violation",
            "issues": [
                ["kind": "new_plot", "draft_evidence": "候选证据", "bible_evidence": "Bible 证据", "reason": "新增了 Bible 未授权剧情"],
                ["kind": "duplicate", "draft_evidence": "另一证据", "bible_evidence": "Bible 证据", "reason": "新增了 Bible 未授权剧情"],
            ],
        ],
        "visible_checker_result": ["verdict": "passed", "issues": []],
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    let status = try JSONDecoder().decode(WriteJobStatus.self, from: data)
    try expect(
        status.specificFailureReason == "Checker 未通过：新增了 Bible 未授权剧情",
        "Checker issue reasons must override the generic rejection copy without duplication"
    )
    let presented = LinoErrorPresenter.present(jobFailure: status)
    let failed = V2DeskPresentation.make(makeV2DeskSource(
        chapter: try makeChapter(),
        writingPhase: .failed(code: status.errorCode, message: presented.message, stage: .bibleChecking)
    ))
    try expect(failed.taskBanner?.text.hasPrefix("审稿未完成") == true, "a historical hidden check must retain its actual failing stage")
    try expect(failed.taskBanner?.detail == presented.message, "the persistent chapter banner must preserve complete reasons")
    try expect(presented.message.contains("新增了 Bible 未授权剧情"), "notification must retain the specific safe reason")
    try expect(!presented.message.contains("候选证据") && !presented.message.contains("Bible 证据"), "rejected manuscript evidence must never appear in a notification")
    try expect(
        status.visibleCheckerResult?.isPassed == true,
        "old visible draft Checker result must remain independently identifiable"
    )
}

private func testDraftReadyDoesNotPretendCheckerPassed() throws {
    let pending = ChapterEditorPresentationState.make(
        phase: .idle,
        chapterStatus: "draft_ready",
        checkerVerdict: nil,
        validationReason: nil,
        saveState: .synced,
        connectionInterrupted: false
    )
    let pendingCheck = pending.steps.first { $0.stage == .bibleChecking }
    try expect(pendingCheck?.state == .pending, "draft_ready without a current Checker pass must stay pending")

    let passed = ChapterEditorPresentationState.make(
        phase: .idle,
        chapterStatus: "draft_ready",
        checkerVerdict: "passed",
        validationReason: nil,
        saveState: .synced,
        connectionInterrupted: false
    )
    let passedCheck = passed.steps.first { $0.stage == .bibleChecking }
    try expect(passedCheck?.state == .completed, "only an explicit current pass may complete Bible checking")

    let violation = ChapterEditorPresentationState.make(
        phase: .idle,
        chapterStatus: "draft_ready",
        checkerVerdict: "violation",
        validationReason: nil,
        saveState: .synced,
        connectionInterrupted: false
    )
    let failedCheck = violation.steps.first { $0.stage == .bibleChecking }
    try expect(failedCheck?.state == .failed, "a Checker violation must render as failed")
}

private func testLateRefreshCannotOverwriteLocalCharacterEdit() throws {
    try expect(
        ChapterRefreshReconciler.shouldReplaceLocal(
            startingRevision: 8,
            currentRevision: 8,
            hasLocalInputDivergence: false
        ),
        "an unchanged synchronized editor may accept a server refresh"
    )
    try expect(
        !ChapterRefreshReconciler.shouldReplaceLocal(
            startingRevision: 8,
            currentRevision: 9,
            hasLocalInputDivergence: true
        ),
        "a late refresh must not undo a character selection made in flight"
    )
}

private func testFailedRegenerationKeepsVisibleDraftActions() throws {
    let phase = ChapterWritingPhase.failed(code: "write_failed", message: "生成未完成", stage: .drafting)
    let snapshot = V2DeskPresentation.make(makeV2DeskSource(chapter: try makeChapter(), writingPhase: phase))
    try expect(snapshot.commands.canRewrite && !snapshot.isBodyReadOnly, "a failed replacement should leave the current draft editable")
    try expect(snapshot.primaryAction == .retryGeneration, "generation can be explicitly retried")
    try expect(snapshot.taskBanner?.text.contains("当前正文已保留") == true, "the author needs to know which prose remains available")
}

private func testLocalDraftPersistsOnlyAtTransitionBoundaries() throws {
    try expect(
        ChapterLocalDraftPersistencePolicy.needsPersistence(.unsaved),
        "an in-memory edit must be flushed at the next transition boundary"
    )
    try expect(
        !ChapterLocalDraftPersistencePolicy.needsPersistence(.synced),
        "server-synced content must not cause another local disk write"
    )
    try expect(
        !ChapterLocalDraftPersistencePolicy.needsPersistence(.localDraft),
        "duplicate lifecycle events must not rewrite an already persisted local draft"
    )
    try expect(
        ChapterLocalDraftPersistencePolicy.needsPersistence(
            .remoteSaveFailed(message: "failed", localDraftPreserved: false)
        ),
        "a failed remote save without a local snapshot must retry local persistence"
    )
}

private func testOldLibraryModelsAndBookPersonaDecode() throws {
    let bookData = try JSONSerialization.data(withJSONObject: [
        "id": "book-1", "title": "测试书", "world_setting": "海上城市", "chapter_count": 2,
        "character_count": 1, "archive_pending_count": 1, "archive_attention_count": 2,
        "updated_at": "2026-08-14T12:00:00.000000",
    ])
    let book = try JSONDecoder().decode(Book.self, from: bookData)
    try expect(book.chapterCount == 2 && book.characterCount == 1, "legacy responses still preserve book counts")

    let summaryData = try JSONSerialization.data(withJSONObject: [
        "id": "chapter-1", "book_id": "book-1", "index": 1, "title": "第一章", "status": "finalized",
        "source": "agent", "updated_at": "2026-08-14T12:00:00.000000", "archive_status": "failed",
        "archive_schema": "v2", "archive_can_retry": true, "archive_latest_attempt_status": "failed",
    ])
    let summary = try JSONDecoder().decode(ChapterSummary.self, from: summaryData)
    try expect(summary.status == "finalized" && summary.title == "第一章", "legacy responses still preserve chapter state")

    let personaData = try JSONSerialization.data(withJSONObject: [
        "agent_role": "writer", "source": "book", "book_persona": "短句", "global_persona": "全局",
        "default_persona": "默认", "effective_persona": "短句", "program_protocol": "只读",
    ])
    let persona = try JSONDecoder().decode(BookAgentPersona.self, from: personaData)
    try expect(persona.source == "book" && persona.effectivePersona == "短句", "book persona source and effective text must decode")
}

private func testCheckedSnapshotAndExportComposer() throws {
    let chapter = try makeChapter(status: "finalized")
    let result = CheckerResult(verdict: "passed", status: "passed", draftFingerprint: nil, issues: nil, errorCode: nil, wasOverridden: nil)
    let snapshot = CheckedDraftSnapshot(chapter: chapter, checkerResult: result)
    try expect(snapshot.applies(to: chapter), "unchanged checked draft must retain its local result")
    let unavailable = CheckerResult(verdict: nil, status: "unavailable", draftFingerprint: nil, issues: nil, errorCode: nil, wasOverridden: nil)
    try expect(!unavailable.hasConcreteVerdict, "unavailable Checker state must not become a historical verdict")
    try expect(!CheckedDraftSnapshot(chapter: chapter, checkerResult: unavailable).checkerResult.hasConcreteVerdict, "snapshot guard must distinguish a real verdict from availability state")
    try expect(
        CheckerSnapshotPresentationPolicy.shouldShowStaleSnapshot(
            hasConcreteSnapshot: true, checkerAppliesToVisibleDraft: true, currentCheckerResult: unavailable
        ),
        "an unavailable current response must leave a concrete old result visibly stale"
    )
    try expect(
        !CheckerSnapshotPresentationPolicy.shouldShowStaleSnapshot(
            hasConcreteSnapshot: true, checkerAppliesToVisibleDraft: true, currentCheckerResult: result
        ),
        "a current concrete verdict must hide the old snapshot"
    )
    var revised = chapter
    revised.draftText = "正文已修改。另起一句。"
    try expect(!snapshot.applies(to: revised), "draft edits must stale local checker snapshot")
    try expect(!CheckedDraftSentenceDiff.changedRanges(previous: chapter.draftText, current: revised.draftText).isEmpty, "a real local baseline must yield deterministic changed sentences")

    let bookData = try JSONSerialization.data(withJSONObject: [
        "id": "book-1", "title": "测试书", "world_setting": "海上城市", "chapter_count": 1,
        "character_count": 0, "updated_at": "2026-08-14T12:00:00.000000",
    ])
    let book = try JSONDecoder().decode(Book.self, from: bookData)
    let files = ExportComposer.compose(book: book, chapters: [chapter], characters: [], format: .markdown, includeWorld: true, includeCharacters: false, separateChapters: false)
    try expect(files.count == 1 && files[0].filename.hasSuffix(".md"), "markdown export must produce one markdown file")
    try expect(files[0].text.contains("## 世界观") && files[0].text.contains("## 第 1 章"), "export must include opted-in fixed setting and chapter prose")
    let separate = ExportComposer.compose(book: book, chapters: [chapter], characters: [], format: .plainText, includeWorld: true, includeCharacters: true, separateChapters: true)
    try expect(separate.count == 2 && separate[0].filename.contains("设定") && separate[0].text.contains("世界观"), "per-chapter export must emit one non-empty settings companion")

    try expect(
        ExportPresentationPolicy.availableScopes(currentChapterID: nil) == [.accepted, .all],
        "book-level export must not offer an unavailable current chapter scope"
    )
    try expect(
        ExportPresentationPolicy.availableScopes(currentChapterID: "chapter-1") == [.accepted, .all, .current],
        "chapter-level export must retain the current chapter scope"
    )
}

private func testFinalizedChapterEditingPolicy() throws {
    let draft = try makeChapter()
    let finalized = try makeChapter(status: "finalized")
    try expect(ChapterEditingPolicy.canEdit(draft), "draft chapters must remain editable")
    try expect(!ChapterEditingPolicy.canEdit(finalized), "finalized chapters must stay immutable until reopen changes their status")
    try expect(!ChapterEditingPolicy.canEdit(nil), "a missing chapter must never accept an edit")
}

private func testBookPersonaResponseCannotCrossBook() throws {
    try expect(
        BookPersonaResponsePolicy.accepts(responseBookID: "book-b", activeBookID: "book-b", targetBookID: "book-b"),
        "current book persona response must apply"
    )
    try expect(
        !BookPersonaResponsePolicy.accepts(responseBookID: "book-a", activeBookID: "book-b", targetBookID: "book-b"),
        "a slow old-book response must not overwrite the new book"
    )
}

private func makeV2DeskSource(
    chapter: Chapter? = nil,
    writingPhase: ChapterWritingPhase = .idle,
    checkerResult: CheckerResult? = nil,
    checkerApplies: Bool = false,
    checkerRefreshing: Bool = false,
    staleSnapshot: CheckedDraftSnapshot? = nil,
    saveState: ChapterSaveState = .synced,
    connectionInterrupted: Bool = false,
    preflightAcceptanceMessage: String? = nil,
    checkerTarget: String? = nil,
    isLastChapterInBook: Bool = false
) -> V2DeskEditorSource {
    V2DeskEditorSource(
        chapter: chapter,
        writingPhase: writingPhase,
        checkerResult: checkerResult,
        checkerAppliesToVisibleDraft: checkerApplies,
        checkerRefreshing: checkerRefreshing,
        staleCheckedSnapshot: staleSnapshot,
        saveState: saveState,
        connectionInterrupted: connectionInterrupted,
        preflightAcceptanceMessage: preflightAcceptanceMessage,
        checkerTarget: checkerTarget,
        isLastChapterInBook: isLastChapterInBook
    )
}

private func checkerResult(_ verdict: String, issues: [CheckerIssue] = []) -> CheckerResult {
    CheckerResult(
        verdict: verdict,
        status: verdict,
        draftFingerprint: nil,
        issues: issues,
        errorCode: nil,
        wasOverridden: nil
    )
}

private func testV2DeskUsesFixedFourFacesAndOnePrimaryAction() throws {
    try expect(
        V2DeskChapterFace.allCases == [.intent, .manuscript, .background, .evidence],
        "v2 chapter navigation must retain intent, manuscript, background and evidence faces"
    )

    let empty = V2DeskPresentation.make(makeV2DeskSource())
    try expect(empty.chapterState == .empty, "an empty desk must remain an empty chapter state")
    try expect(empty.primaryAction == .generate, "an empty chapter must offer generation as its only primary action")
    try expect(empty.marker == .notYetHappened, "an empty chapter must use the not-yet marker")
    try expect(empty.evidence == .none, "an empty chapter must not invent Checker evidence")

    var prose = try makeChapter()
    prose.draftText = "作者已有的一段正文。"
    let drafting = V2DeskPresentation.make(makeV2DeskSource(chapter: prose))
    try expect(drafting.chapterState == .drafting, "existing prose without a current Checker result must remain drafting")
    try expect(drafting.primaryAction == .rerunChecker, "existing prose without current evidence must require a recheck")
    try expect(!drafting.isBodyReadOnly, "unaccepted prose must remain editable")
}

private func testV2DeskGenerationCancelAndFailurePreserveVisibleProse() throws {
    var chapter = try makeChapter()
    chapter.draftText = "作者正在保留的原正文。"

    let generating = V2DeskPresentation.make(makeV2DeskSource(chapter: chapter, writingPhase: .writing))
    try expect(generating.chapterState == .generating, "write-side jobs must map to generating")
    try expect(generating.primaryAction == .cancelGeneration, "a generating chapter must expose cancellation as its only primary action")
    try expect(generating.taskBanner?.kind == .writing, "generation must be represented in the task banner")
    try expect(!generating.isBodyEditableWhileGenerating, "visible prose remains readable while manuscript mutation is paused")
    try expect(!generating.isBodyReadOnly, "generation must not make the visible prose read-only")

    let cancelled = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .cancelled(message: "已取消", stage: .drafting)
    ))
    try expect(cancelled.primaryAction == .generate, "cancelled generation must allow a new generation")
    try expect(cancelled.taskBanner?.kind == .cancelled, "cancelled generation must remain author-visible")
    try expect(cancelled.taskBanner?.text.contains("当前正文已保留") == true, "cancellation must state that visible prose was preserved")

    let failed = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .failed(code: "write_failed", message: "失败", stage: .drafting)
    ))
    try expect(failed.chapterState == .failed, "a write failure must remain a failure state")
    try expect(failed.primaryAction == .retryGeneration, "a write failure must retry rather than expose a server-side alternative draft")
    try expect(failed.taskBanner?.text.contains("当前正文已保留") == true, "write failure must state that visible prose was preserved")
}

private func testV2DeskCheckerRecoveryKeepsTheCorrectActionAndCopy() throws {
    var draft = try makeChapter()
    draft.draftText = "作者保留的正文。"

    let visibleCancelled = V2DeskPresentation.make(makeV2DeskSource(
        chapter: draft,
        writingPhase: .cancelled(message: "已取消", stage: .bibleChecking),
        checkerTarget: "visible_draft"
    ))
    try expect(visibleCancelled.primaryAction == .rerunChecker && visibleCancelled.taskBanner?.action == .rerunChecker, "a cancelled visible Checker must return to recheck rather than generating")

    var accepted = draft
    accepted.status = "finalized"
    let finalizedVisibleCancelled = V2DeskPresentation.make(makeV2DeskSource(
        chapter: accepted,
        writingPhase: .cancelled(message: "已取消", stage: .bibleChecking),
        checkerTarget: "visible_draft"
    ))
    try expect(finalizedVisibleCancelled.primaryAction == .rerunChecker && finalizedVisibleCancelled.taskBanner?.action == .rerunChecker, "a cancelled finalized-text check must stay a recheck, not start a new chapter")

    for chapter in [draft, accepted] {
        let modelConfiguration = V2DeskPresentation.make(makeV2DeskSource(
            chapter: chapter,
            writingPhase: .failed(
                code: "llm_profile_not_configured",
                message: "尚未配置检查模型",
                stage: .bibleChecking
            ),
            checkerTarget: "visible_draft"
        ))
        try expect(modelConfiguration.primaryAction == .openSettings && modelConfiguration.taskBanner?.action == .openSettings, "visible Checker configuration failure must reach settings before offering recheck")
    }
}

private func testV2DeskCheckerCurrentStaleAndUnavailableStates() throws {
    var chapter = try makeChapter()
    chapter.draftText = "雨停之后，林夕走进旧站。"
    let passed = checkerResult("passed")
    let currentPassed = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: passed,
        checkerApplies: true
    ))
    try expect(currentPassed.chapterState == .checked, "only a concrete current pass may produce checked state")
    try expect(currentPassed.primaryAction == .accept, "a current Checker pass may enable acceptance")
    guard case .current(let verdict, _) = currentPassed.evidence else {
        throw TestFailure.assertion("current Checker evidence must stay current")
    }
    try expect(verdict == .passed, "current pass must retain its verdict")

    let issue = CheckerIssue(kind: "new_plot", draftEvidence: "林夕走进旧站", bibleEvidence: "尚未进入旧站", reason: "越界")
    let suspect = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: checkerResult("suspect", issues: [issue]),
        checkerApplies: true
    ))
    try expect(suspect.primaryAction == .acceptWithWarning, "a current suspect verdict must use the confirmed warning accept path")
    try expect(suspect.primaryAction.requiresConfirmation, "warning acceptance must require confirmation")
    guard case .current(let suspectVerdict, let issues) = suspect.evidence else {
        throw TestFailure.assertion("suspect Checker evidence must remain current")
    }
    try expect(suspectVerdict == .suspect && issues.count == 1, "current issues must retain backend evidence")

    let snapshot = CheckedDraftSnapshot(chapter: chapter, checkerResult: passed)
    var bodyEdited = chapter
    bodyEdited.draftText = "雨停之后，林夕改去码头。"
    let stale = V2DeskPresentation.make(makeV2DeskSource(
        chapter: bodyEdited,
        staleSnapshot: snapshot
    ))
    try expect(stale.chapterState == .needsRecheck, "changed prose with only a historical result must require recheck")
    try expect(stale.primaryAction == .rerunChecker, "stale Checker evidence must never authorize acceptance")
    try expect(stale.marker == .unreliable, "stale Checker evidence must use the unreliable marker")
    guard case .stale(_, _, let canMarkChangedSentences) = stale.evidence else {
        throw TestFailure.assertion("historical Checker evidence must be visibly stale")
    }
    try expect(canMarkChangedSentences, "sentence marking requires and may use a real local baseline")

    var bibleEdited = chapter
    bibleEdited.userPrompt = "新的本章意图"
    let staleWithoutBodyDiff = V2DeskPresentation.make(makeV2DeskSource(
        chapter: bibleEdited,
        staleSnapshot: snapshot
    ))
    guard case .stale(_, _, let canMarkChangedSentences) = staleWithoutBodyDiff.evidence else {
        throw TestFailure.assertion("input changes must stale historical evidence even without a body diff")
    }
    try expect(!canMarkChangedSentences, "sentence marking must not be fabricated when the body has no provable diff")

    let currentUnavailableResult = CheckerResult(
        verdict: nil,
        status: "unavailable",
        draftFingerprint: nil,
        issues: nil,
        errorCode: nil,
        wasOverridden: nil
    )
    let unavailableCurrent = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: currentUnavailableResult,
        checkerApplies: true
    ))
    try expect(unavailableCurrent.primaryAction == .rerunChecker, "a completed unavailable check must offer recheck as the single primary action")
    try expect(unavailableCurrent.taskBanner?.kind == .checkerUnavailable, "a completed unavailable check must be author-visible")
    try expect(unavailableCurrent.taskBanner?.tone == .warning, "a completed unavailable check must use warning semantics")
    try expect(unavailableCurrent.taskBanner?.text == "这次没能检查", "unavailable Checker copy must state the failed check without machine detail")
    try expect(unavailableCurrent.taskBanner?.action == .rerunChecker, "unavailable Checker must offer an explicit retry before any acceptance action")
    try expect(unavailableCurrent.evidence == .unavailable, "unavailable Checker data must never become current evidence")

    let unavailableCurrentWithHistory = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: currentUnavailableResult,
        checkerApplies: true,
        staleSnapshot: snapshot
    ))
    try expect(unavailableCurrentWithHistory.primaryAction == .rerunChecker, "historical evidence must not change unavailable Checker primary action")
    try expect(unavailableCurrentWithHistory.taskBanner?.action == .rerunChecker, "historical evidence must not turn a failed check into an acceptance action")
    guard case .stale = unavailableCurrentWithHistory.evidence else {
        throw TestFailure.assertion("unavailable current Checker data must retain historical evidence only as stale")
    }

    let unavailableWithHistory = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: currentUnavailableResult,
        checkerApplies: false,
        checkerRefreshing: true,
        staleSnapshot: snapshot
    ))
    try expect(unavailableWithHistory.primaryAction == .none, "an in-flight recheck must not offer a competing primary action")
    try expect(unavailableWithHistory.taskBanner?.kind == .checking, "an unavailable/in-flight Checker must stay in the task banner")
    guard case .stale = unavailableWithHistory.evidence else {
        throw TestFailure.assertion("an unavailable Checker must preserve prior concrete evidence only as stale")
    }

    let unavailableWithoutHistory = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        checkerResult: currentUnavailableResult,
        checkerApplies: false,
        checkerRefreshing: true
    ))
    try expect(unavailableWithoutHistory.evidence == .unavailable, "unavailable Checker data without a real snapshot must not invent evidence")
}

private func testAcceptanceFailureNeverRetriesGeneration() throws {
    let chapter = try makeChapter()
    let checkerRequired = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .failed(
            code: "checker_override_required",
            message: "Bible 检查未通过、失效或不可用；请明确忽略后接受",
            stage: .acceptance
        )
    ))
    try expect(checkerRequired.primaryAction == .acceptWithWarning, "a rejected accept must request explicit author confirmation")
    try expect(checkerRequired.taskBanner?.text == "接受正文未完成", "a rejected accept must state that the operation did not finish")
    try expect(checkerRequired.taskBanner?.action == .acceptWithWarning, "the action must keep the explicit acceptance warning")

    let preflight = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .failed(
            code: "checker_preflight_failed",
            message: "接受前校验发现人物选择问题",
            stage: .acceptance
        )
    ))
    try expect(preflight.primaryAction == .none, "a deterministic acceptance rejection must not send another request before the author edits")
    try expect(preflight.taskBanner?.action == nil, "a deterministic acceptance rejection must not expose generation or archive retry")

    let legacy = ChapterEditorPresentationState.make(
        phase: .failed(code: "checker_preflight_failed", message: "失败", stage: .acceptance),
        chapterStatus: "draft_ready",
        checkerVerdict: nil,
        validationReason: nil,
        saveState: .synced,
        connectionInterrupted: false
    )
    try expect(legacy.recoveryAction == nil, "legacy presentation must not map an acceptance failure to regenerate")
}

private func testVisibleCheckerEvidenceIgnoresRetiredIdentityData() throws {
    let data = try JSONSerialization.data(withJSONObject: [
        "verdict": "violation",
        "issues": [[
            "kind": "relationship_conflict", "reason": "当前关系与前章记忆不一致。",
            "draft_evidence": "林夕否认曾经见过他。",
            "source_kind": "history", "source_id": "internal-history-id", "source_evidence": "第 3 章：二人已经见面。",
        ]],
        "identity_issues": [[
            "kind": "ambiguous_character", "match_id": "same-name-use-1", "name": "林夕",
            "name_candidates": [
                ["character_id": "detective", "name": "林夕", "role": "侦探", "fixed_profile": "负责调查旧案"],
                ["character_id": "reporter", "name": "林夕", "role": "记者", "fixed_profile": "追踪城市传闻"],
            ],
        ]],
    ])
    let result = try JSONDecoder.lino.decode(CheckerResult.self, from: data)
    guard let item = result.issues?.map(V2DeskEvidenceItem.init).first else {
        throw TestFailure.assertion("visible Checker issue must decode")
    }
    try expect(item.sourceKind == "history" && item.sourceEvidence.contains("第 3 章"), "current visible Checker evidence must retain its safe source excerpt")
    try expect(CheckerEvidenceSourcePresentation.label(for: item.sourceKind) == "历史记忆", "source type must use author-facing Chinese copy")
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
    try expect(encoded?["identity_issues"] == nil, "retired identity details must not travel into a review snapshot")

    let hiddenCandidate = try JSONDecoder.lino.decode(CheckerResult.self, from: Data(#"{"verdict":"violation","issues":[{"kind":"relation_changed","reason":"候选不符合既有关系"}]}"#.utf8))
    guard let hiddenItem = hiddenCandidate.issues?.map(V2DeskEvidenceItem.init).first else {
        throw TestFailure.assertion("reason-only candidate result must remain decodable")
    }
    try expect(hiddenItem.draftEvidence.isEmpty && hiddenItem.bibleEvidence.isEmpty && hiddenItem.sourceEvidence.isEmpty, "hidden candidate results must not invent public excerpts, sources, or identity rows")
}

private func testV2DeskReadingOrderSeparatesNavigationFromCreation() throws {
    let chapterOne = try makeChapterSummary(id: "one", index: 1, title: "第一章", status: "finalized")
    let chapterThree = try makeChapterSummary(id: "three", index: 3, title: "第三章", status: "draft_ready")
    let chapterTen = try makeChapterSummary(id: "ten", index: 10, title: "第十章", status: "finalized")
    let unordered = [chapterTen, chapterThree, chapterOne]

    try expect(
        V2DeskReadingOrder.next(after: chapterOne.id, in: unordered) == .write(chapterThree),
        "an unfinished next chapter must continue writing that real chapter across index gaps"
    )
    try expect(
        V2DeskReadingOrder.next(after: chapterThree.id, in: unordered) == .read(chapterTen),
        "a finalized next chapter must continue reading its real chapter"
    )
    try expect(
        V2DeskReadingOrder.next(after: chapterTen.id, in: unordered) == .startNewChapter,
        "only the actual final chapter may offer creation"
    )
    try expect(
        V2DeskReadingOrder.previous(after: chapterThree.id, in: unordered) == chapterOne,
        "previous navigation must use sorted existing chapters despite unordered input"
    )
    try expect(
        V2DeskReadingOrder.previous(after: chapterOne.id, in: unordered) == nil,
        "the first chapter has no previous navigation target"
    )
    try expect(
        V2DeskReadingOrder.next(after: "missing", in: unordered) == nil,
        "a missing current ID must never become an implicit create command"
    )
    try expect(
        V2DeskReadingOrder.previous(after: "missing", in: unordered) == nil,
        "a missing current ID must never invent a previous chapter"
    )
}

private func testV2DeskLocalSaveConnectionAndModelConfiguration() throws {
    var chapter = try makeChapter()
    chapter.draftText = "本地草稿。"
    let localDraft = V2DeskPresentation.make(makeV2DeskSource(chapter: chapter, saveState: .localDraft))
    try expect(localDraft.showsUnsavedLocalDraft, "a recoverable local draft must not be displayed as server-synced")

    let disconnected = V2DeskPresentation.make(makeV2DeskSource(chapter: chapter, connectionInterrupted: true))
    try expect(disconnected.taskBanner?.kind == .connectionInterrupted, "connection interruption must be visible without discarding prose")
    try expect(disconnected.taskBanner?.action == .refreshTaskStatus, "connection interruption must offer a read-only status refresh")

    for code in [
        "llm_profile_not_configured",
        "llm_profile_missing",
        "inspiration_thinking_not_disableable",
    ] {
        let missingModel = V2DeskPresentation.make(makeV2DeskSource(
            chapter: chapter,
            writingPhase: .failed(code: code, message: "尚未配置模型", stage: .drafting)
        ))
        try expect(missingModel.primaryAction == .openSettings, "the current backend configuration error \(code) must route authors to settings")
        try expect(missingModel.taskBanner?.action == .openSettings, "configuration failure \(code) must expose settings from the task banner")
    }

    let ordinaryLLMFailure = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .failed(code: "llm_timeout", message: "超时", stage: .drafting)
    ))
    try expect(ordinaryLLMFailure.primaryAction == .retryGeneration, "unrelated LLM failures must remain retryable rather than be mislabeled as missing settings")
}

private func testV2DeskChapterPositionIsLastChapter() throws {
    let one = try makeChapterSummary(id: "one", index: 1, title: "第一章", status: "finalized")
    let two = try makeChapterSummary(id: "two", index: 2, title: "第二章", status: "finalized")
    let three = try makeChapterSummary(id: "three", index: 3, title: "第三章", status: "draft_ready")
    let chapters = [two, three, one]

    try expect(
        V2DeskChapterPosition.isLastChapter(three.id, in: chapters),
        "the chapter holding the highest index must be recognized as last regardless of array order"
    )
    try expect(
        !V2DeskChapterPosition.isLastChapter(one.id, in: chapters),
        "a chapter that is not the highest index must not be treated as last"
    )
    try expect(
        !V2DeskChapterPosition.isLastChapter(three.id, in: []),
        "an empty chapter list can never prove a chapter is last"
    )
    try expect(
        !V2DeskChapterPosition.isLastChapter("missing", in: chapters),
        "an id absent from the list can never prove a chapter is last"
    )
    try expect(
        !V2DeskChapterPosition.isLastChapter(nil, in: chapters),
        "a missing current chapter id can never prove a chapter is last"
    )
}

private func testV2DeskChapterCommandsAvailability() throws {
    var accepted = try makeChapter(status: "finalized")
    accepted.draftText = "已经接受的正文。"

    let acceptedLast = V2DeskPresentation.make(makeV2DeskSource(chapter: accepted, isLastChapterInBook: true))
    try expect(
        acceptedLast.commands == V2DeskChapterCommands(canRewrite: false, canDelete: true),
        "an accepted last chapter must be reopened before generation"
    )

    let acceptedMiddle = V2DeskPresentation.make(makeV2DeskSource(chapter: accepted, isLastChapterInBook: false))
    try expect(
        acceptedMiddle.commands == V2DeskChapterCommands(canRewrite: false, canDelete: false),
        "an accepted non-last chapter must be reopened before generation"
    )

    var unacceptedWithProse = try makeChapter(status: "draft_ready")
    unacceptedWithProse.draftText = "尚未接受但已有正文。"
    let unaccepted = V2DeskPresentation.make(makeV2DeskSource(chapter: unacceptedWithProse, isLastChapterInBook: false))
    try expect(
        unaccepted.commands.canRewrite,
        "prose that was never accepted must remain rewritable — this is the exact capability v2 clean-room lost"
    )

    var blank = try makeChapter()
    blank.draftText = ""
    let blankLast = V2DeskPresentation.make(makeV2DeskSource(chapter: blank, isLastChapterInBook: true))
    try expect(
        blankLast.commands == V2DeskChapterCommands(canRewrite: false, canDelete: true),
        "a blank last chapter must be deletable even though it has nothing to rewrite"
    )

    let generating = V2DeskPresentation.make(makeV2DeskSource(chapter: accepted, writingPhase: .writing, isLastChapterInBook: true))
    try expect(
        generating.commands == V2DeskChapterCommands(canRewrite: false, canDelete: false),
        "an active write must disable both rewrite and delete"
    )

    let refreshingChecker = V2DeskPresentation.make(makeV2DeskSource(chapter: accepted, checkerRefreshing: true, isLastChapterInBook: true))
    try expect(!refreshingChecker.commands.canRewrite, "an in-flight recheck must not allow a competing rewrite")
    try expect(!refreshingChecker.commands.canDelete, "an in-flight recheck blocks competing deletion")
}

private func testV2DeskChapterCommandsDoNotAffectPrimaryAction() throws {
    var accepted = try makeChapter(status: "finalized")
    accepted.draftText = "已经接受的正文。"
    let acceptedSnapshot = V2DeskPresentation.make(makeV2DeskSource(chapter: accepted, isLastChapterInBook: true))
    try expect(
        acceptedSnapshot.primaryAction == .startNewChapter,
        "commands must never displace the accepted chapter's primary action"
    )

    var uncheckedProse = try makeChapter(status: "draft_ready")
    uncheckedProse.draftText = "尚未检查的正文。"
    let uncheckedSnapshot = V2DeskPresentation.make(makeV2DeskSource(chapter: uncheckedProse, isLastChapterInBook: true))
    try expect(
        uncheckedSnapshot.primaryAction == .rerunChecker,
        "commands must never displace the recheck primary action"
    )

    var passedProse = try makeChapter(status: "draft_ready")
    passedProse.draftText = "已经通过检查的正文。"
    let passedSnapshot = V2DeskPresentation.make(makeV2DeskSource(
        chapter: passedProse,
        checkerResult: checkerResult("passed"),
        checkerApplies: true,
        isLastChapterInBook: true
    ))
    try expect(
        passedSnapshot.primaryAction == .accept,
        "commands must never displace the accept primary action"
    )
}

private func testV2DeskRewriteConfirmationMessageCombinations() throws {
    try expect(V2DeskRewriteConfirmation.title == "重新生成正文？", "the confirmation must name the regeneration")
    try expect(V2DeskRewriteConfirmation.message.contains("通过程序校验后替换") && V2DeskRewriteConfirmation.message.contains("保留原稿"),
               "a confirmed replacement keeps the old body through validation, cancellation and failure")
}

private func testV2DeskReopenConfirmationMessageCombinations() throws {
    let last = V2DeskReopenConfirmation.message(hasLaterChapters: false)
    let earlier = V2DeskReopenConfirmation.message(hasLaterChapters: true)
    try expect(last == "保留正文并恢复为草稿。", "last-chapter reopen must describe the local change")
    try expect(earlier.hasPrefix(last) && earlier.contains("后续章节的背景可能需要更新"), "earlier reopen must explain downstream background changes")
}

private func testReasonOnlyCheckerIssuesRemainDecodable() throws {
    let payload: [String: Any] = [
        "verdict": "violation",
        "issues": [["kind": "new_plot", "reason": "与本章剧情 Bible 不一致"]],
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    let result = try JSONDecoder().decode(CheckerResult.self, from: data)
    try expect(result.issues?.count == 1, "a redacted job Checker issue must not discard its whole result")
    try expect(result.issues?.first?.kind == "new_plot", "a redacted issue must retain its safe kind")
    try expect(result.issues?.first?.reason == "与本章剧情 Bible 不一致", "a redacted issue must retain its safe reason")
    try expect(result.issues?.first?.draftEvidence.isEmpty == true && result.issues?.first?.bibleEvidence.isEmpty == true, "redacted job issues must not invent manuscript or Bible excerpts")
}

@MainActor
private func testTaskMonitoringNoticeIdentityAndBackoff() throws {
    let notices = NoticeBus()
    let monitorOne = UUID()
    let monitorTwo = UUID()
    notices.publish("第一次监测失败", tone: .error, deduplicationKey: ChapterTaskMonitoringNoticeKey.transient(chapterID: "chapter-1", monitorID: monitorOne), announce: false)
    notices.publish("第一次监测失败", tone: .error, deduplicationKey: ChapterTaskMonitoringNoticeKey.transient(chapterID: "chapter-1", monitorID: monitorOne), announce: false)
    try expect(notices.history.count == 1, "one monitor must not spam duplicate transient notices")
    notices.publish("新任务监测失败", tone: .error, deduplicationKey: ChapterTaskMonitoringNoticeKey.transient(chapterID: "chapter-1", monitorID: monitorTwo), announce: false)
    try expect(notices.history.count == 2, "a new monitor for the same chapter must retain a new history entry")
    notices.publish("手动刷新失败", tone: .error, deduplicationKey: ChapterTaskMonitoringNoticeKey.refresh(chapterID: "chapter-1", requestID: UUID()), announce: false)
    notices.publish("再次手动刷新失败", tone: .error, deduplicationKey: ChapterTaskMonitoringNoticeKey.refresh(chapterID: "chapter-1", requestID: UUID()), announce: false)
    try expect(notices.history.count == 4, "each explicit refresh must retain its own failure history")
    try expect(ChapterTaskPollingPolicy.retryDelayNanoseconds(afterConsecutiveFailures: 1) == 500_000_000, "the first transient poll retry must back off briefly")
    try expect(ChapterTaskPollingPolicy.retryDelayNanoseconds(afterConsecutiveFailures: 3) == 3_000_000_000, "the final transient retry must stay bounded")
    try expect(ChapterTaskPollingPolicy.retryDelayNanoseconds(afterConsecutiveFailures: 4) == nil, "polling must stop after its bounded retry budget")
}

private func testAcceptancePendingPresentation() throws {
    let chapter = try makeChapter()
    let accepting = V2DeskPresentation.make(makeV2DeskSource(chapter: chapter, writingPhase: .accepting))
    try expect(accepting.primaryAction == .none, "an accept acknowledgement must not offer a duplicate accept")
    try expect(accepting.taskBanner?.kind == .accepting && accepting.taskBanner?.text == "正在确认接受正文", "accepting must name the accept acknowledgement rather than archive work")

    let unknownAccept = V2DeskPresentation.make(makeV2DeskSource(
        chapter: chapter,
        writingPhase: .accepting,
        connectionInterrupted: true
    ))
    try expect(unknownAccept.taskBanner?.text == "接受结果暂未确认，正文仍保留在这里", "a lost accept result must remain explicitly unknown and read-only refreshable")
    try expect(unknownAccept.taskBanner?.action == .refreshTaskStatus, "an unknown accept result must offer only read-only status refresh")
}

private func testLengthOnlyPreflightRequiresExplicitAcceptance() throws {
    let lengthOnly = [Violation(code: "minimum_length", message: "正文 3 字，少于最低要求 4000 字", names: nil, currentChars: 3)]
    try expect(ChapterPreflightOverridePolicy.permitsExplicitAcceptance(lengthOnly), "only a server-approved length preflight may offer explicit acceptance")
    let withEmptyBody = lengthOnly + [Violation(code: "empty_body", message: "正文为空", names: nil, currentChars: 0)]
    try expect(!ChapterPreflightOverridePolicy.permitsExplicitAcceptance(withEmptyBody), "an empty manuscript must never be overridable")
    let snapshot = V2DeskPresentation.make(makeV2DeskSource(
        chapter: try makeChapter(),
        preflightAcceptanceMessage: "接受前的程序校验未通过：正文 3 字，少于最低要求 4000 字"
    ))
    try expect(snapshot.primaryAction == .acceptWithWarning, "a length-only preflight must expose the confirmed accept route")
    try expect(snapshot.taskBanner?.action == .acceptWithWarning, "the length override must be reachable from the persistent banner")
}

private func testUnknownInterruptedStageDoesNotGuessWriter() throws {
    let state = ChapterEditorPresentationState.make(
        phase: .failed(code: "interrupted", message: "服务重启", stage: nil),
        chapterStatus: "draft_ready",
        checkerVerdict: nil,
        validationReason: nil,
        saveState: .synced,
        connectionInterrupted: false
    )
    try expect(state.steps.first(where: { $0.stage == .drafting })?.state != .failed, "an unknown interrupted phase must not mark Writer drafting as failed")
    let snapshot = V2DeskPresentation.make(makeV2DeskSource(
        chapter: try makeChapter(),
        writingPhase: .failed(code: "interrupted", message: "服务重启", stage: nil)
    ))
    try expect(snapshot.primaryAction == .refreshTaskStatus, "an unknown interrupted phase must offer status refresh, not rewrite")
    try expect(snapshot.taskBanner?.text == "任务中断，尚不清楚停在哪一步", "an unknown interrupted phase must stay explicitly unknown")
}

private func testBookModelSettingsDraftCapabilitiesAndPayload() throws {
    func profile(_ id: String, toggle: Bool, required: Bool = false, temp: Bool, levels: [String]) throws -> LLMProfile {
        let json: [String: Any] = ["id": id, "name": id, "capabilities": [
            "thinking_toggle_supported": toggle, "thinking_can_disable": toggle,
            "thinking_required": required, "temperature_effective_when_thinking": temp,
            "reasoning_effort_levels": levels]]
        return try JSONDecoder().decode(LLMProfile.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let deep = try profile("deep", toggle: true, temp: false, levels: ["high", "max"])
    let glm = try profile("glm", toggle: true, temp: true, levels: ["high", "max"])
    let gemini = try profile("gemini", toggle: false, required: true, temp: false, levels: ["minimal", "low", "medium", "high"])
    let unknown = try profile("unknown", toggle: false, temp: true, levels: [])
    let profiles = [deep, glm, gemini, unknown]
    var draft = BookModelSettingsDraft(role: "writer")
    try expect(draft.payload == nil, "unselected profile must not send a null model ID")
    draft.selectProfile("deep", profiles: profiles, row: nil)
    try expect(draft.thinkingEnabled && !draft.temperatureAdjustable, "DeepSeek's unset thinking is effectively enabled, disabling temperature")
    draft.temperature = 0.7
    draft.effort = "max"
    try expect(draft.payload?.temperature == nil && draft.payload?.reasoningEffort == "max", "thinking requests must omit incompatible temperature")
    draft.thinking = false
    try expect(draft.temperatureAdjustable && draft.payload?.temperature == 0.7, "turning thinking off must enable temperature")
    try expect(draft.payload?.reasoningEffort == nil, "turning thinking off must omit stale effort")
    draft.selectProfile("gemini", profiles: profiles, row: nil)
    try expect(draft.thinkingEnabled && !draft.thinkingAdjustable && draft.effortAdjustable, "required thinking must appear on and retain effort controls")
    try expect(draft.effort.isEmpty && draft.temperature == nil && !draft.temperatureAdjustable, "switching profile must clear stale settings and refresh capabilities")
    draft.effort = "medium"
    try expect(draft.payload?.thinkingEnabled == nil && draft.payload?.reasoningEffort == "medium", "required-thinking model must not be sent false")
    draft.selectProfile("unknown", profiles: profiles, row: nil)
    draft.thinking = false
    draft.effort = "high"
    draft.temperature = 0.6
    try expect(draft.payload?.thinkingEnabled == nil && draft.payload?.reasoningEffort == nil && draft.payload?.temperature == 0.6, "unknown models accept temperature without invented reasoning fields")
    draft.selectProfile("glm", profiles: profiles, row: nil)
    draft.temperature = 0.4
    try expect(draft.thinkingEnabled && draft.temperatureAdjustable && draft.payload?.temperature == 0.4, "GLM supports temperature together with thinking")
    draft.temperature = nil
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.payload!)) as! [String: Any]
    try expect(encoded["temperature"] is NSNull && encoded["effective_thinking_enabled"] == nil, "model-default temperature must remain null, with no response-only fields")

    for role in ["inspiration_creator"] {
        var bounded = BookModelSettingsDraft(role: role)
        bounded.selectProfile("deep", profiles: profiles, row: nil)
        bounded.effort = "max"
        bounded.temperature = 0.2
        try expect(!bounded.thinkingEnabled && !bounded.thinkingAdjustable && bounded.temperatureAdjustable, "bounded role locks thinking, not temperature")
        try expect(bounded.payload?.thinkingEnabled == false && bounded.payload?.reasoningEffort == nil && bounded.payload?.temperature == 0.2, "bounded role emits a valid non-thinking payload")
        bounded.selectProfile("gemini", profiles: profiles, row: nil)
        try expect(bounded.payload == nil && bounded.blockingReason != nil, "model that cannot disable thinking must explain and block bounded save")
    }

    var reader = BookModelSettingsDraft(role: "reader")
    reader.selectProfile("deep", profiles: profiles, row: nil)
    reader.thinking = false
    try expect(reader.thinkingEnabled && !reader.thinkingAdjustable && reader.payload?.thinkingEnabled == true,
        "Reader must always request deep thinking on a compatible model")
    try expect(reader.effortLevels == ["high", "max"] && reader.payload?.reasoningEffort == nil,
        "automatic Reader effort lets the server choose the highest supported level")
    reader.effort = "high"
    try expect(reader.payload?.reasoningEffort == "high", "Reader must preserve an explicit supported effort")
    reader.selectProfile("unknown", profiles: profiles, row: nil)
    try expect(reader.payload == nil && reader.blockingReason != nil, "Reader must block models without thinking")
    let readerBinding = try JSONDecoder().decode(AgentBinding.self, from: Data(#"""
        {"agent_role":"reader","llm_profile_id":"unknown","effective_llm_profile_id":null}
        """#.utf8))
    try expect(readerBinding.llmProfileId == "unknown" && readerBinding.effectiveLLMProfileId == nil,
        "an explicitly unavailable Reader runtime model must remain distinct from the selected profile")

    let rowJSON: [String: Any] = ["agent_role": "writer", "source": "global", "effective_binding": [
        "llm_profile_id": "legacy", "thinking_enabled": NSNull(), "effective_thinking_enabled": true, "temperature": NSNull()
    ], "capabilities": ["thinking_toggle_supported": true, "thinking_can_disable": true,
                         "temperature_effective_when_thinking": false, "reasoning_effort_levels": ["high", "max"]]]
    let row = try JSONDecoder().decode(BookAgentModelBinding.self, from: JSONSerialization.data(withJSONObject: rowJSON))
    let legacy = try JSONDecoder().decode(LLMProfile.self, from: Data(#"{"id":"legacy"}"#.utf8))
    let inherited = BookModelSettingsDraft(role: "writer", row: row, profiles: [legacy])
    try expect(inherited.thinkingEnabled && inherited.temperature == nil && inherited.payload?.thinkingEnabled == true, "opening and saving inherited defaults must not disable thinking or invent temperature")
    var missing = BookModelSettingsDraft(role: "writer")
    missing.selectProfile("legacy", profiles: [legacy], row: nil)
    try expect(missing.payload == nil && missing.blockingReason != nil, "missing profile capability data must be explained, not guessed")
    missing.refreshCapabilities(profiles: [], row: nil)
    try expect(missing.payload == nil, "deleted profile must never remain saveable")
}

private func testBuild75ContinuityAndQualityPriority() throws {
    for (kind, label) in [("continuity_repeated_progress", "重复推进"), ("continuity_known_reset", "已知信息倒退"), ("continuity_timeline_conflict", "时间承接冲突"), ("required_order_conflict", "指定顺序冲突"), ("older_kind", "older_kind")] {
        try expect(CheckerIssue.label(for: kind) == label, "checker labels must support new and unknown kinds")
    }
    func capabilities(toggle: Bool, required: Bool = false, temp: Bool = false, levels: [String] = []) throws -> ModelCapabilities {
        try JSONDecoder().decode(ModelCapabilities.self, from: JSONSerialization.data(withJSONObject: [
            "thinking_toggle_supported": toggle, "thinking_required": required,
            "temperature_effective_when_thinking": temp, "reasoning_effort_levels": levels]))
    }
    let high = try capabilities(toggle: true, levels: ["high", "max"])
    let preset = QualityPriorityPreset(role: "writer", profileID: "same-profile", profileExists: true, capabilities: high, temperature: 0.7)
    let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset.payload!)) as! [String: Any]
    try expect(payload["llm_profile_id"] as? String == "same-profile" && payload["thinking_enabled"] as? Bool == true && payload["reasoning_effort"] as? String == "high" && payload["temperature"] is NSNull && payload.count == 4, "quality action must send one complete compatible binding without switching profiles")
    let required = QualityPriorityPreset(role: "checker", profileID: "same-profile", profileExists: true, capabilities: try capabilities(toggle: false, required: true, temp: true), temperature: 0.35)
    try expect(required.payload?.thinkingEnabled == nil && required.payload?.reasoningEffort == nil && required.payload?.temperature == 0.35, "required reasoning uses default effort and keeps effective temperature")
    for blocked in [
        QualityPriorityPreset(role: "extractor", profileID: "p", profileExists: true, capabilities: high, temperature: nil),
        QualityPriorityPreset(role: "writer", profileID: nil, profileExists: false, capabilities: high, temperature: nil),
        QualityPriorityPreset(role: "writer", profileID: "p", profileExists: true, capabilities: nil, temperature: nil),
        QualityPriorityPreset(role: "writer", profileID: "p", profileExists: true, capabilities: .unsupported, temperature: nil)
    ] { try expect(blocked.payload == nil && blocked.unavailableReason != nil, "unsupported preset must be disabled with a reason") }
    let profile = try JSONDecoder().decode(LLMProfile.self, from: Data(#"{"id":"p","capabilities":{"thinking_toggle_supported":true,"thinking_can_disable":true,"reasoning_effort_levels":["high"],"temperature_effective_when_thinking":false}}"#.utf8))
    var original = BookModelSettingsDraft(role: "writer")
    original.selectProfile("p", profiles: [profile], row: nil)
    original.thinking = false
    original.temperature = 0.7
    let baseline = original.payload
    var editing = original
    try expect(editing.applyQualityPriority() && editing.payload?.thinkingEnabled == true && editing.payload?.reasoningEffort == "high", "book action modifies the editing draft")
    try expect(original.payload == baseline && original.payload?.thinkingEnabled == false, "discarding the editing draft preserves original book settings")
}

private func testV2ActionNetworkPolicyKeepsSettingsLocal() throws {
    try expect(!V2DeskPrimaryAction.openSettings.requiresNetwork, "model settings is local navigation and must stay available offline")
    try expect(V2DeskPrimaryAction.rerunChecker.requiresNetwork, "Checker recovery still requires a server request")
    try expect(V2DeskPrimaryAction.refreshTaskStatus.requiresNetwork, "task refresh requires a server request")
}

private func testParagraphDeletionPreservesSourceFormatting() throws {
    let original = "　首段\r\n重复\n\n重复\r\n末段  "
    let edit = V31DraftEdit(chapterID: "chapter-a", editorID: UUID(), localRevision: 1, originalText: original)
    try expect(edit.paragraphs.map(\.id) == [0, 1, 3, 4], "identical paragraphs must have distinct IDs and blank lines must not be selectable")
    try expect(edit.removingParagraphs([1, 4]) == "　首段\r\n\n重复", "selection must retain author spacing and existing line breaks")
    try expect(edit.removingParagraphs([0, 1, 3, 4]) == nil, "deleting every paragraph must leave the manuscript untouched")
    try expect(edit.removingParagraphs([9]) == nil && edit.removingParagraphs([]) == nil, "stale and empty selections must not edit the manuscript")
}

@MainActor
private func testReadingPreferencesAndRevisionBoundPosition() throws {
    let suite = "ictw.client-reading-tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw TestFailure.assertion("unable to create isolated reading preferences")
    }
    defer { defaults.removePersistentDomain(forName: suite) }
    let reading = V31ReadingStore(defaults: defaults)
    try expect(reading.theme == .warm && reading.lineSpacing == .standard && reading.fontSize == 21, "reading uses the prototype defaults")
    reading.theme = .night
    reading.lineSpacing = .relaxed
    reading.fontSize = 31
    reading.updatePosition(0.62, bookID: "book-a", chapterID: "chapter-a", text: "同一篇正文")
    reading.updatePosition(0.8, bookID: "book-b", chapterID: "chapter-a", text: "另一部作品")
    reading.updatePosition(.nan, bookID: "book-a", chapterID: "chapter-a", text: "同一篇正文")
    reading.markOpened(bookID: "book-a", chapterID: "chapter-b")
    let restored = V31ReadingStore(defaults: defaults)
    try expect(restored.theme == .night && restored.lineSpacing == .relaxed && restored.fontSize == 30, "reading preferences must survive a fresh store")
    try expect(restored.lastChapterID(bookID: "book-a") == "chapter-b", "an empty chapter can be the resume destination")
    try expect(restored.position(bookID: "book-a", chapterID: "chapter-a", text: "同一篇正文") == 0.62, "positions must survive reopening and stay isolated by book")
    try expect(restored.position(bookID: "book-a", chapterID: "chapter-a", text: "重新生成的正文") == 0, "replaced prose must open at the beginning")
}

@main
private struct ClientStateTestRunner {
    @MainActor
    static func main() throws {
        try testParagraphDeletionPreservesSourceFormatting()
        try testReadingPreferencesAndRevisionBoundPosition()
        try testBuild75ContinuityAndQualityPriority()
        try testV2ActionNetworkPolicyKeepsSettingsLocal()
        try testBookModelSettingsDraftCapabilitiesAndPayload()
        try testProtocolErrorReasonsRemainVisible()
        try testLegacyChapterDropsRetiredMemory()
        try testConnectionDefaultMigrationPreservesCustomEndpoint()
        try testAPIEndpointBearerAndStructuredConfigurationError()
        try testRevisionAndSearchContractsDecode()
        try testLegacyCharactersDefaultMissingRevisions()
        try testAuthorFacingCompatibilityErrorsAndShelfDates()
        try testPendingMutationReplaysOriginalJSONShape()
        try testPendingMutationShowsSafeResourceLocation()
        try testLocalDraftRoundTripPreservesAuthorInputs()
        try testOfflineSnapshotCacheKeepsResourcesSeparate()
        try testSyncCacheReportsWriteFailure()
        try testRetiredCacheProjectionMigration()
        try testInspirationResponseAndEmptySnapshotRequestDecode()
        try testInspirationSnapshotStalenessAppendAndUndo()
        try testInspirationErrorsUseAuthorFacingCopy()
        try testReasonOnlyCheckerIssuesRemainDecodable()
        try testTaskMonitoringNoticeIdentityAndBackoff()
        try testCurrentServerFailureIsApplied()
        try testDoneJobRequiresCurrentnessBeforeItCanRepaintTheDesk()
        try testInterruptedJobUsesRecordedPhase()
        try testBuild72SafeCheckerReasonAndLocation()
        try testOldOrFinalizedServerFailureIsDiscarded()
        try testOldServerFailureRemainsLocalOnly()
        try testNewerLocalInputsDiscardServerTerminal()
        try testCachedFailureRestoresSafeDetails()
        try testCachedFailureInvalidatesOnAnyInputChangeOrFinalization()
        try testRejectedCandidateKeepsSpecificCheckerReasonsSeparate()
        try testDraftReadyDoesNotPretendCheckerPassed()
        try testLateRefreshCannotOverwriteLocalCharacterEdit()
        try testFailedRegenerationKeepsVisibleDraftActions()
        try testLocalDraftPersistsOnlyAtTransitionBoundaries()
        try testOldLibraryModelsAndBookPersonaDecode()
        try testCheckedSnapshotAndExportComposer()
        try testFinalizedChapterEditingPolicy()
        try testBookPersonaResponseCannotCrossBook()
        try testV2DeskUsesFixedFourFacesAndOnePrimaryAction()
        try testV2DeskGenerationCancelAndFailurePreserveVisibleProse()
        try testV2DeskCheckerRecoveryKeepsTheCorrectActionAndCopy()
        try testV2DeskCheckerCurrentStaleAndUnavailableStates()
        try testAcceptanceFailureNeverRetriesGeneration()
        try testAcceptancePendingPresentation()
        try testLengthOnlyPreflightRequiresExplicitAcceptance()
        try testUnknownInterruptedStageDoesNotGuessWriter()
        try testVisibleCheckerEvidenceIgnoresRetiredIdentityData()
        try testV2DeskReadingOrderSeparatesNavigationFromCreation()
        try testV2DeskLocalSaveConnectionAndModelConfiguration()
        try testV2DeskChapterPositionIsLastChapter()
        try testV2DeskChapterCommandsAvailability()
        try testV2DeskChapterCommandsDoNotAffectPrimaryAction()
        try testV2DeskRewriteConfirmationMessageCombinations()
        try testV2DeskReopenConfirmationMessageCombinations()
        try runV202NoticeLifecycleTests()
        print("Client state tests passed")
    }
}
