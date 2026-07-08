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
	},
	"sensitivity": {
		"doc-atlas-public":   1,
		"doc-atlas-roadmap":  2,
		"doc-atlas-budget":   3,
		"doc-orion-charter":  2,
		"doc-orion-incident": 3,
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
	rebac.reason == "deny: principal is not a member of the resource's owning v-team" with input as {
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
	rebac.reason == "deny: principal is not a member of the resource's owning v-team" with input as {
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
