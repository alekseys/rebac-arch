"""SPARQL queries against Fuseki, flattened to OPA-friendly JSON."""

from __future__ import annotations

import logging
from typing import Any

from SPARQLWrapper import JSON, SPARQLWrapper

log = logging.getLogger(__name__)

# Strip the namespace prefix so OPA keys stay short. Fuseki returns full URIs.
PREFIX = "http://rebac.demo/"
# Itron EKG URIs are shortened to their path suffix, e.g.
# ".../department/D-10" -> "department/D-10", ".../position/P-1" -> "position/P-1".
EKG_PREFIX = "https://ontology.itron.com/ekg/"

# Fail fast if Fuseki is slow/unreachable instead of blocking the worker thread.
QUERY_TIMEOUT_SECONDS = 10


def _strip(uri: str) -> str:
    if uri.startswith(PREFIX):
        return uri[len(PREFIX):]
    if uri.startswith(EKG_PREFIX):
        return uri[len(EKG_PREFIX):]
    return uri


def _query(endpoint: str, q: str) -> list[dict[str, Any]]:
    sparql = SPARQLWrapper(endpoint)
    sparql.setTimeout(QUERY_TIMEOUT_SECONDS)
    sparql.setQuery(q)
    sparql.setReturnFormat(JSON)
    result = sparql.queryAndConvert()
    return result["results"]["bindings"]


_REBAC = "PREFIX : <http://rebac.demo/>"
_EKG = "PREFIX ekg: <https://ontology.itron.com/ekg/>"


def _select(prefixes: str, projection: str, pattern: str, graph_uri: str) -> str:
    """Build a SELECT, scoping the pattern to a named graph when configured."""
    body = f"GRAPH <{graph_uri}> {{ {pattern} }}" if graph_uri else pattern
    return f"{prefixes}\nSELECT {projection} WHERE {{ {body} }}"


def fetch_graph(endpoint: str, graph_uri: str = "") -> dict[str, Any]:
    """Pull all authz-relevant facts from Fuseki and shape for OPA.

    When ``graph_uri`` is set, every query is scoped to that named graph (for a
    multi-tenant dataset); otherwise the dataset's default graph is used.
    """

    member_of_q = _select(_REBAC, "?p ?team", "?p :memberOf ?team .", graph_uri)
    clearance_q = _select(_REBAC, "?p ?c", "?p :clearance ?c .", graph_uri)
    owned_by_q = _select(_REBAC, "?doc ?team", "?doc :ownedBy ?team .", graph_uri)
    sensitivity_q = _select(_REBAC, "?doc ?s", "?doc :sensitivity ?s .", graph_uri)

    # Org-hierarchy facts bridged in from the Itron EKG (data/itron-ekg.ttl).
    holds_position_q = _select(_REBAC, "?p ?pos", "?p :holdsPosition ?pos .", graph_uri)
    dept_of_position_q = _select(_EKG, "?pos ?dept", "?pos ekg:belongsToDepartment ?dept .", graph_uri)
    reports_to_q = _select(_EKG, "?pos ?mgr", "?pos ekg:reportsTo ?mgr .", graph_uri)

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

    holds_position: dict[str, str] = {}
    for row in _query(endpoint, holds_position_q):
        holds_position[_strip(row["p"]["value"])] = _strip(row["pos"]["value"])

    dept_of_position: dict[str, str] = {}
    for row in _query(endpoint, dept_of_position_q):
        dept_of_position[_strip(row["pos"]["value"])] = _strip(row["dept"]["value"])

    reports_to: dict[str, str] = {}
    for row in _query(endpoint, reports_to_q):
        reports_to[_strip(row["pos"]["value"])] = _strip(row["mgr"]["value"])

    graph = {
        "member_of": member_of,
        "clearance": clearance,
        "owned_by": owned_by,
        "sensitivity": sensitivity,
        "holds_position": holds_position,
        "dept_of_position": dept_of_position,
        "reports_to": reports_to,
    }
    log.info(
        "graph snapshot",
        extra={
            "principals": len(clearance),
            "documents": len(owned_by),
            "positions": len(dept_of_position),
        },
    )
    return graph
