from __future__ import annotations


def test_search_projects_each_indexed_field_and_finds_long_literal_matches(client, auth_headers):
    token = '中继 "A"%'
    root = "/api/v1"
    book = client.post(f"{root}/books", headers=auth_headers, json={
        "title": f"书名 {token}", "world_setting": f"世界 {token}",
    }).raise_for_status().json()
    chapter = client.post(f"{root}/books/{book['id']}/chapters", headers=auth_headers, json={
        "title": f"章名 {token}", "user_prompt": f"提纲 {token}", "author_note": f"备注 {token}",
    }).raise_for_status().json()
    chapter_path = f"{root}/chapters/{chapter['id']}"
    client.patch(chapter_path, headers=auth_headers, json={
        "draft_text": "合成正文片段。" * 80 + token + "合成正文余句。" * 80,
    }).raise_for_status()
    character = client.post(f"{root}/books/{book['id']}/characters", headers=auth_headers, json={
        "name": "小雨", "role": "运输员", "fixed_profile": f"曾见过 {token}",
    }).raise_for_status().json()
    client.post(f"{root}/books", headers=auth_headers, json={
        "title": f"另一本 {token}",
    }).raise_for_status()

    query = {"q": token, "book_id": book["id"]}
    path = f"{root}/search"
    results = client.get(path, headers=auth_headers, params=query).raise_for_status().json()
    types = {
        "book_title": "book", "chapter_title": "chapter", "bible": "chapter",
        "body": "chapter", "character": "character", "worldview": "book", "author_note": "chapter",
    }
    assert results["total"] == len(types)
    assert {row["field"]: row["result_type"] for row in results["items"]} == types
    assert len({row["id"] for row in results["items"]}) == len(types)
    assert all(token in row["snippet"] for row in results["items"])
    assert all(len(row["snippet"]) <= 222 for row in results["items"])
    filtered = client.get(path, headers=auth_headers, params={
        **query, "field": "body", "result_type": "chapter",
    }).raise_for_status().json()
    assert filtered["total"] == 1 and filtered["items"][0]["chapter_id"] == chapter["id"]
    assert filtered["items"][0]["snippet"].startswith("…")
    assert filtered["items"][0]["snippet"].endswith("…")
    matches = client.get(path, headers=auth_headers, params={
        "q": "小雨", "result_type": "character",
    }).raise_for_status().json()
    assert matches["total"] == 1 and matches["items"][0]["character_id"] == character["id"]
    result = client.get(path, headers=auth_headers, params={"q": "%"}).raise_for_status().json()
    assert result["total"] == len(types) + 1
    assert client.get(path, headers=auth_headers, params={"q": "_"}).json()["total"] == 0

    client.patch(chapter_path, headers=auth_headers, json={
        "draft_text": "替换后的唯一新正文",
    }).raise_for_status()
    assert client.get(path, headers=auth_headers, params=query).json()["total"] == len(types) - 1
    assert client.get(path, headers=auth_headers, params={
        "q": "唯一新正文", "field": "body",
    }).json()["total"] == 1
    client.delete(chapter_path, headers=auth_headers).raise_for_status()
    assert client.get(path, headers=auth_headers, params=query).json()["total"] == 3


def test_search_uses_stable_field_identity_paging_and_does_not_match_display_titles(client, auth_headers):
    root = "/api/v1"
    book = client.post(f"{root}/books", headers=auth_headers, json={
        "title": "合成书", "world_setting": "园丁管理密林",
    }).raise_for_status().json()
    client.post(f"{root}/books/{book['id']}/chapters", headers=auth_headers, json={
        "title": "和风吹过栈桥", "user_prompt": "一艘小船缓缓停靠。",
    }).raise_for_status()
    path = f"{root}/search"
    for fragment in ("和风", "吹过栈桥"):
        hits = client.get(path, headers=auth_headers, params={
            "q": fragment, "field": "bible",
        }).raise_for_status().json()
        assert hits["total"] == 0
    query = {"q": "合成", "result_type": "book"}
    first = client.get(path, headers=auth_headers, params={**query, "limit": 1}).raise_for_status().json()
    second = client.get(path, headers=auth_headers, params={**query, "limit": 1, "offset": 1}).raise_for_status().json()
    assert first["items"][0]["id"] == f"book_title:{book['id']}"
    assert second["total"] == first["total"] == 1 and second["items"] == []
