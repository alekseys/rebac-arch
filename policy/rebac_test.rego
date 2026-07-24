package rebac_test

import rego.v1
import data.rebac

# Fixtures mirroring data/relationships.ttl so policy tests run without Fuseki.
graph := {
	"member_of": {
		"alice":       {"vteam-atlas": true},
		"bob":         {"vteam-atlas": true, "vteam-orion": true},
		"carol":       {"vteam-orion": true},
		"sp-readonly": {"vteam-atlas": true},
	},
	"clearance": {
		"alice":        2,
		"bob":          3,
		"carol":        1,
		"sp-readonly":  1,
		"sp-admin":     3,
		"sp-outsider":  1,
	},
	"owned_by": {
		"doc-atlas-public":   "vteam-atlas",
		"doc-atlas-roadmap":  "vteam-atlas",
		"doc-atlas-budget":   "vteam-atlas",
		"doc-orion-charter":  "vteam-orion",
		"doc-orion-incident": "vteam-orion",
		"doc-ea-standards":    "department/D-10",
		"doc-ea-architecture": "department/D-10",
		"doc-finance-public":  "department/D-20",
		"doc-finance-budget":  "department/D-20",
	},
	"sensitivity": {
		"doc-atlas-public":   1,
		"doc-atlas-roadmap":  2,
		"doc-atlas-budget":   3,
		"doc-orion-charter":  2,
		"doc-orion-incident": 3,
		"doc-ea-standards":    2,
		"doc-ea-architecture": 3,
		"doc-finance-public":  1,
		"doc-finance-budget":  3,
	},
	"holds_position": {
		"alice": "position/P-1",
		"bob":   "position/P-2",
		"carol": "position/P-3",
	},
	"dept_of_position": {
		"position/P-1": "department/D-10",
		"position/P-2": "department/D-10",
		"position/P-3": "department/D-20",
	},
	"reports_to": {
		"position/P-2": "position/P-1",
		"position/P-3": "position/P-2",
	},
}

test_alice_reads_atlas_roadmap_allow if {
	rebac.allow with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-atlas-roadmap",
	} with data.graph as graph
}

test_alice_reads_atlas_budget_deny_clearance if {
	not rebac.allow with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-atlas-budget",
	} with data.graph as graph
}

test_bob_reads_atlas_budget_allow if {
	rebac.allow with input as {
		"principal": {"id": "bob", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-atlas-budget",
	} with data.graph as graph
}

test_sp_readonly_reads_atlas_roadmap_allow if {
	rebac.allow with input as {
		"principal": {"id": "sp-readonly", "roles": ["ReadOnly"], "clearance": 1},
		"action": "read",
		"resource": "doc-atlas-public",
	} with data.graph as graph
}

test_sp_readonly_writes_atlas_public_deny if {
	not rebac.allow with input as {
		"principal": {"id": "sp-readonly", "roles": ["ReadOnly"], "clearance": 1},
		"action": "write",
		"resource": "doc-atlas-public",
	} with data.graph as graph
}

test_sp_outsider_reads_any_deny if {
	not rebac.allow with input as {
		"principal": {"id": "sp-outsider", "roles": ["ReadOnly"], "clearance": 1},
		"action": "read",
		"resource": "doc-atlas-public",
	} with data.graph as graph
}

test_sp_admin_writes_any_allow_via_admin_role if {
	rebac.allow with input as {
		"principal": {"id": "sp-admin", "roles": ["Admin"], "clearance": 3},
		"action": "write",
		"resource": "doc-orion-incident",
	} with data.graph as graph
}

test_carol_reads_orion_incident_deny_clearance if {
	not rebac.allow with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 1},
		"action": "read",
		"resource": "doc-orion-incident",
	} with data.graph as graph
}

test_carol_reads_atlas_roadmap_deny_membership if {
	not rebac.allow with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 1},
		"action": "read",
		"resource": "doc-atlas-roadmap",
	} with data.graph as graph
}

# ---- reason-string tests ---------------------------------------------------

test_reason_admin_short_circuit if {
	rebac.reason == "allow: admin appRole" with input as {
		"principal": {"id": "sp-admin", "roles": ["Admin"], "clearance": 3},
		"action": "write",
		"resource": "doc-atlas-budget",
	} with data.graph as graph
}

test_reason_full_rebac_allow if {
	rebac.reason == "allow: member of owning v-team with sufficient clearance" with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-atlas-roadmap",
	} with data.graph as graph
}

test_reason_membership_deny if {
	rebac.reason == "deny: principal cannot reach the resource's owning group" with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 1},
		"action": "read",
		"resource": "doc-atlas-roadmap",
	} with data.graph as graph
}

test_reason_clearance_deny if {
	rebac.reason == "deny: principal clearance below resource sensitivity" with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-atlas-budget",
	} with data.graph as graph
}

# When BOTH membership and clearance fail, membership wins (checked first).
test_reason_membership_beats_clearance if {
	rebac.reason == "deny: principal cannot reach the resource's owning group" with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 1},
		"action": "read",
		"resource": "doc-atlas-budget",
	} with data.graph as graph
}

test_reason_action_gate_deny if {
	rebac.reason == "deny: write action requires the TeamMember role" with input as {
		"principal": {"id": "sp-readonly", "roles": ["ReadOnly"], "clearance": 1},
		"action": "write",
		"resource": "doc-atlas-public",
	} with data.graph as graph
}

# ---- org-hierarchy (department + reportsTo) tests --------------------------

# bob holds P-2; P-3 reports to P-2, so bob reaches D-20. clearance 3 >= 3.
test_bob_reads_finance_budget_allow_via_hierarchy if {
	rebac.allow with input as {
		"principal": {"id": "bob", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-finance-budget",
	} with data.graph as graph
}

# alice holds P-1 (top of chain) -> reaches D-20 via P-2 -> P-3. clearance 2 >= 1.
test_alice_reads_finance_public_allow_via_hierarchy if {
	rebac.allow with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-finance-public",
	} with data.graph as graph
}

# alice reaches D-20 but clearance 2 < sensitivity 3.
test_alice_reads_finance_budget_deny_clearance if {
	not rebac.allow with input as {
		"principal": {"id": "alice", "roles": ["TeamMember"], "clearance": 2},
		"action": "read",
		"resource": "doc-finance-budget",
	} with data.graph as graph
}

# bob holds P-2 in D-10 -> own department. clearance 3 >= 2.
test_bob_reads_ea_standards_allow_own_department if {
	rebac.allow with input as {
		"principal": {"id": "bob", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-ea-standards",
	} with data.graph as graph
}

# carol holds P-3 (D-20, no reports) -> cannot reach D-10.
test_carol_reads_ea_standards_deny_reach if {
	not rebac.allow with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-ea-standards",
	} with data.graph as graph
}

# carol reaches her own department D-20. clearance 1 >= 1.
test_carol_reads_finance_public_allow_own_department if {
	rebac.allow with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 1},
		"action": "read",
		"resource": "doc-finance-public",
	} with data.graph as graph
}

test_reason_hierarchy_allow if {
	rebac.reason == "allow: reachable via position hierarchy with sufficient clearance" with input as {
		"principal": {"id": "bob", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-finance-budget",
	} with data.graph as graph
}

test_reason_hierarchy_reach_deny if {
	rebac.reason == "deny: principal cannot reach the resource's owning group" with input as {
		"principal": {"id": "carol", "roles": ["TeamMember"], "clearance": 3},
		"action": "read",
		"resource": "doc-ea-standards",
	} with data.graph as graph
}

