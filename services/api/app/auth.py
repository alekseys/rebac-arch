"""Principal extraction.

Two modes:

* `dev`   - trusts `X-Principal-Id`, `X-Principal-Roles`, `X-Principal-Clearance`
            headers. Used by the pytest harness and local curl. NEVER enable in
            anything resembling production.
* `entra` - validates an Entra ID JWT, maps `oid` -> TTL principal id via
            `OID_MAP`, and pulls `roles` from the `roles` claim.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass
from functools import lru_cache
from typing import Any

import httpx
import jwt
from fastapi import Header, HTTPException, status
from jwt import PyJWKClient

from .config import settings

log = logging.getLogger(__name__)


@dataclass
class Principal:
    id: str
    roles: list[str]
    clearance: int

    def to_input(self) -> dict[str, Any]:
        return {"id": self.id, "roles": self.roles, "clearance": self.clearance}


@lru_cache(maxsize=1)
def _jwks_client() -> PyJWKClient:
    url = f"https://login.microsoftonline.com/{settings.tenant_id}/discovery/v2.0/keys"
    return PyJWKClient(url)


def _from_dev_headers(
    principal_id: str | None,
    roles: str | None,
    clearance: str | None,
) -> Principal:
    if not principal_id:
        raise HTTPException(
            status.HTTP_401_UNAUTHORIZED,
            detail="dev mode requires X-Principal-Id header",
        )
    return Principal(
        id=principal_id,
        roles=[r.strip() for r in (roles or "").split(",") if r.strip()],
        clearance=int(clearance) if clearance else 1,
    )


def _from_entra_token(token: str) -> Principal:
    try:
        signing_key = _jwks_client().get_signing_key_from_jwt(token).key
        claims = jwt.decode(
            token,
            signing_key,
            algorithms=["RS256"],
            audience=settings.api_audience,
            issuer=f"https://login.microsoftonline.com/{settings.tenant_id}/v2.0",
        )
    except (jwt.InvalidTokenError, httpx.HTTPError) as exc:
        log.warning("token validation failed", extra={"err": str(exc)})
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, detail="invalid token") from exc

    oid = claims.get("oid") or claims.get("sub")
    if not oid:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, detail="token missing oid")

    principal_id = settings.oid_lookup().get(oid, oid)
    roles = claims.get("roles", []) or []
    # Clearance is not an Entra claim; in this POC we look it up from the
    # graph cache on the OPA side. The PEP only ships id + roles, and the
    # policy reads `data.graph.clearance[principal.id]` when needed.
    return Principal(id=principal_id, roles=roles, clearance=0)


def extract_principal(
    authorization: str | None = Header(default=None),
    x_principal_id: str | None = Header(default=None),
    x_principal_roles: str | None = Header(default=None),
    x_principal_clearance: str | None = Header(default=None),
) -> Principal:
    if settings.auth_mode == "dev":
        return _from_dev_headers(x_principal_id, x_principal_roles, x_principal_clearance)

    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, detail="missing bearer token")

    return _from_entra_token(authorization.split(" ", 1)[1])
