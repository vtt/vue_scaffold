# What replication does differently for some tables (§4, §9, §10), declared
# in the app's code, not in each node's replication.yml: they're facts about
# the code (a table written in bulk, a counter a trigger keeps), the same on
# every node, committed and deployed with it. Attaching (prepare!) reads
# them; nodes running the same code agree (the consistency check compares).
#
# On a model:
#   class Email::Folder < ApplicationRecord
#     vs_local_columns :total_count, :unread_count  # each node its own (kept by triggers)
#   end
#   class O365::UserLicense < ApplicationRecord
#     vs_unique_after_the_fact :index_user_licenses_on_user_id_and_license_id  # bulk-written: not claimed (§10)
#   end
#   class Event < ApplicationRecord
#     vs_column_group :starts_on, :ends_on  # won or lost together (§9.2)
#     vs_jsonb_whole :layout                # one value, not merged by key (§9.3)
#     vs_quiet_columns :touched_at          # differing alone: no conflict (§9.7; updated_at, lock_version always)
#     vs_quiet_when_set :closed_at          # differing alone: no conflict while both sides have a value (one
#                                           # NULL, the other set: one closed it, one didn't: a conflict)
#   end
#   class NodeCache < ApplicationRecord
#     vs_local_table                        # not replicated
#   end
#
# A table without a model (an initializer):
#   VueScaffold::Replication::Declarations.declare('app.links', unique_after_the_fact: %w[app.index_links_on_a_and_b])
#
# Index names: bare (the table's schema) or "schema.index". Every name is
# checked against the database (verify): attaching refuses a declaration
# that names nothing (a typo, an index renamed by a migration).
module VueScaffold
  module Replication
    module Declarations
      LISTS = %i[local_columns unique_after_the_fact column_groups jsonb_whole quiet_columns quiet_when_set].freeze

      # The macros (ActiveRecord::Base)
      module Macros
        def vs_local_table = vs_replication_declaration[:local] = true
        def vs_local_columns(*columns) = (vs_replication_declaration[:local_columns] |= columns.flatten.map(&:to_s))
        def vs_unique_after_the_fact(*indexes) = (vs_replication_declaration[:unique_after_the_fact] |= indexes.flatten.map(&:to_s))
        def vs_column_group(*columns) = (vs_replication_declaration[:column_groups] << columns.flatten.map(&:to_s))
        def vs_jsonb_whole(*columns) = (vs_replication_declaration[:jsonb_whole] |= columns.flatten.map(&:to_s))
        def vs_quiet_columns(*columns) = (vs_replication_declaration[:quiet_columns] |= columns.flatten.map(&:to_s))
        def vs_quiet_when_set(*columns) = (vs_replication_declaration[:quiet_when_set] |= columns.flatten.map(&:to_s))

        # this class's own (its table resolved when they're read: table_name may be set after)
        def vs_replication_declaration
          @vs_replication_declaration ||= { local: false, local_columns: [], unique_after_the_fact: [], column_groups: [], jsonb_whole: [], quiet_columns: [], quiet_when_set: [] }
        end

        def vs_replication_declared? = instance_variable_defined?(:@vs_replication_declaration)
      end

      module_function

      # declared without a model (the gem's own, an app's initializer)
      def declare(table, local: false, local_columns: [], unique_after_the_fact: [], column_groups: [], jsonb_whole: [], quiet_columns: [], quiet_when_set: [])
        entry = (registry[table.to_s] ||= { local: false, local_columns: [], unique_after_the_fact: [], column_groups: [], jsonb_whole: [], quiet_columns: [], quiet_when_set: [] })
        entry[:local] ||= local
        entry[:local_columns] |= Array(local_columns).map(&:to_s)
        entry[:unique_after_the_fact] |= Array(unique_after_the_fact).map(&:to_s)
        entry[:column_groups] += Array(column_groups).map { |g| Array(g).map(&:to_s) }
        entry[:jsonb_whole] |= Array(jsonb_whole).map(&:to_s)
        entry[:quiet_columns] |= Array(quiet_columns).map(&:to_s)
        entry[:quiet_when_set] |= Array(quiet_when_set).map(&:to_s)
        entry
      end

      def registry = (@registry ||= {})

      # (tests) forgets what was declared without a model, the gem's own kept
      def reset!
        @registry = {}
        gem_own!
      end

      # The gem's tables: written per request or per sign-in, where a claim
      # across the cluster would cost each a round trip and a duplicate just
      # merges (a session id, a device's token, a passkey's id are random).
      def gem_own!
        @gem_own = [ "#{SCHEMA}.sessions", "#{SCHEMA}.trusted_devices", "#{SCHEMA}.passkeys", "#{SCHEMA}.translations",
                     "#{SCHEMA}.alerts", "#{SCHEMA}.alert_checks" ]
        # app alerts (docs/design/app-alerts.md): a re-raise touches raised_at
        # alone; two nodes clearing or emailing one alert at once each stamp
        # cleared_at / notified_at (both set: the same clear, no conflict; one
        # NULL: one reopened or didn't email: a conflict); when each check
        # last ran is each node's own
        declare("#{SCHEMA}.alerts", quiet_columns: %w[raised_at], quiet_when_set: %w[cleared_at notified_at])
        declare("#{SCHEMA}.alert_checks", local: true)
        declare("#{SCHEMA}.sessions", unique_after_the_fact: %w[index_sessions_on_session_id])
        declare("#{SCHEMA}.trusted_devices", unique_after_the_fact: %w[index_trusted_devices_on_token_digest])
        declare("#{SCHEMA}.passkeys", unique_after_the_fact: %w[index_passkeys_on_external_id])
        declare("#{SCHEMA}.translations", unique_after_the_fact: %w[index_translations_on_code_and_key])
      end

      # Everything declared: { "schema.table" => {local:, local_columns:, unique_after_the_fact: ["schema.index"], column_groups:, jsonb_whole:} }.
      # Loads the app's models first (the macros run as each is loaded).
      def all
        load_models!
        merged = registry.transform_values { |entry| entry.transform_values { |v| v.is_a?(Array) ? v.map(&:dup) : v } }
        ActiveRecord::Base.descendants.each do |model|
          next if model.abstract_class? || !model.vs_replication_declared?
          table = qualified(model.table_name)
          entry = model.vs_replication_declaration
          target = (merged[table] ||= { local: false, local_columns: [], unique_after_the_fact: [], column_groups: [], jsonb_whole: [], quiet_columns: [], quiet_when_set: [] })
          target[:local] ||= entry[:local]
          target[:local_columns] |= entry[:local_columns]
          target[:unique_after_the_fact] |= entry[:unique_after_the_fact]
          target[:column_groups] += entry[:column_groups] - target[:column_groups]
          target[:jsonb_whole] |= entry[:jsonb_whole]
          target[:quiet_columns] |= entry[:quiet_columns]
          target[:quiet_when_set] |= entry[:quiet_when_set]
        end
        merged.each { |table, entry| entry[:unique_after_the_fact] = entry[:unique_after_the_fact].map { |ix| index_name(table, ix) }.uniq }
        merged
      end

      # As attach_all! takes them
      def lists
        d = all
        { local: d.select { |_, e| e[:local] }.keys.sort,
          local_columns: d.transform_values { |e| e[:local_columns] }.reject { |_, v| v.empty? },
          unique_opt_out: d.transform_values { |e| e[:unique_after_the_fact] }.reject { |_, v| v.empty? },
          column_groups: d.transform_values { |e| e[:column_groups] }.reject { |_, v| v.empty? },
          jsonb_whole: d.transform_values { |e| e[:jsonb_whole] }.reject { |_, v| v.empty? },
          quiet_columns: d.transform_values { |e| e[:quiet_columns] }.reject { |_, v| v.empty? },
          quiet_when_set: d.transform_values { |e| e[:quiet_when_set] }.reject { |_, v| v.empty? } }
      end

      # What's declared that the database doesn't have: ["o365.users: no unique index o365.index_users_on_x", ...]
      def verify(conn, declared = all)
        declared.flat_map do |table, entry|
          unless conn.select_value("SELECT to_regclass(#{conn.quote(table)})::text")
            next [] if @gem_own&.include?(table) # (the gem's own: an app may have none, e.g. sessions in cookies)
            next [ "#{table}: no such table (declared #{described(entry)})" ]
          end
          columns = conn.select_rows("SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped").to_h
          uniques = Uniques.indexes(conn, table).map(&:name)
          errors = []
          entry[:local_columns].each { |c| errors << "#{table}: vs_local_columns names #{c}, not a column of it" unless columns.key?(c) }
          entry[:unique_after_the_fact].each { |ix| errors << "#{table}: vs_unique_after_the_fact names #{ix}, not a unique index of it (#{uniques.join(', ').presence || 'it has none'})" unless uniques.include?(ix) }
          entry[:column_groups].flatten.each { |c| errors << "#{table}: vs_column_group names #{c}, not a column of it" unless columns.key?(c) }
          entry[:jsonb_whole].each { |c| errors << "#{table}: vs_jsonb_whole names #{c}, not a jsonb column of it" unless columns[c] == 'jsonb' }
          entry[:quiet_columns].each { |c| errors << "#{table}: vs_quiet_columns names #{c}, not a column of it" unless columns.key?(c) }
          entry[:quiet_when_set].each { |c| errors << "#{table}: vs_quiet_when_set names #{c}, not a column of it" unless columns.key?(c) }
          errors
        end
      end

      def verify!(conn)
        errors = verify(conn)
        raise ArgumentError, "replication declarations that name nothing in the database:\n  #{errors.join("\n  ")}" if errors.any?
      end

      def qualified(table) = table.to_s.include?('.') ? table.to_s : "public.#{table}"
      def index_name(table, index) = index.include?('.') ? index : "#{table.split('.').first}.#{index}"

      def described(entry) = LISTS.select { |l| entry[l].any? }.push(*('local' if entry[:local])).join(', ')

      def load_models!
        return unless defined?(Rails) && Rails.application
        Rails.application.eager_load! unless Rails.application.config.eager_load
      end
    end
  end
end

VueScaffold::Replication::Declarations.gem_own!
