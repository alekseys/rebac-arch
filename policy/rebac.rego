# ReBAC policy for the demonstrator slice.
#
# input shape:
#   {
#     "principal": { "id": "alice", "roles": ["TeamMember"], "clearance": 2 },
#     "action":    "read" | "write",
#     "resource":  "doc-atlas-roadmap"
#   }
#
# data shape (loaded from Fuseki by the PEP at startup and on a timer):
#   data.graph.member_of[<principal>][<team>] = true
#   data.graph.clearance[<principal>]         = <int>
#   data.graph.owned_by[<resource>]           = <team>
#   data.graph.sensitivity[<resource>]        = <int>

package rebac

import rego.v1

default allow := false

# Admin appRole short-circuits everything (escape hatch / break-glass).
allow if "Admin" in input.principal.roles

# Standard ReBAC + sensitivity check:
#   1. The resource is owned by some v-team T.
#   2. The principal is a member of T.
#   3. The principal's clearance >= the resource's sensitivity.
allow if {
	some team
	data.graph.owned_by[input.resource] == team
	data.graph.member_of[input.principal.id][team]
	input.principal.clearance >= data.graph.sensitivity[input.resource]
	allowed_action
}

# Action gate: only TeamMember (or Admin) may write; anyone with read intent passes.
allowed_action if input.action == "read"
allowed_action if {
	input.action == "write"
	"TeamMember" in input.principal.roles
}

# Ordered explanation. First matching branch wins.
# The allow branches mirror the allow rules above; the deny branches
# diagnose which specific precondition failed, prioritized by how
# fundamental the failure is (membership > clearance > action gate).
reason := "allow: admin appRole" if {
	"Admin" in input.principal.roles
} else := "allow: member of owning v-team with sufficient clearance" if {
	some team
	data.graph.owned_by[input.resource] == team
	data.graph.member_of[input.principal.id][team]
	input.principal.clearance >= data.graph.sensitivity[input.resource]
	allowed_action
} else := "deny: principal is not a member of the resource's owning v-team" if {
	owner := data.graph.owned_by[input.resource]
	not data.graph.member_of[input.principal.id][owner]
} else := "deny: principal clearance below resource sensitivity" if {
	input.principal.clearance < data.graph.sensitivity[input.resource]
} else := "deny: write action requires the TeamMember role" if {
	input.action == "write"
	not "TeamMember" in input.principal.roles
} else := "deny: no rule matched"

# Diagnostic facts surfaced in the decision payload for debugging.
diagnostics := {
	"principal_teams":     teams_for_principal,
	"owning_team":         data.graph.owned_by[input.resource],
	"resource_sensitivity": data.graph.sensitivity[input.resource],
	"principal_clearance": input.principal.clearance,
}

teams_for_principal := {team |
	data.graph.member_of[input.principal.id][team]
}
