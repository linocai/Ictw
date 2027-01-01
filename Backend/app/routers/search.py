from __future__ import annotations

from fastapi import APIRouter, Depends, HTTPException, Query
from sqlalchemy import func, select, text
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Book, SearchDocument
from app.schemas.search import SearchField, SearchResponse, SearchResultType
from app.services.search_index import snippet_for_query

router = APIRouter(tags=["search"])


@router.get("/search", response_model=SearchResponse)
def search(
    q: str = Query(min_length=1, max_length=200),
    book_id: str | None = Query(default=None),
    limit: int = Query(default=30, ge=1, le=100),
    offset: int = Query(default=0, ge=0),
    result_type: SearchResultType | None = None,
    field: SearchField | None = None,
    db: Session = Depends(get_db),
) -> dict[str, object]:
    query = q.strip()
    if not query:
        raise HTTPException(status_code=422, detail="搜索词不能为空")
    if book_id is not None and db.get(Book, book_id) is None:
        raise HTTPException(status_code=404, detail="book not found")
    filters = {
        name: value for name, value in (
            ("book_id", book_id), ("result_type", result_type), ("field", field),
        ) if value is not None
    }
    if len(query) >= 3:
        # Keep field labels display-only. A chapter title match must never be
        # reported as a hit in the Bible or the chapter body.
        match_query = 'body : "' + query.replace('"', '""') + '"'
        clauses = "".join(f" AND d.{name} = :{name}" for name in filters)
        match_source = f"""
            FROM search_documents_fts
            JOIN search_documents AS d ON d.rowid = search_documents_fts.rowid
            WHERE search_documents_fts MATCH :match_query{clauses}
        """
        params = {**filters, "match_query": match_query, "limit": limit, "offset": offset}
        total = db.execute(text("SELECT count(*) " + match_source), params).scalar_one()
        result_ids = list(db.execute(text(
            "SELECT d.id " + match_source
            + " ORDER BY bm25(search_documents_fts), d.updated_at DESC, d.id LIMIT :limit OFFSET :offset"
        ), params).scalars())
        documents = db.scalars(select(SearchDocument).where(SearchDocument.id.in_(result_ids))) if result_ids else ()
        by_id = {document.id: document for document in documents}
        rows = [by_id[result_id] for result_id in result_ids if result_id in by_id]
    else:
        # FTS5 trigram does not index terms shorter than three characters.
        match = SearchDocument.body.contains(query, autoescape=True)
        documents = select(SearchDocument).filter_by(**filters).where(match)
        total = db.scalar(select(func.count()).select_from(documents.subquery())) or 0
        rows = db.scalars(
            documents.order_by(SearchDocument.updated_at.desc(), SearchDocument.id).offset(offset).limit(limit)
        ).all()
    return {
        "query": query,
        "total": total,
        "items": [
            {
                "id": row.id,
                "book_id": row.book_id,
                "chapter_id": row.chapter_id,
                "character_id": row.character_id,
                "result_type": row.result_type,
                "field": row.field,
                "title": row.title,
                "snippet": snippet_for_query(row.body, query),
            }
            for row in rows
        ],
    }
