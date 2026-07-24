"""Runtime settings sourced from environment variables."""

from __future__ import annotations

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    # Upstream services.
    fuseki_url: str = Field(default="http://localhost:3030/ds/sparql")
    # Named graph to query for authz facts. Empty => the dataset's default
    # graph. Set to a graph URI for a multi-tenant dataset where each tenant's
    # triples live in their own named graph.
    fuseki_graph: str = Field(default="")
    opa_url: str = Field(default="http://localhost:8181")

    # Policy + graph refresh.
    policy_path: str = Field(default="/policy/rebac.rego")
    refresh_seconds: int = Field(default=30)

    # Entra ID JWT validation. When `auth_mode == "dev"` the API trusts
    # the `X-Principal-*` headers and skips JWT validation entirely.
    auth_mode: str = Field(default="dev")  # "dev" | "entra"
    tenant_id: str = Field(default="")
    api_audience: str = Field(default="")

    # Maps Entra `oid` claim -> TTL principal id.
    # Format: "oid1=alice;oid2=bob;...".
    oid_map: str = Field(default="")

    # Shared secret injected by APIM. When set, all routes except /healthz
    # require an `X-Gateway-Secret` header that matches this value. Prevents
    # callers from bypassing APIM by hitting the raw ACA FQDN.
    gateway_secret: str = Field(default="")

    def oid_lookup(self) -> dict[str, str]:
        mapping: dict[str, str] = {}
        for pair in self.oid_map.split(";"):
            if "=" in pair:
                k, v = pair.split("=", 1)
                mapping[k.strip()] = v.strip()
        return mapping


settings = Settings()
