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
#   data.graph.member_of[<principal>][<group>]  = true      # v-team membership
#   data.graph.clearance[<principal>]            = <int>
#   data.graph.owned_by[<resource>]              = <group>   # v-team OR department
#   data.graph.sensitivity[<resource>]           = <int>
#   # org hierarchy bridged in from the Itron EKG:
#   data.graph.holds_position[<principal>]       = <position>
#   data.graph.dept_of_position[<position>]      = <department>
#   data.graph.reports_to[<position>]            = <manager-position>

package rebac

import rego.v1

default allow := false

# Admin appRole short-circuits everything (escape hatch / break-glass).
allow if "Admin" in input.principal.roles

# Standard ReBAC + sensitivity check. The principal can reach the resource's
# owning group (either direct v-team/department membership, or via the position
# reporting hierarchy), has sufficient clearance, and the action is permitted.
allow if {
	group_access
	input.principal.clearance >= data.graph.sensitivity[input.resource]
	allowed_action
}

# --- owning group + the two ways a principal can reach it -------------------

owner := data.graph.owned_by[input.resource]

# (a) Direct membership in the owning v-team.
group_access if data.graph.member_of[input.principal.id][owner]

# (b) The owning group is a department reachable from the principal's position:
#     their own department, or the department of any position that
#     (transitively) reports up to them.
group_access if {
	some pos in scope_positions
	data.graph.dept_of_position[pos] == owner
}

# The principal's own position.
own_position := data.graph.holds_position[input.principal.id]

# Positions within the principal's management scope: their own position plus
# every position that transitively reports to it. graph.reachable avoids the
# recursion that Rego disallows.
scope_positions contains own_position

scope_positions contains pos if {
	some pos in graph.reachable(subordinates, {own_position})
}

# Every position referenced anywhere in the org graph.
all_positions contains p if { some p, _ in data.graph.reports_to }
all_positions contains p if { some _, p in data.graph.reports_to }
all_positions contains p if { some _, p in data.graph.holds_position }

# Adjacency for graph.reachable: manager position -> set of direct reports.
# Every position is a key (leaves map to an empty set) because graph.reachable
# only returns nodes that appear as keys in the graph.
subordinates[node] := {sub |
	some sub, mgr in data.graph.reports_to
	mgr == node
} if {
	some node in all_positions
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
# fundamental the failure is (reachability > clearance > action gate).
reason := "allow: admin appRole" if {
	"Admin" in input.principal.roles
} else := "allow: member of owning v-team with sufficient clearance" if {
	data.graph.member_of[input.principal.id][owner]
	input.principal.clearance >= data.graph.sensitivity[input.resource]
	allowed_action
} else := "allow: reachable via position hierarchy with sufficient clearance" if {
	some pos in scope_positions
	data.graph.dept_of_position[pos] == owner
	input.principal.clearance >= data.graph.sensitivity[input.resource]
	allowed_action
} else := "deny: principal cannot reach the resource's owning group" if {
	not group_access
} else := "deny: principal clearance below resource sensitivity" if {
	input.principal.clearance < data.graph.sensitivity[input.resource]
} else := "deny: write action requires the TeamMember role" if {
	input.action == "write"
	not "TeamMember" in input.principal.roles
} else := "deny: no rule matched"

# Diagnostic facts surfaced in the decision payload for debugging.
diagnostics := {
	"principal_teams":      teams_for_principal,
	"principal_position":   object.get(data.graph.holds_position, input.principal.id, null),
	"reachable_departments": reachable_departments,
	"owning_group":         data.graph.owned_by[input.resource],
	"resource_sensitivity": data.graph.sensitivity[input.resource],
	"principal_clearance":  input.principal.clearance,
}

teams_for_principal := {team |
	data.graph.member_of[input.principal.id][team]
}

reachable_departments := {dept |
	some pos in scope_positions
	dept := data.graph.dept_of_position[pos]
}
