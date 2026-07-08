"""SPARQL queries against Fuseki, flattened to OPA-friendly JSON."""

from __future__ import annotations

import logging
from typing import Any

from SPARQLWrapper import JSON, SPARQLWrapper

log = logging.getLogger(__name__)

# Strip the namespace prefix so OPA keys stay short. Fuseki returns full URIs.
PREFIX = "http://rebac.demo/"


def _strip(uri: str) -> str:
    return uri[len(PREFIX):] if uri.startswith(PREFIX) else uri


def _query(endpoint: str, q: str) -> list[dict[str, Any]]:
    sparql = SPARQLWrapper(endpoint)
    sparql.setQuery(q)
    sparql.setReturnFormat(JSON)
    result = sparql.queryAndConvert()
    return result["results"]["bindings"]


def fetch_graph(endpoint: str) -> dict[str, Any]:
    """Pull all authz-relevant facts from Fuseki and shape for OPA."""

    member_of_q = """
    PREFIX : <http://rebac.demo/>
    SELECT ?p ?team WHERE { ?p :memberOf ?team . }
    """
    clearance_q = """
    PREFIX : <http://rebac.demo/>
    SELECT ?p ?c WHERE { ?p :clearance ?c . }
    """
    owned_by_q = """
    PREFIX : <http://rebac.demo/>
    SELECT ?doc ?team WHERE { ?doc :ownedBy ?team . }
    """
    sensitivity_q = """
    PREFIX : <http://rebac.demo/>
    SELECT ?doc ?s WHERE { ?doc :sensitivity ?s . }
    """

    member_of: dict[str, dict[str, bool]] = {}
    for row in _query(endpoint, member_of_q):
        p = _strip(row["p"]["value"])
        t = _strip(row["team"]["value"])
        member_of.setdefault(p, {})[t] = True

    clearance: dict[str, int] = {}
    for row in _query(endpoint, clearance_q):
        clearance[_strip(row["p"]["value"])] = int(row["c"]["value"])

    owned_by: dict[str, str] = {}
    for row in _query(endpoint, owned_by_q):
        owned_by[_strip(row["doc"]["value"])] = _strip(row["team"]["value"])

    sensitivity: dict[str, int] = {}
    for row in _query(endpoint, sensitivity_q):
        sensitivity[_strip(row["doc"]["value"])] = int(row["s"]["value"])

    graph = {
        "member_of": member_of,
        "clearance": clearance,
        "owned_by": owned_by,
        "sensitivity": sensitivity,
    }
    log.info(
        "graph snapshot",
        extra={
            "principals": len(clearance),
            "documents": len(owned_by),
        },
    )
    return graph
