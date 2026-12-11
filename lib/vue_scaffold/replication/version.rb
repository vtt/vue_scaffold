# Versions (§5): a bigint of 43 bits of milliseconds since 2025-01-01, 10 bits
# of counter and 10 bits of origin. Ruby's view of them, for the status page,
# logs and tests (the database makes them).
module VueScaffold
  module Replication
    module Version
      module_function

      def origin(version) = version.to_i & 0x3ff
      def counter(version) = (version.to_i >> 10) & 0x3ff
      def time(version) = Time.at((Schema::EPOCH_MS + (version.to_i >> 20)) / 1000.0).utc

      def inspect(version) = "#{time(version).strftime('%F %T.%L')}+#{counter(version)}@#{origin(version)}"
    end
  end
end
