"""End-to-end ReBAC eval harness.

Drives the live API in `dev` auth mode via X-Principal-* headers. Run with:

    API_BASE=http://localhost:8080 pytest -v tests/

or against ACA:

    API_BASE=https://<your-app>.<region>.azurecontainerapps.io pytest -v tests/
"""

from __future__ import annotations

import os
from pathlib import Path

import httpx
import pytest
import yaml

API_BASE = os.environ.get("API_BASE", "http://localhost:8080").rstrip("/")
CASES = yaml.safe_load((Path(__file__).parent / "cases.yaml").read_text(encoding="utf-8"))


@pytest.fixture(scope="session")
def client() -> httpx.Client:
    with httpx.Client(base_url=API_BASE, timeout=10.0) as c:
        # Sanity check.
        r = c.get("/healthz")
        r.raise_for_status()
        yield c


def _headers(principal: dict) -> dict[str, str]:
    return {
        "X-Principal-Id":        principal["id"],
        "X-Principal-Roles":     ",".join(principal.get("roles", [])),
        "X-Principal-Clearance": str(principal.get("clearance", 1)),
    }


@pytest.mark.parametrize("case", CASES, ids=[c["name"] for c in CASES])
def test_authorize(client: httpx.Client, case: dict) -> None:
    r = client.post(
        "/authorize",
        headers=_headers(case["principal"]),
        json={"action": case["action"], "resource": case["resource"]},
    )
    r.raise_for_status()
    body = r.json()
    expected_allow = case["expected"] == "allow"
    assert body["allow"] is expected_allow, (
        f"case {case['name']}: expected {case['expected']}, got "
        f"allow={body['allow']} reason={body.get('reason')!r} "
        f"diagnostics={body.get('diagnostics')!r}"
    )
