require "signal"

module ServerX
  # Master process: launches N worker processes, each binding with
  # SO_REUSEPORT (the kernel load-balances), supervises and restarts dead
  # children. On SIGTERM/SIGINT it forwards the signal, waits for the workers
  # to drain their in-flight requests (up to `shutdown_timeout`), then kills
  # stragglers and exits 0 — the nginx master model.
  #
  # A worker is this very program re-executed with its original command line
  # and `SERVERX_WORKER=1` in the environment, so it rebuilds the same
  # `Config` and `ServerX.run` routes it to `run_worker` instead of starting
  # another master. Nothing is shared between master and workers anyway (the
  # socket is bound by each worker), so `Process.new` replaces `Process.fork`,
  # which was deprecated in 0.35.0 and removed in Crystal 1.22. The cluster
  # works in multithreaded and `-Dwithout_mt` builds alike.
  #
  # Liveness is tracked with one blocking `Process#wait` monitor fiber per
  # child. (The Crystal runtime reaps all children itself via SIGCHLD +
  # `waitpid(-1, WNOHANG)`, so polling `waitpid`/`#exists?` from the master
  # cannot see a dead child — zombies never surface.)
  module Cluster
    # Environment variable marking a worker process (set by the master).
    WORKER_ENV = "SERVERX_WORKER"

    # The command line this program was started with, captured at require
    # time: `OptionParser.parse` deletes the flags it handled from `ARGV`, so
    # by the time `Cluster.run` executes only positional arguments are left.
    # Workers are re-executed with exactly these arguments.
    ORIGINAL_ARGV = ARGV.dup

    # Whether the current process was started by a cluster master.
    def self.worker? : Bool
      ENV.has_key?(WORKER_ENV)
    end

    def self.run(workers : Int32,
                 shutdown_timeout : Time::Span = 15.seconds) : Nil
      supervisor = Supervisor.new(shutdown_timeout)
      supervisor.start(workers)

      shutdown = ->do
        supervisor.shutdown
        exit 0
      end
      Signal::INT.trap { shutdown.call }
      Signal::TERM.trap { shutdown.call }

      # The supervisor monitors do the work; park the master.
      loop do
        sleep 1.hour
      end
    end

    # Spawns the workers, watches each with a blocking `Process#wait` monitor
    # fiber and restarts the dead ones until shutdown. (The Crystal runtime
    # reaps all children itself via SIGCHLD + `waitpid(-1, WNOHANG)`, so
    # polling `waitpid`/`#exists?` from the master cannot see a dead child —
    # zombies never surface.)
    private class Supervisor
      def initialize(@shutdown_timeout : Time::Span = 15.seconds)
        @mutex = Mutex.new
        @children = Array(Process).new
        @shutting_down = false
      end

      def start(count : Int32) : Nil
        count.times { spawn_monitor(spawn_worker) }
      end

      def shutdown : Nil
        @mutex.synchronize { @shutting_down = true }
        @mutex.synchronize { @children.dup }.each do |c|
          c.terminate rescue nil # SIGTERM: workers drain and exit
        end
        deadline = Time.monotonic + @shutdown_timeout
        until @mutex.synchronize { @children.all? { |c| c.terminated? rescue true } }
          break if Time.monotonic >= deadline
          sleep 100.milliseconds
        end
        @mutex.synchronize { @children.dup }.each do |c|
          c.terminate(graceful: false) rescue nil
        end
      end

      # Re-executes this program as a worker: the original command line, same
      # config, `SERVERX_WORKER=1` so `ServerX.run` skips the master role.
      private def spawn_worker : Process
        program = Process.executable_path || PROGRAM_NAME
        Process.new([program] + ORIGINAL_ARGV, env: {WORKER_ENV => "1"}, output: :inherit, error: :inherit)
      end

      private def spawn_monitor(child : Process) : Nil
        child = @mutex.synchronize { @children << child; child }
        spawn do
          begin
            child.wait
          rescue
            next
          end
          replacement = @mutex.synchronize do
            next nil if @shutting_down
            spawn_worker
          end
          if replacement
            STDERR.puts "worker pid=#{child.pid} died, restarted"
            spawn_monitor(replacement)
          end
        end
      end
    end

    # Prints cumulative totals plus per-window deltas. `gc_win_kb` is the GC
    # churn metric: how much garbage the run allocated in the last window
    # while serving `reqs_win` requests.
    def self.stats_printer(stats : Stats, interval : Int32) : Nil
      prev_reqs = 0_i64
      prev_gc = 0_u64
      loop do
        sleep interval.seconds
        reqs = stats.requests.get
        gc = GC.stats.total_bytes
        puts "# stats t=#{Time.utc.to_unix_ms} pid=#{Process.pid} reqs=#{reqs} reqs_win=#{reqs - prev_reqs} gc_kb=#{gc // 1024} gc_win_kb=#{(gc - prev_gc) // 1024} rss_kb=#{rss_kb}"
        STDOUT.flush
        prev_reqs = reqs
        prev_gc = gc
      end
    end

    private def self.rss_kb : Int64
      File.read("/proc/self/status").each_line do |line|
        return line.split[1].to_i64 if line.starts_with?("VmRSS:")
      end
      0_i64
    rescue
      0_i64
    end
  end
end
