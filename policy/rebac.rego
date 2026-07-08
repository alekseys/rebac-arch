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
default reason := "deny: no rule matched"

# Admin appRole short-circuits everything (escape hatch / break-glass).
allow if "Admin" in input.principal.roles

reason := "allow: admin appRole" if {
	"Admin" in input.principal.roles
}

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

reason := "allow: member of owning v-team with sufficient clearance" if {
	not "Admin" in input.principal.roles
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
