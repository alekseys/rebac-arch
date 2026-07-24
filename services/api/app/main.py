"""ReBAC demonstrator — PEP that fronts a hardcoded doc catalogue.

Lifecycle:

* startup    - upload Rego policy to OPA, then run an initial graph sync
                (Fuseki -> OPA `data.graph`).
* background - re-sync every `REFRESH_SECONDS` seconds.
* /authorize - explicit decision endpoint for the eval harness.
* /docs/{id} - example PEP enforcement: return the doc if OPA says allow.
* /docs      - filtered listing: BatchCheck pattern over the catalogue.
* /graph     - current cached graph (debug visibility).
* /healthz   - liveness.
"""

from __future__ import annotations

import asyncio
import logging
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, HTTPException, Request, status
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel
from pythonjsonlogger.json import JsonFormatter

from .auth import Principal, extract_principal
from .config import settings
from .fuseki import fetch_graph
from .opa import OpaClient

logger = logging.getLogger()
handler = logging.StreamHandler()
handler.setFormatter(JsonFormatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
logger.handlers = [handler]
logger.setLevel(logging.INFO)
log = logging.getLogger("rebac.api")


# Hardcoded "search results" — stand-in for AI Search / Foundry IQ.
DOC_CATALOGUE: dict[str, dict[str, Any]] = {
    "doc-atlas-public":   {"title": "Atlas overview (public)",       "body": "PUBLIC: Atlas project mission statement."},
    "doc-atlas-roadmap":  {"title": "Atlas roadmap (internal)",      "body": "INTERNAL: FY26 roadmap milestones for Atlas."},
    "doc-atlas-budget":   {"title": "Atlas FY26 budget (restricted)", "body": "RESTRICTED: Atlas budget allocations."},
    "doc-orion-charter":  {"title": "Orion charter (internal)",      "body": "INTERNAL: Orion project charter."},
    "doc-orion-incident": {"title": "Orion incident postmortem (restricted)", "body": "RESTRICTED: Orion incident root cause."},
    # Department-owned docs, reachable via the Itron EKG position hierarchy.
    "doc-ea-standards":    {"title": "EA standards (internal)",       "body": "INTERNAL: Enterprise Architecture standards (Dept D-10)."},
    "doc-ea-architecture": {"title": "EA reference architecture (restricted)", "body": "RESTRICTED: EA reference architecture (Dept D-10)."},
    "doc-finance-public":  {"title": "Finance overview (public)",     "body": "PUBLIC: Finance Operations overview (Dept D-20)."},
    "doc-finance-budget":  {"title": "Finance FY26 budget (restricted)", "body": "RESTRICTED: Finance FY26 budget (Dept D-20)."},
}


class AuthorizeRequest(BaseModel):
    action: str
    resource: str


class AuthorizeResponse(BaseModel):
    allow: bool
    reason: str
    diagnostics: dict[str, Any] = {}


# Module-level cache of the most recent graph snapshot. Lets the PEP enrich
# the principal with `clearance` so the JWT doesn't have to carry it.
_graph_cache: dict[str, Any] = {}


async def _sync_once(opa: OpaClient) -> None:
    global _graph_cache
    try:
        graph = await asyncio.to_thread(
            fetch_graph, settings.fuseki_url, settings.fuseki_graph
        )
        await opa.upload_data("graph", graph)
        _graph_cache = graph
    except Exception:
        log.exception("graph sync failed")


async def _sync_loop(opa: OpaClient) -> None:
    # Initial sync runs here (not in lifespan startup) so a slow or unavailable
    # Fuseki never blocks uvicorn from serving — otherwise the ingress returns a
    # "stream timeout" to callers while startup hangs.
    await _sync_once(opa)
    # REFRESH_SECONDS <= 0 disables the periodic reload (load once at startup).
    if settings.refresh_seconds <= 0:
        log.info("periodic graph refresh disabled")
        return
    while True:
        await asyncio.sleep(settings.refresh_seconds)
        await _sync_once(opa)


@asynccontextmanager
async def lifespan(app: FastAPI):
    opa = OpaClient(settings.opa_url)
    app.state.opa = opa

    # Wait until OPA is reachable (sidecar may start a beat after us).
    for attempt in range(30):
        if await opa.health():
            break
        log.info("waiting for opa", extra={"attempt": attempt})
        await asyncio.sleep(1)
    else:
        log.error("opa never became healthy")

    await opa.upload_policy("rebac", settings.policy_path)
    # Kick off the initial graph sync in the background; do not block startup.
    task = asyncio.create_task(_sync_loop(opa))

    try:
        yield
    finally:
        task.cancel()
        await opa.aclose()


app = FastAPI(title="ReBAC POC", lifespan=lifespan)


# Gateway bypass-prevention. When GATEWAY_SECRET is set (production / APIM
# in front), reject any request that doesn't carry the matching header.
# /healthz is exempt so ACA's readiness probe still works.
@app.middleware("http")
async def gateway_guard(request: Request, call_next):
    if settings.gateway_secret and request.url.path != "/healthz":
        if request.headers.get("X-Gateway-Secret") != settings.gateway_secret:
            return JSONResponse({"detail": "forbidden"}, status_code=403)
    return await call_next(request)

# Single-page UI served from app/static/. Static assets live under /static/*
# so API routes (/authorize, /documents, ...) are not shadowed.
_static_dir = Path(__file__).parent / "static"
if _static_dir.exists():
    app.mount("/static", StaticFiles(directory=str(_static_dir)), name="static")

    @app.get("/", include_in_schema=False)
    async def ui_root() -> FileResponse:
        return FileResponse(_static_dir / "index.html")


def _enrich(principal: Principal) -> Principal:
    """Fill in clearance from the graph cache if the caller didn't supply it."""
    if principal.clearance == 0 and principal.id in _graph_cache.get("clearance", {}):
        principal.clearance = int(_graph_cache["clearance"][principal.id])
    return principal


async def _decide(principal: Principal, action: str, resource: str) -> dict[str, Any]:
    opa: OpaClient = app.state.opa
    input_doc = {
        "principal": principal.to_input(),
        "action":    action,
        "resource":  resource,
    }
    result = await opa.evaluate("rebac", input_doc)
    return {
        "allow":       bool(result.get("allow", False)),
        "reason":      str(result.get("reason", "deny: no rule matched")),
        "diagnostics": result.get("diagnostics", {}),
    }


@app.get("/healthz")
async def healthz() -> dict[str, Any]:
    opa: OpaClient = app.state.opa
    return {
        "api":   "ok",
        "opa":   "ok" if await opa.health() else "down",
        "graph": {k: len(v) for k, v in _graph_cache.items()},
    }


@app.get("/graph")
async def graph() -> dict[str, Any]:
    return _graph_cache


@app.post("/authorize", response_model=AuthorizeResponse)
async def authorize(
    req: AuthorizeRequest,
    principal: Principal = Depends(extract_principal),
) -> AuthorizeResponse:
    decision = await _decide(_enrich(principal), req.action, req.resource)
    return AuthorizeResponse(**decision)


@app.get("/documents")
async def list_docs(principal: Principal = Depends(extract_principal)) -> dict[str, Any]:
    """Return only the docs the principal can read (BatchCheck pattern)."""
    principal = _enrich(principal)
    visible = []
    for doc_id, doc in DOC_CATALOGUE.items():
        decision = await _decide(principal, "read", doc_id)
        if decision["allow"]:
            visible.append({"id": doc_id, "title": doc["title"]})
    return {"principal": principal.id, "count": len(visible), "results": visible}


@app.get("/documents/{doc_id}")
async def get_doc(
    doc_id: str,
    principal: Principal = Depends(extract_principal),
) -> dict[str, Any]:
    if doc_id not in DOC_CATALOGUE:
        raise HTTPException(status.HTTP_404_NOT_FOUND, detail="unknown doc")
    decision = await _decide(_enrich(principal), "read", doc_id)
    if not decision["allow"]:
        raise HTTPException(
            status.HTTP_403_FORBIDDEN,
            detail={"reason": decision["reason"], "diagnostics": decision["diagnostics"]},
        )
    return {"id": doc_id, **DOC_CATALOGUE[doc_id], "decision": decision}
