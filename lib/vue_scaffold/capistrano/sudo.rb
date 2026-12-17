# Root commands for Capistrano tasks: sudo -S with our own prompt (sudo's own
# differs: sudo-rs, Ubuntu 25.10 on, says "[sudo: authenticate] Password:"),
# answered with the deploy user's password, never on a command line or in a
# log. Asked once per run (or VS_SUDO_PASSWORD) and tried on every server; one
# a server refuses is asked again, naming the server (sudo gives three tries),
# then kept for it. A sudo that asks nothing (NOPASSWD) is never answered.
# The servers run at once: one question at a time.
#
#   execute :sudo, *VueScaffold::CapistranoSudo.args('apt-get -y install wireguard')
#   capture :sudo, *VueScaffold::CapistranoSudo.args('wg pubkey < /etc/wireguard/private.key')
#   execute :sudo, *VueScaffold::CapistranoSudo.args('psql -Atc ...', user: 'postgres', shell: false)
require 'shellwords'

module VueScaffold
  module CapistranoSudo
    PROMPT = '[vs sudo] password: '
    LOCK = Mutex.new
    PASSWORDS = {} # server => the password it took
    REFUSED = Hash.new { |h, k| h[k] = [] } # server => the ones it refused

    module_function

    # sudo's arguments after :sudo, the handler last. shell: false: command
    # given as is (already escaped), not through sh -c.
    def args(command, user: nil, shell: true)
      [ '-S', '-p', Shellwords.escape(PROMPT), *([ '-u', user ] if user),
        *(shell ? [ 'sh', '-c', Shellwords.escape(command) ] : [ command ]),
        { interaction_handler: Answer.new } ]
    end

    # the password for server (refused: the one it just refused)
    def password(server, refused = nil)
      LOCK.synchronize do
        if refused
          REFUSED[server] << refused
          PASSWORDS.delete(server)
        end
        PASSWORDS[server] ||= ([ *PASSWORDS.values, ENV['VS_SUDO_PASSWORD'] ].compact.uniq - REFUSED[server]).first || ask(server, refused)
      end
    end

    def ask(server, refused)
      require 'io/console'
      $stderr.print(refused ? "#{server} refused it: sudo password for the deploy user there: " : 'sudo password for the deploy user: ')
      $stdin.noecho(&:gets).to_s.chomp.tap { $stderr.puts }
    end

    # one per command: answers its prompt, again (asking anew) if sudo asks again
    class Answer
      def on_data(command, _stream, data, channel)
        return unless data.to_s.include?(PROMPT)
        @sent = CapistranoSudo.password(command.host.hostname, @sent)
        answer = "#{@sent}\n"
        channel.respond_to?(:send_data) ? channel.send_data(answer) : channel.write(answer) # (an SSH channel; locally, a pipe)
      end
    end
  end
end
