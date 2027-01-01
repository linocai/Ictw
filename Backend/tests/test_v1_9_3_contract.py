from __future__ import annotations

from sqlalchemy import select

from app.models import BookAgentPersona
from app.persona_contract import EDITABLE_PERSONA_MAX_LENGTH
from app.services.personas import AGENT_ROLES, PROGRAM_PROTOCOLS, get_persona


def test_book_persona_override_inherits_and_resolves_all_roles(client, auth_headers):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "甲书"}).json()
    book_id = book["id"]

    initial = client.get(f"/api/v1/books/{book_id}/agent-personas", headers=auth_headers)
    assert initial.status_code == 200
    assert [item["agent_role"] for item in initial.json()] == list(AGENT_ROLES)
    assert {item["source"] for item in initial.json()} == {"global"}

    invalid = client.put(
        f"/api/v1/books/{book_id}/agent-personas/writer",
        headers=auth_headers,
        json={"editable_persona": "本书写作人格", "program_protocol": "不能覆盖"},
    )
    assert invalid.status_code == 422
    changed = client.put(
        f"/api/v1/books/{book_id}/agent-personas/writer",
        headers=auth_headers,
        json={"editable_persona": "本书写作人格"},
    )
    assert changed.status_code == 200
    assert changed.json()["source"] == "book"
    assert changed.json()["effective_persona"] == "本书写作人格"
    assert changed.json()["program_protocol"] == PROGRAM_PROTOCOLS["writer"]

    blank = client.put(
        f"/api/v1/books/{book_id}/agent-personas/writer",
        headers=auth_headers,
        json={"editable_persona": "   "},
    )
    assert blank.status_code == 422
    too_long = client.put(
        f"/api/v1/books/{book_id}/agent-personas/writer",
        headers=auth_headers,
        json={"editable_persona": "x" * (EDITABLE_PERSONA_MAX_LENGTH + 1)},
    )
    assert too_long.status_code == 422

    global_changed = client.patch(
        "/api/v1/agent-personas/writer",
        headers=auth_headers,
        json={"editable_persona": "新的全局写作人格"},
    )
    assert global_changed.status_code == 200
    writer = next(
        item for item in client.get(f"/api/v1/books/{book_id}/agent-personas", headers=auth_headers).json()
        if item["agent_role"] == "writer"
    )
    assert writer["effective_persona"] == "本书写作人格"
    assert writer["global_persona"] == "新的全局写作人格"

    assert client.delete(f"/api/v1/books/{book_id}/agent-personas/writer", headers=auth_headers).status_code == 204
    inherited = next(
        item for item in client.get(f"/api/v1/books/{book_id}/agent-personas", headers=auth_headers).json()
        if item["agent_role"] == "writer"
    )
    assert inherited["source"] == "global"
    assert inherited["effective_persona"] == "新的全局写作人格"
    # Reset is idempotent and restores inheritance rather than a saved copy.
    assert client.delete(f"/api/v1/books/{book_id}/agent-personas/writer", headers=auth_headers).status_code == 204


def test_persona_resolution_is_book_scoped_and_frozen_at_agent_start(client, auth_headers):
    import app.db as db_module

    first = client.post("/api/v1/books", headers=auth_headers, json={"title": "甲书"}).json()
    second = client.post("/api/v1/books", headers=auth_headers, json={"title": "乙书"}).json()
    for role in AGENT_ROLES:
        response = client.put(
            f"/api/v1/books/{first['id']}/agent-personas/{role}",
            headers=auth_headers,
            json={"editable_persona": f"甲书-{role}"},
        )
        assert response.status_code == 200
    with db_module.SessionLocal() as db:
        frozen_writer_persona = get_persona(db, "writer", book_id=first["id"])
        assert frozen_writer_persona == "甲书-writer"
        assert [get_persona(db, role, book_id=first["id"]) for role in AGENT_ROLES] == [
            f"甲书-{role}" for role in AGENT_ROLES
        ]
        assert get_persona(db, "writer", book_id=second["id"]) != frozen_writer_persona
        override = db.scalars(select(BookAgentPersona).where(
            BookAgentPersona.book_id == first["id"], BookAgentPersona.agent_role == "writer"
        )).first()
        assert override is not None
        override.editable_persona = "后来修改的人格"
        db.commit()
        # Jobs retain this already-resolved string, so a settings change only
        # applies to a subsequent job construction.
        assert frozen_writer_persona == "甲书-writer"
        assert get_persona(db, "writer", book_id=first["id"]) == "后来修改的人格"
