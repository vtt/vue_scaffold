require 'json'
require 'fileutils'

# Golden-file assertions for scaffold output. Values that legitimately change
# between runs (UUIDs, timestamps, password digests) are replaced with stable
# placeholders; UUIDs are numbered by first appearance so references between
# fields stay checkable.
#
#   SNAPSHOT_UPDATE=1 bin/test          # (re)record snapshots after an intended change
module Snapshot
  DIR = Pathname.new(File.expand_path('../snapshots', __dir__))
  UUID = /\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  ISO_TIME = /\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?: ?(?:[+-]\d{2}:?\d{2}|Z|UTC))?/
  RFC_TIME = /\b(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}(?::\d{2})? [+-]\d{4}/
  BCRYPT = /\$2[aby]\$\d{2}\$[.\/A-Za-z0-9]{53}/
  HEX_KEY = /\b\h{64}\b/ # a generated key (serialization_encryption_key)
  SESSION_ID = /\b2::[0-9a-f]{64}\b/ # hashed private session id

  def assert_snapshot(name, data)
    actual = JSON.pretty_generate(Snapshot.normalize(data)) + "\n"
    file = DIR.join("#{name}.json")
    if ENV['SNAPSHOT_UPDATE']
      FileUtils.mkdir_p(file.dirname)
      File.write(file, actual)
      pass
    else
      assert file.exist?, "Missing snapshot #{file} (record it with SNAPSHOT_UPDATE=1)"
      assert_equal File.read(file), actual, "Snapshot #{name} differs (re-record with SNAPSHOT_UPDATE=1 only if the change is intended)"
    end
  end

  def self.normalize(data)
    ids = {}
    walk(data, ids)
  end

  def self.walk(value, ids)
    case value
    when Hash then value.each_with_object({}) { |(k, v), h| h[walk_string(k.to_s, ids)] = walk(v, ids) }
    when Array then value.map { |v| walk(v, ids) }
    when String then walk_string(value, ids)
    else value
    end
  end

  def self.walk_string(str, ids)
    str.gsub(UUID) { |u| "<uuid:#{ids[u.downcase] ||= ids.size + 1}>" }
       .gsub(ISO_TIME, '<time>')
       .gsub(RFC_TIME, '<time>')
       .gsub(BCRYPT, '<bcrypt>')
       .gsub(SESSION_ID, '<session_id>')
       .gsub(HEX_KEY, '<hex_key>')
  end
end
