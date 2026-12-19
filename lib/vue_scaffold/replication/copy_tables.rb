# What a copy for a new or rejoining node leaves out (§12.2): the rows of the
# gem's tables that are history or the source node's own records, never what
# the node needs to converge. Plain Ruby: Capistrano's copies use it too
# (nodes.cap: pg_dump --exclude-table-data), Rails not loaded there.
#
# Left out:
# - vs_changes: the change log's rows (the bulk of a long keep). The copy's
#   data already holds them; whatever another node still lacks is in the
#   logs of the nodes that have it (join! marks the copy's history pruned:
#   never relayed from the new node);
# - vs_conflicts, vs_checks, vs_clock_log, vs_clock_events, vs_alerts,
#   vs_refusals, vs_peer_status: the source node's own records (its
#   conflicts, its consistency checks, its clock, its alerts, how its peers
#   answered it), not the new node's. join! clears them too, for a whole
#   copy (a database template, an older dump).
#
# Kept, what convergence needs: vs_positions (where the copy stands),
# vs_transactions (small: join! reads the copy's age and its source's head
# from it, then clears it), vs_tombstones (a row deleted before the copy
# stays deleted), vs_claims, vs_held and vs_staged/vs_staging (changes
# received and not yet applied: they carry their own values), vs_jobs (a
# replicated table), vs_nodes, vs_state, vs_tables.
module VueScaffold
  module Replication
    COPY_SKIP_DATA = %w[vs_changes vs_conflicts vs_checks vs_clock_log vs_clock_events vs_alerts vs_refusals vs_peer_status].freeze

    # "admin.vs_changes", ...: for pg_dump --exclude-table-data
    def self.copy_skip_data(schema = 'admin') = COPY_SKIP_DATA.map { |table| "#{schema}.#{table}" }
  end
end
