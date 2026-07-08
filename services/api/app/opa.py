"""Thin wrapper around the OPA REST API."""

from __future__ import annotations

import logging
from pathlib import Path
from typing import Any

import httpx

log = logging.getLogger(__name__)


class OpaClient:
    def __init__(self, base_url: str) -> None:
        self.base_url = base_url.rstrip("/")
        self._client = httpx.AsyncClient(timeout=5.0)

    async def aclose(self) -> None:
        await self._client.aclose()

    async def upload_policy(self, policy_id: str, policy_path: str) -> None:
        text = Path(policy_path).read_text(encoding="utf-8")
        r = await self._client.put(
            f"{self.base_url}/v1/policies/{policy_id}",
            content=text,
            headers={"Content-Type": "text/plain"},
        )
        r.raise_for_status()
        log.info("policy uploaded", extra={"policy_id": policy_id, "bytes": len(text)})

    async def upload_data(self, path: str, data: Any) -> None:
        r = await self._client.put(
            f"{self.base_url}/v1/data/{path.strip('/')}",
            json=data,
        )
        r.raise_for_status()
        log.info("data uploaded", extra={"path": path})

    async def evaluate(self, query: str, input_doc: dict[str, Any]) -> dict[str, Any]:
        r = await self._client.post(
            f"{self.base_url}/v1/data/{query.strip('/')}",
            json={"input": input_doc},
        )
        r.raise_for_status()
        return r.json().get("result", {})

    async def health(self) -> bool:
        try:
            r = await self._client.get(f"{self.base_url}/health")
            return r.status_code == 200
        except httpx.HTTPError:
            return False
