# A new node's replication.yml, as a deploy writes it (nodes.cap): the stage
# file's (node, address, seeds, keep, password, :vs_replication_settings),
# then the settings of the node it's copied from that the stage file doesn't
# set (alerts, say), taken line for line from that node's own file: as
# written there, comments and ERB kept. Never its identity (node, address,
# seeds: the new node's own).
module VueScaffold
  module CapistranoReplicationYml
    OWN = %w[node address seeds].freeze

    module_function

    # text: the stage file's section (an env line, then its settings);
    # source: the source node's whole replication.yml (nil: none)
    def with_inherited(text, source, env)
      return text if source.to_s.strip.empty?
      set = settings(section(text, env)).keys
      inherited = settings(section(source, env)).reject { |key, _| OWN.include?(key) || set.include?(key) }
      return text if inherited.empty?
      lines = inherited.values.flatten
      "#{text.chomp}\n  # from the node it was copied from:\n#{lines.join("\n")}\n"
    end

    # the lines of the env's section (after its "env:" line, to the next top-level one)
    def section(text, env)
      lines = text.to_s.lines.map(&:chomp)
      start = lines.index { |line| line.match?(/\A#{Regexp.escape(env)}:\s*(#.*)?\z/) }
      return [] unless start
      lines[(start + 1)..].take_while { |line| line.empty? || line.match?(/\A\s/) || line.start_with?('#') }
    end

    # { key => its lines } for each setting of a section (a key at its first
    # indentation, with the more indented lines after it); comments between
    # settings are left out, blank lines too
    def settings(lines)
      indent = lines.filter_map { |line| line[/\A( +)[^\s#]/, 1]&.size }.min
      return {} unless indent
      current = nil
      lines.each_with_object({}) do |line, found|
        if (key = line[/\A {#{indent}}([^\s#:][^:]*):(\s|\z)/, 1])
          current = key.strip
          found[current] = [ line ]
        elsif current && line.match?(/\A {#{indent + 1},}\S/)
          found[current] << line
        elsif !line.strip.empty?
          current = nil
        end
      end
    end
  end
end
