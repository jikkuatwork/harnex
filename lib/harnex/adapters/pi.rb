require "json"
require "open3"
require "rubygems/version"
require "timeout"
require_relative "../owned_process_group"

module Harnex
  module Adapters
    # Pi RPC adapter — JSONL command/event protocol over stdio.
    #
    # Protocol docs: `pi --mode rpc` (strict LF-delimited JSON lines).
    class Pi < Base
      STOP_TERM_GRACE_SECONDS = 0.5
      STOP_KILL_GRACE_SECONDS = 1.0
      REQUEST_TIMEOUT_SECONDS = 30.0
      STDERR_TAIL_BYTES = 16 * 1024
      MIN_RPC_VERSION = Gem::Version.new("0.80.4")
      DIALOG_UI_METHODS = %w[select confirm input editor].freeze
      THINKING_LEVELS = %w[off minimal low medium high xhigh max].freeze

      attr_reader :initial_prompt, :last_completed_at

      def initialize(extra_args = [], executable: "pi")
        super("pi", extra_args, executable: executable)
        @initial_prompt = extract_initial_prompt(extra_args)
        @notification_handler = nil
        @disconnect_handler = nil
        @read_io = nil
        @write_io = nil
        @stderr_io = nil
        @pid = nil
        @wait_thr = nil
        @reader_thread = nil
        @stderr_thread = nil
        @stderr_mutex = Mutex.new
        @stderr_tail = +""
        @stderr_tail.force_encoding(Encoding::BINARY)
        @closed = false
        @disconnect_signaled = false
        @state = :disconnected
        @next_id = 1
        @pending = {}
        @id_mutex = Mutex.new
        @write_mutex = Mutex.new
        @summary_mutex = Mutex.new
        @session_summary = {}
        @context_telemetry = ContextTelemetry.new(
          status: "observed",
          source: context_telemetry_source
        )
        @model = nil
        @provider = nil
        @startup_model = nil
        @startup_effort = nil
        @session_stats_requested = false
        @last_completed_at = nil
      end

      def transport
        :stdio_jsonl_rpc
      end

      def provider
        @provider
      end

      def current_model
        @model
      end

      def usage_telemetry_supported?
        true
      end

      def context_telemetry_supported?
        true
      end

      def context_telemetry_source
        "pi_get_session_stats"
      end

      def base_command
        [@executable, "--mode", "rpc"]
      end

      TRUST_FLAGS = %w[--approve -a --no-approve -na].freeze
      HARNEX_MCP_TOOLS = %w[ask delegate result reply land discard lanes].map { |tool| "mcp__harnex__#{tool}" }.freeze
      MCP_VERSION = Gem::Version.new("0.99.0")
      NO_MCP_VERSION = Gem::Version.new("1.0.4")

      def build_command
        args = cli_extra_args
        # RPC cannot show Pi's project-trust prompt: ignore project-local
        # resources unless the caller passes --approve (#87).
        args = ["--no-approve"] + args unless args.any? { |arg| TRUST_FLAGS.include?(arg) }
        args = guard_mcp(args)
        args += ["--model", @startup_model] if @startup_model
        args += ["--thinking", @startup_effort] if @startup_effort
        base_command + args
      end

      # #87: a worker never gets harnex's own MCP tools, so it cannot launch
      # more workers (recursion) or escape a read-only ask through delegate.
      # Pi >= 1.0.4 keeps MCP tools despite a --tools allowlist, so an
      # allowlisted (read-only) worker runs with --no-mcp.
      def guard_mcp(args)
        version = parsed_agent_version
        return args unless version && version >= MCP_VERSION
        return args if args.include?("--no-mcp")
        return args + ["--no-mcp"] if version >= NO_MCP_VERSION && (args & %w[--tools -t]).any?

        index = args.index("--exclude-tools") || args.index("-xt")
        return args + ["--exclude-tools", HARNEX_MCP_TOOLS.join(",")] unless index && args[index + 1]

        merged = args.dup
        merged[index + 1] = ([args[index + 1]] + HARNEX_MCP_TOOLS).join(",")
        merged
      end

      def configure_startup(model: nil, effort: nil)
        requested_model = model.to_s.strip
        requested_effort = effort.to_s.strip
        unless requested_effort.empty? || THINKING_LEVELS.include?(requested_effort)
          raise ArgumentError,
                "unsupported Pi thinking level #{requested_effort.inspect}; expected one of #{THINKING_LEVELS.join(', ')}"
        end

        @startup_model = requested_model.empty? ? nil : requested_model
        @startup_effort = requested_effort.empty? ? nil : requested_effort
        self
      end

      def validate_runtime!
        version = parsed_agent_version
        if version.nil?
          raise "could not determine Pi version from `pi --version`; Pi RPC requires >= #{MIN_RPC_VERSION}"
        end
        return true if version >= MIN_RPC_VERSION

        raise "Pi #{version} is too old for reliable RPC settlement; harnex requires Pi >= #{MIN_RPC_VERSION} (run `pi update`)"
      end

      def parsed_agent_version
        match = agent_version.to_s.match(/(\d+\.\d+\.\d+)/)
        match ? Gem::Version.new(match[1]) : nil
      rescue ArgumentError
        nil
      end

      def describe
        {
          transport: transport,
          protocol: "jsonl",
          minimum_version: MIN_RPC_VERSION.to_s,
          events: %w[
            agent_start agent_end agent_settled turn_start turn_end message_start message_update message_end
            tool_execution_start tool_execution_update tool_execution_end queue_update
            compaction_start compaction_end auto_retry_start auto_retry_end
            summarization_retry_scheduled summarization_retry_attempt_start summarization_retry_finished
            bash_execution_update extension_error extension_ui_request
          ]
        }
      end

      def state
        @state
      end

      def input_state(_screen_text = nil)
        {
          state: @state.to_s,
          input_ready: @state == :prompt
        }
      end

      # Pi queues a `followUp` prompt itself and delivers it when the running
      # turn ends (before agent_settled), so a busy send never expires (#79).
      def follow_up_supported?
        true
      end

      def build_send_payload(text:, submit:, enter_only:, screen_text:, force: false, follow_up: false)
        state = input_state(nil)
        follow_up = follow_up && !force && state[:state] == "busy"
        if !force && !follow_up && submit && !enter_only && state[:input_ready] != true
          raise ArgumentError, blocked_message(state, enter_only: enter_only)
        end

        raise ArgumentError, "Pi RPC cannot stage input without submitting it" unless submit || enter_only
        raise ArgumentError, "Pi RPC does not support submit-only input" if enter_only

        dispatch = { prompt: text.to_s }
        dispatch[:streaming_behavior] = "steer" if force && state[:state] == "busy"
        dispatch[:streaming_behavior] = "followUp" if follow_up
        {
          dispatch: dispatch,
          input_state: state,
          force: force
        }
      end

      def inject_exit(_writer, **_kwargs)
        nil
      end

      def on_notification(&block)
        @notification_handler = block
      end

      def on_disconnect(&block)
        @disconnect_handler = block
      end

      # Called once IO/PID ownership is installed, before any protocol writes.
      # The owner should only publish readiness/schedule work, not block here.
      def on_spawn(&block)
        @spawn_handler = block
      end

      def start_rpc(env: nil, cwd: nil, read_io: nil, write_io: nil, pid: nil)
        if read_io && write_io
          @owned_process_group = nil
          @read_io = read_io
          @write_io = write_io
          @pid = pid
        else
          validate_runtime!
          @pid, @write_io, @read_io, @stderr_io, @wait_thr = spawn_subprocess(env, cwd)
        end

        @closed = false
        @disconnect_signaled = false
        @state = :prompt
        @spawn_handler&.call(@pid)
        @stderr_thread = Thread.new { drain_stderr } if @stderr_io
        @reader_thread = Thread.new { read_loop }
        request_state_async
        self
      end

      def dispatch(prompt:, model: nil, effort: nil, streaming_behavior: nil)
        ensure_open!
        apply_dispatch_overrides(model: model, effort: effort) unless @state == :busy
        payload = { "type" => "prompt", "message" => prompt.to_s }
        payload["streamingBehavior"] = streaming_behavior if streaming_behavior
        # Events may settle a fast run before the prompt response wakes us.
        # Mark busy before writing, never after the response.
        @state = :busy
        request(payload)
        nil
      end

      def interrupt(turn_id: nil)
        ensure_open!
        request({ "type" => "abort" })
      rescue StandardError
        nil
      end

      def request_session_stats_async
        return if @closed

        should_request = @summary_mutex.synchronize do
          next false if @session_stats_requested

          @session_stats_requested = true
        end
        return unless should_request

        write_line("type" => "get_session_stats")
      rescue StandardError
        clear_session_stats_request
        nil
      end

      def respond_extension_ui_cancel(request_id:, method:)
        return false unless DIALOG_UI_METHODS.include?(method.to_s)

        write_line(
          "type" => "extension_ui_response",
          "id" => request_id,
          "cancelled" => true
        )
        true
      rescue StandardError
        false
      end

      def collect_session_summary
        attempt_live_summary_refresh if connected?

        @summary_mutex.synchronize do
          {
            input_tokens: @session_summary[:input_tokens],
            output_tokens: @session_summary[:output_tokens],
            reasoning_tokens: nil,
            cached_tokens: @session_summary[:cached_tokens],
            total_tokens: @session_summary[:total_tokens],
            agent_session_id: @session_summary[:agent_session_id],
            tool_calls: @session_summary[:tool_calls],
            cost_usd: @session_summary[:cost_usd],
            cost_source: @session_summary[:cost_source],
            model: @session_summary[:model],
            agent_provider: @session_summary[:agent_provider],
            context: @context_telemetry.snapshot
          }
        end
      end

      def close
        return if @closed

        @closed = true
        fail_pending_requests(StandardError.new("pi rpc client closed"))

        begin
          @write_io.close unless @write_io&.closed?
          @read_io.close if !@pid && !@wait_thr && @read_io && !@read_io.closed?
        rescue IOError
          nil
        end

        @reader_thread&.join(2)
      ensure
        terminate_subprocess(
          term_grace_seconds: STOP_TERM_GRACE_SECONDS,
          kill_grace_seconds: STOP_KILL_GRACE_SECONDS
        )
        @reader_thread&.join(1)
        @stderr_thread&.join(1)
        [@read_io, @stderr_io].compact.each do |io|
          io.close unless io.closed?
        rescue IOError
          nil
        end
      end

      def terminate_subprocess(term_grace_seconds: STOP_TERM_GRACE_SECONDS, kill_grace_seconds: STOP_KILL_GRACE_SECONDS)
        if @owned_process_group
          return @owned_process_group.terminate(
            term_grace_seconds: term_grace_seconds,
            kill_grace_seconds: kill_grace_seconds
          )
        end

        # Injected IO/PID callers retain direct-PID behavior, never group rights.
        pid = @pid
        return false unless pid

        begin
          Process.kill("TERM", pid)
        rescue Errno::ESRCH
          return true
        end

        return true if wait_for_process_exit(pid, term_grace_seconds)

        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          return true
        end

        wait_for_process_exit(pid, kill_grace_seconds)
      end

      def pid
        @pid
      end

      def wait_for_exit
        return nil unless @wait_thr || @pid

        status = if @wait_thr
                   @wait_thr.value
                 else
                   _waited_pid, process_status = Process.wait2(@pid)
                   process_status
                 end
        @pid = nil
        # Reaping can beat event/EOF processing. Bound an actual blocked read,
        # not a local Session callback doing receipt/output I/O on this thread.
        wait_for_reader_drain
        status
      rescue Errno::ECHILD
        @pid = nil
        nil
      end

      def stderr_tail
        @stderr_mutex.synchronize { @stderr_tail.dup.force_encoding(Encoding::UTF_8).scrub("") }
      end

      def disconnect_diagnostic
        tail = stderr_tail.strip
        return "pi rpc disconnected" if tail.empty?

        "pi rpc disconnected; stderr: #{tail}"
      end

      private

      def request(payload, timeout: REQUEST_TIMEOUT_SECONDS)
        raise "pi rpc client is closed" if @closed

        queue = Queue.new
        id = @id_mutex.synchronize do
          assigned = @next_id
          @next_id += 1
          @pending[assigned] = queue
          assigned
        end

        write_line(payload.merge("id" => id))
        response = Timeout.timeout(timeout.to_f) { queue.pop }
        raise response if response.is_a?(Exception)

        unless response["success"]
          raise "pi rpc #{response["command"] || payload["type"]} failed: #{response["error"] || "unknown error"}"
        end

        handle_response_data(response)
        response["data"] || {}
      rescue Timeout::Error
        @id_mutex.synchronize { @pending.delete(id) if defined?(id) && id }
        error = Timeout::Error.new("pi rpc #{payload["type"]} timed out after #{timeout}s")
        signal_disconnect(error)
        raise error
      end

      def apply_dispatch_overrides(model:, effort:)
        requested_model = model.to_s.strip
        requested_effort = effort.to_s.strip
        if startup_controls_match?(requested_model, requested_effort)
          validate_startup_controls!(
            request({ "type" => "get_state" }),
            model: requested_model,
            effort: requested_effort
          )
          return
        end

        unless requested_model.empty?
          provider, model_id = resolve_model_reference(requested_model)
          selected = request({
            "type" => "set_model",
            "provider" => provider,
            "modelId" => model_id
          })
          absorb_model(selected)
        end

        return if requested_effort.empty?

        unless THINKING_LEVELS.include?(requested_effort)
          raise ArgumentError,
                "unsupported Pi thinking level #{requested_effort.inspect}; expected one of #{THINKING_LEVELS.join(', ')}"
        end

        request({ "type" => "set_thinking_level", "level" => requested_effort })
        state = request({ "type" => "get_state" })
        effective = state["thinkingLevel"].to_s
        return if effective == requested_effort

        raise ArgumentError,
              "Pi could not apply thinking level #{requested_effort.inspect}; effective level is #{effective.empty? ? 'unknown' : effective.inspect}"
      end

      def startup_controls_match?(model, effort)
        has_startup_control = @startup_model || @startup_effort
        has_startup_control && model == @startup_model.to_s && effort == @startup_effort.to_s
      end

      def validate_startup_controls!(state, model:, effort:)
        effective_model = state["model"]
        if !model.empty? && effective_model.is_a?(Hash)
          expected_provider, expected_id = model.include?("/") ? model.split("/", 2) : [nil, model]
          actual_provider = effective_model["provider"].to_s
          actual_id = effective_model["id"].to_s
          model_matches = actual_id == expected_id && (expected_provider.nil? || actual_provider == expected_provider)
          unless model_matches
            raise ArgumentError,
                  "Pi could not apply model #{model.inspect}; effective model is #{actual_provider}/#{actual_id}"
          end
        elsif !model.empty?
          raise ArgumentError, "Pi could not report the effective model for requested #{model.inspect}"
        end

        return if effort.empty? || state["thinkingLevel"].to_s == effort

        effective = state["thinkingLevel"].to_s
        raise ArgumentError,
              "Pi could not apply thinking level #{effort.inspect}; effective level is #{effective.empty? ? 'unknown' : effective.inspect}"
      end

      def resolve_model_reference(model)
        requested = model.to_s.strip
        if requested.include?("/")
          provider, model_id = requested.split("/", 2)
          return [provider, model_id] unless provider.empty? || model_id.empty?
        end

        data = request({ "type" => "get_available_models" })
        matches = Array(data["models"]).select do |candidate|
          candidate.is_a?(Hash) && candidate["id"].to_s == requested
        end
        return [matches.first["provider"], matches.first["id"]] if matches.length == 1

        detail = matches.empty? ? "was not found" : "is ambiguous across #{matches.map { |m| m["provider"] }.uniq.join(', ')}"
        raise ArgumentError, "Pi model #{requested.inspect} #{detail}; use provider/model"
      end

      def request_state_async
        write_line("type" => "get_state")
      rescue StandardError
        nil
      end

      def attempt_live_summary_refresh
        request({ "type" => "get_session_stats" })
      rescue StandardError
        nil
      end

      def wait_for_reader_drain(timeout: 2.0)
        exited_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        while @reader_thread&.alive?
          @reader_thread.join(0.05)
          read_started = @read_wait_started_at
          next unless @reader_thread.alive? && read_started
          next if Process.clock_gettime(Process::CLOCK_MONOTONIC) - [read_started, exited_at].max < timeout

          signal_disconnect(Timeout::Error.new("pi rpc output did not close after process exit"))
          break
        end
      end

      def read_loop
        buffer = +""
        loop do
          @read_wait_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          chunk = @read_io.readpartial(4096)
          @read_wait_started_at = nil
          buffer << chunk

          while (idx = buffer.index("\n"))
            line = buffer.slice!(0, idx + 1)
            line = line.chomp("\n")
            line = line.chomp("\r")
            next if line.strip.empty?

            handle_line(line)
          end
        end
      rescue EOFError, IOError, Errno::EIO
        @read_wait_started_at = nil
        if buffer.b.match?(/[^\t\n\v\f\r ]/n)
          signal_disconnect(JSON::ParserError.new("pi rpc unterminated JSONL record at EOF"))
        end
      ensure
        @read_wait_started_at = nil
        buffer&.clear
        signal_disconnect(nil)
      end

      def handle_line(line)
        message = JSON.parse(line)
        handle_message(message)
      rescue JSON::ParserError
        # Parser diagnostics can quote arbitrary payloads, including thinking.
        signal_disconnect(JSON::ParserError.new("pi rpc malformed JSONL record"))
      end

      def handle_message(message)
        if message["type"] == "response"
          handle_response(message)
        else
          handle_event(message)
        end
      end

      def handle_response(message)
        pending = nil
        if message.key?("id") && !message["id"].nil?
          pending = @id_mutex.synchronize { @pending.delete(message["id"]) }
        end

        if pending
          pending.push(message)
          return
        end

        handle_response_data(message)
      end

      def handle_response_data(message)
        return unless message["type"] == "response" && message["success"]

        case message["command"]
        when "get_state"
          absorb_state_data(message["data"])
        when "get_session_stats"
          absorb_session_stats(message["data"])
        when "set_model"
          absorb_model(message["data"])
        end
      end

      def handle_event(message)
        case message["type"]
        when "agent_start", "turn_start"
          @state = :busy
        when "agent_end"
          # agent_end is a low-level run boundary. Pi may still retry, compact,
          # or process queued continuations, so only agent_settled is idle.
          @state = :busy
          request_session_stats_async
        when "agent_settled"
          @state = :prompt
          @last_completed_at = Time.now
          request_session_stats_async
        when "compaction_end"
          request_session_stats_async
        when "message_end"
          absorb_model_from_message(message["message"])
        end

        @notification_handler&.call(message)
      rescue StandardError
        nil
      end

      def absorb_state_data(data)
        return unless data.is_a?(Hash)

        observed_busy = data["isStreaming"] || data["isCompacting"]
        if observed_busy
          @state = :busy
        elsif @state != :busy
          # An earlier get_state response may arrive after a prompt was accepted.
          # Never let that stale idle snapshot downgrade an event-proven busy state.
          @state = :prompt
        end
        @summary_mutex.synchronize do
          @session_summary[:agent_session_id] = data["sessionId"] if data["sessionId"]
        end
        absorb_model(data["model"])
      end

      def absorb_session_stats(data)
        return unless data.is_a?(Hash)

        tokens = data["tokens"] || {}
        context_usage = data["contextUsage"]
        context_usage = {} unless context_usage.is_a?(Hash)
        @summary_mutex.synchronize do
          @session_summary[:input_tokens] = numeric_or_nil(tokens["input"])
          @session_summary[:output_tokens] = numeric_or_nil(tokens["output"])
          @session_summary[:cached_tokens] = numeric_or_nil(tokens["cacheRead"])
          @session_summary[:total_tokens] = numeric_or_nil(tokens["total"])
          @session_summary[:tool_calls] = numeric_or_nil(data["toolCalls"])
          @session_summary[:cost_usd] = float_or_nil(data["cost"])
          @session_summary[:cost_source] = "provider_reported" unless @session_summary[:cost_usd].nil?
          @session_summary[:agent_session_id] = data["sessionId"] if data["sessionId"]
          @session_summary[:model] = @model if @model
          @session_summary[:agent_provider] = @provider if @provider
          @context_telemetry.record(
            tokens: context_usage["tokens"],
            window_tokens: context_usage["contextWindow"],
            percent: context_usage["percent"]
          )
        end
      ensure
        clear_session_stats_request
      end

      def clear_session_stats_request
        @summary_mutex.synchronize { @session_stats_requested = false }
      rescue StandardError
        @session_stats_requested = false
      end

      def absorb_model_from_message(message)
        return unless message.is_a?(Hash)

        absorb_model({
          "provider" => message["provider"],
          "id" => message["model"]
        })
      end

      def absorb_model(model)
        case model
        when Hash
          model_id = model["id"]
          provider = model["provider"]
          @model = model_id if model_id.is_a?(String) && !model_id.empty?
          @provider = provider if provider.is_a?(String) && !provider.empty?
          if @provider.nil? && @model&.include?("/")
            @provider = @model.split("/", 2).first
          end
        when String
          return if model.empty?

          @model = model
          @provider = model.split("/", 2).first if model.include?("/")
        end
      end

      def numeric_or_nil(value)
        return nil if value.nil?

        Integer(value)
      rescue ArgumentError, TypeError
        nil
      end

      def float_or_nil(value)
        return nil if value.nil?

        Float(value)
      rescue ArgumentError, TypeError
        nil
      end

      def write_line(payload)
        raise "pi rpc client is closed" if @closed

        @write_mutex.synchronize do
          @write_io.write(JSON.generate(payload))
          @write_io.write("\n")
          @write_io.flush
        end
      rescue Errno::EPIPE, IOError => e
        signal_disconnect(e)
        raise
      end

      def ensure_open!
        raise "pi rpc client not started" unless @read_io && @write_io
        raise disconnect_diagnostic if @state == :disconnected
      end

      def connected?
        @read_io && @write_io && !@closed && @state != :disconnected
      end

      def fail_pending_requests(error)
        @id_mutex.synchronize do
          @pending.each_value { |queue| queue.push(error) }
          @pending.clear
        end
      end

      def signal_disconnect(error)
        return if @disconnect_signaled

        @disconnect_signaled = true
        @state = :disconnected
        fail_pending_requests(
          error.is_a?(Exception) ? error : StandardError.new(disconnect_diagnostic)
        )
        @disconnect_handler&.call(error)
      end

      def process_alive?(pid)
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def wait_for_process_exit(pid, timeout_seconds)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_seconds.to_f
        loop do
          return true unless process_alive?(pid)

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          sleep([0.05, remaining].min)
        end

        !process_alive?(pid)
      end

      def extract_initial_prompt(extra_args)
        return nil unless extra_args.is_a?(Array)

        prefixed = extra_args.find { |a| a.is_a?(String) && a.start_with?("[harnex session id=") }
        return prefixed if prefixed && !prefixed.empty?

        nil
      end

      def cli_extra_args
        @extra_args.reject { |a| a.is_a?(String) && a.start_with?("[harnex session id=") }
      end

      def drain_stderr
        loop do
          chunk = @stderr_io.readpartial(4096)
          @stderr_mutex.synchronize do
            @stderr_tail << chunk
            overflow = @stderr_tail.bytesize - STDERR_TAIL_BYTES
            @stderr_tail = @stderr_tail.byteslice(overflow, STDERR_TAIL_BYTES) if overflow.positive?
          end
        end
      rescue EOFError, IOError, Errno::EIO
        nil
      end

      def spawn_subprocess(env, cwd)
        spawn_env = env || {}
        opts = { pgroup: true }
        opts[:chdir] = cwd if cwd
        stdin_io, stdout_io, stderr_io, wait_thr = Open3.popen3(spawn_env, *build_command, **opts)
        @owned_process_group = OwnedProcessGroup.new(wait_thr.pid)
        [wait_thr.pid, stdin_io, stdout_io, stderr_io, wait_thr]
      end

      def blocked_message(state, enter_only:)
        return super if enter_only

        "Pi RPC is not at a prompt; wait and retry or use `harnex send --force` (state: #{state[:state]})"
      end
    end
  end
end
