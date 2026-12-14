# The soak's replicators are forked from a small process made at the start,
# not from the soak itself. The soak's process grows over hours (its threads,
# its proxies' buffers, Ruby's heap), and a replicator forked from it later
# inherited all of it: its GC then wrote to the inherited pages, so the
# kernel copied them, once per replicator (found: four replicators at
# 2.4 GB each after 12 hours, beside a soak process of 9 GB, the host
# swapping). Forked from this server they start as small as at the start,
# and restart as fast as before (a fork, no boot). In production the
# replicator is a process of its own anyway.
#
#   server = ForkServer.new                 # early: the soak still small
#   pid = server.start { ...the child's work... }  # (the block runs in the child)
#   ForkServer.alive?(pid); ForkServer.stop(pid)
#
# The block is sent as a Proc the server can't receive (it's another
# process): what the child runs is given as a job name and arguments
# (Marshal) and the server runs `ForkServer.jobs[name].call(*args)`.
class ForkServer
  def self.jobs = (@jobs ||= {})

  # what a child may run: registered before the server forks (it has them)
  def self.job(name, &block) = jobs[name] = block

  def initialize
    @requests_r, @requests_w = IO.pipe
    @replies_r, @replies_w = IO.pipe
    @lock = Mutex.new
    owner = Process.pid
    @pid = fork do
      @requests_w.close
      @replies_r.close
      serve(owner)
    end
    @requests_r.close
    @replies_w.close
  end

  # a child running job `name` with `args`: its pid
  def start(name, *args)
    @lock.synchronize do
      Marshal.dump([ name, args ], @requests_w)
      @requests_w.flush
      Marshal.load(@replies_r)
    end
  end

  def close
    @requests_w.close rescue nil
    Process.kill('TERM', @pid) rescue nil
    Process.wait(@pid) rescue nil
  end

  # running (not a zombie: the server reaps its children at once)
  def self.alive?(pid)
    return false unless pid
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split(') ').last.split(' ').first != 'Z'
  rescue Errno::ESRCH, Errno::ENOENT, Errno::EPERM
    false
  end

  # killed, and gone before this returns (a restart never overlaps it)
  def self.stop(pid, wait: 10)
    return unless pid
    Process.kill('KILL', pid) rescue nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
    sleep 0.05 while alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
  end

  private

  def serve(owner)
    children = []
    Thread.new { loop { Process.wait(-1) rescue sleep(0.2) } } # (children reaped at once: no zombies)
    Thread.new do # (the soak gone: so are this and its children)
      loop do
        if Process.ppid != owner
          children.each { |pid| Process.kill('KILL', pid) rescue nil }
          exit!(0)
        end
        sleep 1
      end
    end
    server = Process.pid
    loop do
      name, args = Marshal.load(@requests_r)
      pid = fork do
        @requests_r.close
        @replies_w.close
        Thread.new { loop { exit!(0) if Process.ppid != server; sleep 1 } }
        ForkServer.jobs.fetch(name).call(*args)
      ensure
        exit!(0)
      end
      children << pid
      Marshal.dump(pid, @replies_w)
      @replies_w.flush
    end
  rescue EOFError, IOError
    children.each { |pid| Process.kill('KILL', pid) rescue nil }
    exit!(0)
  end
end
