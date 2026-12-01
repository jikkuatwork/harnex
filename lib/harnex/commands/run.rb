require "json"
require "optparse"
require "shellwords"
require "stringio"

module Harnex
  class Runner
    DEFAULT_TIMEOUT = 5.0
    TMUX_ADMISSION_TIMEOUT = 15.0
    TMUX_ADMISSION_ENV = "HARNEX_TMUX_ADMISSION_TOKEN".freeze
    TMUX_ADMISSION_OPTION = "@harnex_admission".freeze
    TELEMETRY_FLAGS = {
      "--project-id" => "project_id",
      "--queue-id" => "queue_id",
      "--entry-id" => "entry_id",
      "--entry-title" => "entry_title",
      "--phase" => "phase",
      "--tier" => "tier",
      "--issue" => "issue",
      "--plan" => "plan",
      "--intent" => "intent",
      "--model" => "model",
      "--effort" => "effort",
      "--parent-dispatch-id" => "parent_dispatch_id",
      "--parent-attempt-id" => "parent_attempt_id",
      "--attempt-kind" => "attempt_kind",
      "--orchestration-run-id" => "orchestration_run_id",
      "--orchestration-generation-id" => "orchestration_generation_id",
      "--orchestration-role" => "orchestration_role",
      "--orchestration-session-id" => "orchestration_session_id",
      "--orchestration-rotation-reason" => "orchestration_rotation_reason"
    }.freeze
    TELEMETRY_KEYS_TO_FLAGS = TELEMETRY_FLAGS.invert.freeze
    TELEMETRY_EQUALS_PREFIXES = TELEMETRY_FLAGS.keys.map { |flag| "#{flag}=" }.freeze

    KNOWN_FLAGS = %w[
      --id --description --detach --tmux --host --port --watch --watch-file
      --stall-after --max-resumes --preset --context --context-file --context-section
      --meta --meta-file --artifact-report --validation-report --cwd --root --timeout --inbox-ttl
      --require-artifact-report --require-attribution --auto-stop --on-done --max-runtime
      --allow-live-parent --final-gate --wait-done --wait-timeout --owner-tag --help
    ].concat(TELEMETRY_FLAGS.keys).freeze

    # Attempt kinds that redo the parent's work; dispatching one while the
    # parent is still running duplicates work in the same checkout.
    LIVE_PARENT_GUARDED_KINDS = %w[retry fix fallback superseding].freeze
    VALUE_FLAGS = %w[
      --id --description --host --port --watch --watch-file --stall-after
      --max-resumes --preset --context --context-file --context-section --meta
      --meta-file --artifact-report --validation-report --on-done --max-runtime --cwd --root --timeout --inbox-ttl
      --final-gate --wait-timeout --owner-tag
    ].concat(TELEMETRY_FLAGS.keys).freeze

    def self.usage(program_name = "harnex run")
      <<~TEXT
        Usage: #{program_name} <cli> [options] [--] [cli-args...]

        Options:
          --id ID            Session identifier (default: random two-word ID)
          --description TEXT Short description of what this session is doing
          --detach           Start session in background and return JSON on stdout
          --tmux [NAME]      Run in a tmux window (implies --detach)
          --host HOST        Bind host for the local API (default: #{DEFAULT_HOST})
          --port PORT        Force a specific local API port
          --watch            Enable blocking babysitter mode (foreground only)
          --stall-after DUR  Force-resume threshold (default: #{RunWatcher::DEFAULT_STALL_AFTER_S.to_i}s)
          --max-resumes N    Max forced resumes before escalation (default: #{RunWatcher::DEFAULT_MAX_RESUMES})
          --preset NAME      Watch preset: impl, plan, gate (requires --watch)
          --watch-file PATH  Auto-send a file-change hook on modification
          --context TEXT     Inject as the initial prompt (prepends session header)
          --context-file PATH
                             Read the initial prompt from PATH; refuses an empty result.
                             Records meta.context_file and meta.context_sha256 (SHA-256
                             of the text actually sent, i.e. the trimmed section)
          --context-section TEXT
                             With --context-file: send only the section after the first
                             line starting with TEXT (a heading runs to the next heading
                             of its level or higher; a plain marker line to end of file)
          --auto-stop        Stop after the first accepted task completion from --context
          --wait-done        With --tmux/--detach: block until the first turn's result
                             and print it with the launch fields (the worker's reply is
                             turn_result.final_message). Exit codes of wait --until done
          --wait-timeout DUR Cap --wait-done (default: none); on 124 the output has
                             `resume`, the command that keeps waiting
          --on-done CMD      Launch /bin/sh -c CMD once at the first typed work result
          --max-runtime DUR  Fixed worker runtime budget (e.g. 30m); not a watch timeout
          --meta JSON        Attach parsed JSON metadata to the started event
          --meta-file PATH   Read --meta JSON from PATH (inline --meta keys win)
          --artifact-report PATH
                             Override the harness-authored observed-state receipt path
          --validation-report PATH
                             Compatibility alias for --artifact-report
          --require-artifact-report
                             Compatibility strict-proof flag; a default harness receipt
                             path is used when no explicit path is provided
          --final-gate CMD   Declare a final acceptance command (repeatable; or meta
                             "final_gates": [...]). The receipt's validation.status
                             then reports the last observed exit of each gate,
                             matched by exact command string; earlier failures
                             stay visible as validation.commands_had_failures
          --project-id ID    Queue telemetry project id (first-class flags override --meta)
          --queue-id ID      Queue telemetry queue id
          --entry-id ID      Queue telemetry entry id
          --entry-title TEXT Queue telemetry entry title
          --phase TEXT       Queue/work phase telemetry
          --tier TEXT        Queue/work tier telemetry
          --issue ID         Queue/work issue telemetry
          --plan ID          Queue/work plan telemetry
          --intent TEXT      Queue/work intent telemetry
          --model NAME       Requested model metadata (also used for structured dispatch)
          --effort LEVEL     Requested reasoning effort metadata (structured dispatch)
          --parent-dispatch-id ID
                             Parent dispatch id for retry/fix/review/fallback joins
          --parent-attempt-id ID
                             Parent attempt id for retry/fix/review/fallback joins
          --attempt-kind KIND
                             initial, retry, fix, review, fallback, or superseding (default: initial).
                             retry/fallback requires --parent-dispatch-id so the
                             duplicate-dispatch guard can verify the parent
          --allow-live-parent
                             Dispatch even though --parent-dispatch-id names a
                             session that is still running (intentional
                             parallelism, e.g. isolated worktrees)
          --orchestration-run-id ID
                             Logical primary-orchestrator run id for queue rollups
          --orchestration-generation-id ID
                             Primary generation id after rotation/recovery boundaries
          --orchestration-role ROLE
                             primary or worker; defaults to worker in rollups when omitted
          --orchestration-session-id ID
                             External primary session id for rollups and owned
                             completion delivery (default: shell PI_SESSION_ID)
          --owner-tag TAG    Own this dispatch as "<owner>/<TAG>" (owner: the session id
                             below). A Claude subagent shares its parent's session id;
                             a tag gives it its own `watch --owner --owner-tag TAG` stream
          --orchestration-rotation-reason TEXT
                             Clean rotation/recovery reason for the generation
          --require-attribution
                             Fail before launch unless project/phase/intent and one work id are present
          --cwd DIR          Run the wrapped agent from DIR and use DIR as the session root
          --root DIR         Override harnex session/root attribution without changing child cwd
          --timeout SECS     Max seconds to wait for detached registration (default: #{DEFAULT_TIMEOUT})
          --inbox-ttl SECS   Expire queued inbox messages after SECS (default: #{Inbox::DEFAULT_TTL})
          -h, --help         Show this help

        Notes:
          Compatibility: `--watch PATH` and `--watch=PATH` still configure file-hook mode.
          Bare `--watch` enables the babysitter.
          --auto-stop requires --context (or --context-file).
          --on-done CMD is trusted local shell input. Do not put secrets in CMD;
          command lines may be visible to local process inspection.
          --max-runtime is opt-in and never resets on prompts/retries/activity.
          It terminates the worker, unlike watch --max-wait which only stops waiting.
          Every dispatch gets a harness-authored receipt. Workers may write only
          optional claims to HARNEX_ARTIFACT_CLAIMS_PATH; claims never accept work.
          Explicit --stall-after/--max-resumes values override --preset defaults.
          --final-gate is receipt diagnostics, not proof: replay the gate commands
          yourself before accepting work. Only Pi observes command exits, so only
          Pi dispatches can pass a gate; PTY dispatches report unknown.
          CLIs with smart prompt detection: #{Adapters.known.join(', ')}
          Any other CLI name is launched with generic wrapping.
          Wrapper options may appear before or after <cli>.

        Common patterns:
          #{program_name} pi --id pi-i-42 --tmux pi-i-42 --context "Read /tmp/task-impl-42.md"
          #{program_name} pi --id pi-i-42 --tmux pi-i-42 --context "Read /tmp/task-impl-42.md" --auto-stop
          #{program_name} pi --id pi-i-42 --watch --preset impl --context "Read /tmp/task-impl-42.md"
          #{program_name} pi --cwd ../wt-42 --root . --id pi-i-42 --tmux pi-i-42 --context-file /tmp/task-42.md --auto-stop --wait-done --wait-timeout 9m
          #{program_name} pi --id pi-r-64 --context 'Optionally write review claims to $HARNEX_ARTIFACT_CLAIMS_PATH' --auto-stop
          #{program_name} pi --project-id harnex --queue-id queue-005 --entry-id SP-4 --phase implement --intent queue-work --require-attribution --context "Implement SP-4"
          #{program_name} claude --id cl-r-42 --tmux cl-r-42 --description "Review task 42"

        Gotchas:
          Always pair --id and --tmux with the same value for delegated work.
          Passing --tmux without --id creates a random harnex session ID.
          --watch is foreground-only; do not combine it with --tmux or --detach.
          Use -- before child CLI flags when a flag could be parsed by harnex.
          Pi RPC requires Pi >= 0.80.4 (`harnex doctor --adapter pi`). Prefer
            provider/model for Harnex --model. Pi runs with --no-approve
            (project-local Pi resources ignored) unless you pass -- --approve.
      TEXT
    end

    def initialize(argv)
      @argv = argv.dup
      @launch_cwd = Dir.pwd
      @options = {
        id: nil,
        description: nil,
        host: DEFAULT_HOST,
        port: nil,
        watch_enabled: false,
        stall_after_s: RunWatcher::DEFAULT_STALL_AFTER_S,
        stall_after_explicit: false,
        max_resumes: RunWatcher::DEFAULT_MAX_RESUMES,
        max_resumes_explicit: false,
        preset: nil,
        watch: nil,
        context: nil,
        context_file: nil,
        context_section: nil,
        meta: nil,
        meta_file: nil,
        telemetry: {},
        require_attribution: false,
        artifact_report: nil,
        require_artifact_report: false,
        cwd: nil,
        root: nil,
        auto_stop: false,
        on_done: nil,
        max_runtime_s: nil,
        allow_live_parent: false,
        detach: false,
        tmux: false,
        tmux_name: nil,
        timeout: DEFAULT_TIMEOUT,
        inbox_ttl: default_inbox_ttl,
        final_gates: [],
        wait_done: false,
        wait_timeout_s: nil,
        owner_tag: nil,
        help: false
      }
    end

    def run
      launch_ack = Leases.take_admission_pipe
      tmux_token = ENV.delete(TMUX_ADMISSION_ENV)
      cli_name, child_args = extract_wrapper_options(@argv)
      if @options[:help]
        puts self.class.usage
        return 0
      end

      raise OptionParser::MissingArgument, "cli" if cli_name.nil?
      apply_meta_file!
      apply_context_file!
      validate_auto_stop_context!
      validate_wait_done!
      validate_required_artifact_report!
      apply_telemetry_options!
      apply_owner_tag!
      apply_final_gates!
      validate_attempt_metadata!
      validate_orchestration_metadata!
      validate_required_attribution!

      repo_root = resolve_run_root(cli_name, child_args)
      @options[:id] ||= Harnex.generate_id(repo_root)
      effective_child_args = check_checkout_lease!(cli_name, child_args, repo_root)
      child_args = effective_child_args.take(child_args.length)
      repo_root = @lease_admission.physical(repo_root)
      launch_ack&.close
      acknowledge_tmux_admission(tmux_token) if tmux_token
      validate_repo_phase_policy!(repo_root)
      validate_unique_id!(repo_root)
      validate_live_parent_guard!(repo_root)
      adapter = Harnex.build_adapter(cli_name, effective_child_args)
      adapter.configure_version_probe(cwd: @worker_cwd, env: stripped_lease_env)
      @options[:detach] = true if @options[:tmux]
      validate_watch_mode!
      resolve_watch_preset!

      if @options[:watch_enabled]
        run_watch_mode(adapter, repo_root)
      elsif @options[:detach]
        run_detached(adapter, cli_name, child_args, repo_root)
      else
        run_foreground(adapter, repo_root)
      end
    ensure
      launch_ack&.close unless launch_ack&.closed?
      @lease_admission&.close
    end

    def run_foreground(adapter, repo_root)
      session = build_session(adapter, repo_root)
      session.validate_binary!
      warn("harnex: session #{session.id} on #{session.host}:#{session.port}")
      session.run(validate_binary: false)
    end

    def run_detached(adapter, cli_name, child_args, repo_root)
      validate_adapter!(adapter)

      if @options[:tmux]
        run_in_tmux(cli_name, child_args, repo_root)
      else
        result = run_headless(adapter, repo_root)
        result[:exit_code]
      end
    end

    def run_watch_mode(adapter, repo_root)
      validate_adapter!(adapter)

      result = run_headless(adapter, repo_root, emit_payload: false)
      return result[:exit_code] unless result[:ok]

      RunWatcher.new(
        id: @options[:id],
        repo_root: repo_root,
        stall_after_s: @options[:stall_after_s],
        max_resumes: @options[:max_resumes]
      ).run
    end

    def run_in_tmux(cli_name, child_args, repo_root)
      harnex_bin = File.expand_path("../../../bin/harnex", __dir__)
      # The owner was resolved here, before tmux; the inner runner must not
      # adopt an ambient id from the tmux server's (possibly stale) env.
      names = @lease_admission&.exempt_names || []
      unset = names.flat_map { |name| ["-u", name] }
      owner = names.include?("HARNEX_OWNER_RESOLVED") ? [] : ["HARNEX_OWNER_RESOLVED=1"]
      token = SecureRandom.hex(16) if @lease_admission&.locked?
      handoff = token ? ["#{TMUX_ADMISSION_ENV}=#{token}"] : []
      tmux_cmd = ["env", *unset, *owner, *handoff, harnex_bin, "run", cli_name]
      tmux_cmd += ["--id", @options[:id]]
      tmux_cmd += ["--description", @options[:description]] if @options[:description]
      tmux_cmd += ["--host", @options[:host]]
      tmux_cmd += ["--port", @options[:port].to_s] if @options[:port]
      tmux_cmd += ["--watch-file", @options[:watch]] if @options[:watch]
      # A brief file travels by path: tmux refuses commands over ~16 KB, and
      # the inner runner re-reads it under the same rules.
      if @options[:context_file]
        tmux_cmd += ["--context-file", File.expand_path(@options[:context_file], @launch_cwd)]
        tmux_cmd += ["--context-section", @options[:context_section]] if @options[:context_section]
      elsif @options[:context]
        tmux_cmd += ["--context", @options[:context]]
      end
      tmux_cmd << "--auto-stop" if @options[:auto_stop]
      tmux_cmd += ["--on-done", @options[:on_done]] if @options[:on_done]
      tmux_cmd += ["--max-runtime", @options[:max_runtime_s].to_s] if @options[:max_runtime_s]
      tmux_cmd += ["--meta", JSON.generate(@options[:meta])] if @options[:meta]
      @options[:telemetry].each do |key, value|
        flag = TELEMETRY_KEYS_TO_FLAGS[key]
        tmux_cmd += [flag, value] if flag && value
      end
      tmux_cmd << "--require-attribution" if @options[:require_attribution]
      tmux_cmd << "--allow-live-parent" if @options[:allow_live_parent]
      tmux_cmd += ["--artifact-report", @options[:artifact_report]] if @options[:artifact_report]
      tmux_cmd << "--require-artifact-report" if @options[:require_artifact_report]
      # Pin the inner worker's cwd too. Preserve a distinct attribution root.
      cwd = @worker_cwd || @options[:cwd]
      tmux_cmd += ["--cwd", cwd] if cwd
      tmux_cmd += ["--root", repo_root] if @options[:root] || (@worker_cwd && repo_root != cwd)
      tmux_cmd += ["--inbox-ttl", @options[:inbox_ttl].to_s]
      tmux_cmd += ["--"] + child_args unless child_args.empty?

      window_name = @options[:tmux_name] || @options[:id]
      shell_args = token ? ["exec", *tmux_cmd] : tmux_cmd
      shell_cmd = shell_args.map { |arg| Shellwords.shellescape(arg) }.join(" ")

      tmux_start_cwd = @pane_cwd || @options[:cwd] || @launch_cwd
      args = if ENV["TMUX"]
               ["tmux", "new-window", "-c", tmux_start_cwd, "-n", window_name, "-d"]
             else
               ["tmux", "new-session", "-c", tmux_start_cwd, "-d", "-s", "harnex", "-n", window_name]
             end
      if token
        start_tmux_with_admission(args, shell_cmd, token)
      else
        raise "tmux failed to start #{cli_name.inspect}" unless system(*args, shell_cmd)
      end

      registry = wait_for_registration(repo_root)
      return registration_timeout(@options[:id]) unless registry
      registry = annotate_tmux_registry(registry)

      payload = {
        ok: true,
        id: @options[:id],
        cli: cli_name,
        pid: registry["pid"],
        port: registry["port"],
        mode: "tmux",
        window: window_name,
        tmux_target: registry["tmux_target"],
        output_log_path: Harnex.output_log_path(repo_root, @options[:id]),
        artifact_report_path: registry["artifact_report_path"],
        artifact_claims_path: registry["artifact_claims_path"]
      }
      payload[:description] = @options[:description] if @options[:description]
      return wait_for_first_result(payload, repo_root) if @options[:wait_done]

      puts JSON.generate(payload)
      0
    end

    def run_headless(adapter, repo_root, emit_payload: true)
      log_dir = File.join(Harnex::STATE_DIR, "logs")
      FileUtils.mkdir_p(log_dir)
      log_path = File.join(log_dir, "#{@options[:id]}.log")

      child_pid = fork do
        Process.setsid
        STDIN.reopen("/dev/null")
        log_file = File.open(log_path, "a")
        STDOUT.reopen(log_file)
        STDERR.reopen(log_file)
        STDOUT.sync = true
        STDERR.sync = true

        session = build_session(adapter, repo_root)
        exit_code = session.run(validate_binary: false)
        exit(exit_code || 1)
      end

      # The forked runner retains the open file descriptions until spawn.
      @lease_admission&.close
      Process.detach(child_pid)

      registry = wait_for_registration(repo_root)
      return { ok: false, exit_code: registration_timeout(@options[:id]) } unless registry

      payload = {
        ok: true,
        id: @options[:id],
        cli: adapter.key,
        pid: registry["pid"],
        port: registry["port"],
        mode: "headless",
        log: log_path,
        output_log_path: Harnex.output_log_path(repo_root, @options[:id]),
        artifact_report_path: registry["artifact_report_path"],
        artifact_claims_path: registry["artifact_claims_path"]
      }
      payload[:description] = @options[:description] if @options[:description]
      if @options[:wait_done] && emit_payload
        return { ok: true, exit_code: wait_for_first_result(payload, repo_root), registry: registry, payload: payload }
      end

      puts JSON.generate(payload) if emit_payload
      { ok: true, exit_code: 0, registry: registry, payload: payload }
    end

    # One call from launch to the first turn's result: a Claude Code subagent
    # cannot be woken later, so it blocks here. Exit codes follow
    # `wait --until done`; a timeout says how to keep waiting.
    def wait_for_first_result(payload, repo_root)
      argv = ["--id", @options[:id], "--repo", repo_root, "--until", "done"]
      argv += ["--timeout", @options[:wait_timeout_s].to_s] if @options[:wait_timeout_s]
      out = StringIO.new
      exit_code = Waiter.new(argv, out: out, err: $stderr).run
      turn = begin
        JSON.parse(out.string.lines.last.to_s)
      rescue JSON::ParserError
        {}
      end
      result = payload.merge(ok: turn["ok"] == true, wait_result: turn["wait_result"], turn_result: turn)
      if exit_code == Waiter::DONE_EXIT_TIMEOUT
        result[:resume] = "#{Harnex.cli_command} wait --id #{@options[:id]} --repo #{Shellwords.escape(repo_root)} --until done --timeout 9m"
      end
      puts JSON.generate(result)
      exit_code
    end

    private

    def validate_watch_mode!
      return unless @options[:watch_enabled]
      return unless @options[:detach]

      raise OptionParser::InvalidOption, "--watch is only supported in foreground mode"
    end

    def validate_unique_id!(repo_root)
      existing = Harnex.read_registry(repo_root, @options[:id])
      return unless existing

      raise "harnex run: session #{@options[:id].inspect} is already active " \
            "(pid #{existing['pid']}, port #{existing['port']}). " \
            "Use a different --id or stop the existing session first."
    end

    # Duplicate-dispatch guard (issue #62): a retry/fix/fallback/superseding attempt
    # whose parent dispatch is still running would duplicate work in the same
    # checkout. Explicit --parent-dispatch-id only — the implicit HARNEX_ID
    # lineage of a live spawner must not trip this.
    def validate_live_parent_guard!(repo_root)
      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      kind = metadata["attempt_kind"].to_s
      parent_id = metadata["parent_dispatch_id"].to_s.strip

      if %w[retry fallback].include?(kind) && parent_id.empty?
        raise "harnex run: --attempt-kind #{kind} requires --parent-dispatch-id " \
              "so the duplicate-dispatch guard can verify the parent is not still running."
      end

      return if @options[:allow_live_parent]
      return if parent_id.empty?
      return unless LIVE_PARENT_GUARDED_KINDS.include?(kind)

      live = Harnex.active_sessions(repo_root, id: parent_id).first
      return unless live

      raise "harnex run: refusing #{kind} dispatch — parent dispatch #{parent_id.inspect} " \
            "is still running (pid #{live['pid']}, started #{live['started_at']}). " \
            "Wait for it (harnex wait --id #{parent_id} --until done), stop it, " \
            "or pass --allow-live-parent for intentional parallelism."
    end

    def check_checkout_lease!(cli_name, child_args, repo_root)
      adapter = Harnex.build_adapter(cli_name, child_args)
      pane_cwd = @options[:cwd] || @launch_cwd
      worker_cwd = session_child_cwd || (adapter.transport == :stdio_jsonl_rpc ? repo_root : pane_cwd)
      argv = apply_context(child_args)
      report = resolve_artifact_report(repo_root)
      claims = ArtifactReport.claims_path(report) if report
      @lease_admission = Leases.admit!(*[pane_cwd, worker_cwd, report, claims].compact, repo: repo_root,
                                      argv: argv, argv_cwd: worker_cwd, project_arg: adapter.project_argument(child_args),
                                      subcommand: adapter.subcommand_index(child_args))
      if report
        @options[:artifact_report] = @lease_admission.physical(report)
        unless @lease_admission.physical(claims) == ArtifactReport.claims_path(@options[:artifact_report])
          raise Leases::Refused, "refused: receipt and claims paths cannot be bound as a pair"
        end
      end
      @pane_cwd = @lease_admission.physical(pane_cwd)
      @worker_cwd = @lease_admission.physical(worker_cwd)
      @hook_cwd = @lease_admission.project_cwd || @worker_cwd
      @history_cwd = @options[:root] ? @lease_admission.physical(repo_root) : @pane_cwd
      bound = @lease_admission.argv
      if @options[:context] && bound.last != argv.last
        raise Leases::Refused, "refused: cannot bind a directory-valued context argument"
      end
      bound
    rescue Config::ConfigError => e
      raise OptionParser::InvalidOption, "harnex run: invalid config #{e.message}"
    end

    def stripped_lease_env
      (@lease_admission&.exempt_names || []).to_h { |name| [name, nil] }
    end

    def validate_repo_phase_policy!(repo_root)
      config = Harnex::Config.load_repo(repo_root)
      Harnex::Config.retention_limits(config: config)
      phase_config = config.phase
      return unless phase_config

      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      phase = metadata["phase"].to_s
      allowlist = phase_config.fetch("allowlist")
      # Harnex tags its own runs (the `harnex preflight` probe, lanes); repo
      # phase policy governs work phases.
      return if allowlist.include?(phase) || phase == Preflight::PHASE || Lanes::PHASES.include?(phase)

      policy = phase_config.fetch("policy")
      message = "harnex run: meta.phase #{phase.empty? ? '(none)' : phase.inspect} " \
                "is not allowlisted by #{config.path} " \
                "(allowed: #{allowlist.join(', ')}; policy: #{policy})"
      if policy == "warn"
        warn("harnex: warning: #{message}")
      else
        raise OptionParser::InvalidOption, message
      end
    rescue Harnex::Config::ConfigError => e
      raise OptionParser::InvalidOption, "harnex run: invalid config #{e.message}"
    end

    def validate_adapter!(adapter)
      configure_adapter_startup!(adapter)
      Session.validate_binary!(adapter.build_command)
      adapter.validate_runtime! if adapter.respond_to?(:validate_runtime!)
    end

    def configure_adapter_startup!(adapter)
      return unless adapter.respond_to?(:configure_startup)

      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      adapter.configure_startup(model: metadata["model"], effort: metadata["effort"])
    end

    def build_session(adapter, repo_root)
      configure_adapter_startup!(adapter)
      watch = Harnex.build_watch_config(@options[:watch], repo_root)
      Session.new(
        adapter: adapter,
        command: adapter.build_command,
        repo_root: repo_root,
        host: @options[:host],
        port: @options[:port],
        id: @options[:id],
        watch: watch,
        description: @options[:description],
        meta: @options[:meta],
        artifact_report_path: @options[:artifact_report],
        require_artifact_report: @options[:require_artifact_report],
        inbox_ttl: @options[:inbox_ttl],
        auto_stop: @options[:auto_stop],
        on_done: @options[:on_done],
        max_runtime_s: @options[:max_runtime_s],
        launch_cwd: history_cwd,
        child_cwd: @worker_cwd || session_child_cwd,
        hook_cwd: @hook_cwd,
        unset_env: @lease_admission&.exempt_names || [],
        on_worker_spawn: @lease_admission && -> { @lease_admission.close }
      )
    end

    def adapter_repo_path(cli_name, child_args)
      Harnex.build_adapter(cli_name, child_args).infer_repo_path(child_args)
    end

    def resolve_run_root(cli_name, child_args)
      return @options[:root] if @options[:root]
      return @options[:cwd] if @options[:cwd]

      Harnex.resolve_repo_root(adapter_repo_path(cli_name, child_args))
    end

    def history_cwd
      @history_cwd || @options[:root] || @options[:cwd] || @launch_cwd
    end

    def session_child_cwd
      return @options[:cwd] if @options[:cwd]
      return @launch_cwd if @options[:root]

      nil
    end

    def apply_context(child_args)
      return child_args unless @options[:context]

      context = "[harnex session id=#{@options[:id]}] #{@options[:context]}"
      child_args + [context]
    end

    # The tmux server cannot inherit a handoff pipe. Use a one-shot pane
    # option, scoped to this exact pane and launch, instead. The inner runner
    # publishes it only after acquiring its own locks; a dead/missing pane
    # releases the outer locks even if no registry will ever be written.
    def start_tmux_with_admission(args, shell_cmd, token)
      out, err, status = Open3.capture3(*args, "-P", "-F", '#{pane_id}', shell_cmd)
      pane = out.strip
      unless status.success? && pane.match?(/\A%\d+\z/)
        raise "tmux failed to create a pane for lease admission: #{err.strip}"
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TMUX_ADMISSION_TIMEOUT
      loop do
        info, status = Open3.capture2("tmux", "display-message", "-p", "-t", pane,
                                      '#{pane_id} #{pane_dead} #{@harnex_admission}', err: File::NULL)
        reported_pane, dead, acknowledgment = info.split
        if status.success? && reported_pane == pane
          return if acknowledgment == token
          break if dead == "1"
        else
          break
        end
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          system("tmux", "kill-pane", "-t", pane)
          raise "tmux pane #{pane} did not complete lease admission"
        end
        sleep 0.05
      end
      raise "tmux pane #{pane} exited before lease admission"
    ensure
      @lease_admission.close
    end

    def acknowledge_tmux_admission(token)
      pane = ENV["TMUX_PANE"]
      return unless token.match?(/\A[0-9a-f]{32}\z/) && pane&.match?(/\A%\d+\z/)

      unless system("tmux", "set-option", "-p", "-t", pane, TMUX_ADMISSION_OPTION, token)
        raise "tmux pane #{pane} could not acknowledge lease admission"
      end
    end

    def wait_for_registration(repo_root)
      deadline = Time.now + @options[:timeout]
      loop do
        registry = Harnex.read_registry(repo_root, @options[:id])
        return registry if registry
        return nil if Time.now >= deadline

        sleep 0.1
      end
    end

    def annotate_tmux_registry(registry)
      discovery = Harnex.tmux_pane_for_pid(registry["pid"])
      return registry unless discovery

      updated = registry.dup
      updated["tmux_target"] = discovery.fetch(:target)
      updated["tmux_session"] = discovery.fetch(:session_name)
      updated["tmux_window"] = discovery.fetch(:window_name)

      path = registry["registry_path"].to_s
      if !path.empty? && File.exist?(path)
        persisted = JSON.parse(File.read(path))
        Harnex.write_registry(path, persisted.merge(updated))
      end

      updated
    rescue JSON::ParserError
      registry
    end

    def registration_timeout(id)
      warn("harnex: detached session #{id} did not register within #{@options[:timeout]}s")
      124
    end

    def extract_wrapper_options(argv)
      cli_name = nil
      forwarded = []
      index = 0

      while index < argv.length
        arg = argv[index]
        case arg
        when "--"
          forwarded.concat(argv[(index + 1)..] || [])
          break
        when "-h", "--help"
          @options[:help] = true
        when "--id"
          index += 1
          @options[:id] = Harnex.normalize_id(required_option_value(arg, argv[index]))
        when /\A--id=(.+)\z/
          @options[:id] = Harnex.normalize_id(required_option_value("--id", Regexp.last_match(1)))
        when "--description"
          index += 1
          @options[:description] = required_option_value(arg, argv[index])
        when /\A--description=(.+)\z/
          @options[:description] = required_option_value("--description", Regexp.last_match(1))
        when "--detach"
          @options[:detach] = true
        when "--tmux"
          @options[:tmux] = true
          if tmux_name_arg?(argv, index, cli_name)
            index += 1
            @options[:tmux_name] = argv[index]
          end
        when /\A--tmux=(.+)\z/
          @options[:tmux] = true
          @options[:tmux_name] = Regexp.last_match(1)
        when "--host"
          index += 1
          @options[:host] = required_option_value(arg, argv[index])
        when /\A--host=(.+)\z/
          @options[:host] = required_option_value("--host", Regexp.last_match(1))
        when "--port"
          index += 1
          @options[:port] = Integer(required_option_value(arg, argv[index]))
        when /\A--port=(.+)\z/
          @options[:port] = Integer(required_option_value("--port", Regexp.last_match(1)))
        when "--watch"
          value = argv[index + 1]
          if value.nil? || value == "--" || wrapper_option_token?(value)
            @options[:watch_enabled] = true
          else
            index += 1
            @options[:watch] = required_option_value(arg, argv[index])
          end
        when /\A--watch=(.+)\z/
          @options[:watch] = required_option_value("--watch", Regexp.last_match(1))
        when "--watch-file"
          index += 1
          @options[:watch] = required_option_value(arg, argv[index])
        when /\A--watch-file=(.+)\z/
          @options[:watch] = required_option_value("--watch-file", Regexp.last_match(1))
        when "--stall-after"
          index += 1
          @options[:stall_after_s] = Harnex.parse_duration_seconds(
            required_option_value(arg, argv[index]),
            option_name: "--stall-after"
          )
          @options[:stall_after_explicit] = true
        when /\A--stall-after=(.+)\z/
          @options[:stall_after_s] = Harnex.parse_duration_seconds(
            required_option_value("--stall-after", Regexp.last_match(1)),
            option_name: "--stall-after"
          )
          @options[:stall_after_explicit] = true
        when "--max-resumes"
          index += 1
          @options[:max_resumes] = parse_non_negative_integer(
            required_option_value(arg, argv[index]),
            option_name: "--max-resumes"
          )
          @options[:max_resumes_explicit] = true
        when /\A--max-resumes=(.+)\z/
          @options[:max_resumes] = parse_non_negative_integer(
            required_option_value("--max-resumes", Regexp.last_match(1)),
            option_name: "--max-resumes"
          )
          @options[:max_resumes_explicit] = true
        when "--preset"
          index += 1
          @options[:preset] = required_option_value(arg, argv[index])
        when /\A--preset=(.+)\z/
          @options[:preset] = required_option_value("--preset", Regexp.last_match(1))
        when "--context"
          index += 1
          @options[:context] = required_option_value(arg, argv[index])
        when /\A--context=(.+)\z/
          @options[:context] = required_option_value("--context", Regexp.last_match(1))
        when "--context-file"
          index += 1
          @options[:context_file] = required_option_value(arg, argv[index])
        when /\A--context-file=(.+)\z/
          @options[:context_file] = required_option_value("--context-file", Regexp.last_match(1))
        when "--context-section"
          index += 1
          @options[:context_section] = required_option_value(arg, argv[index])
        when /\A--context-section=(.+)\z/
          @options[:context_section] = required_option_value("--context-section", Regexp.last_match(1))
        when "--auto-stop"
          @options[:auto_stop] = true
        when "--wait-done"
          @options[:wait_done] = true
        when "--owner-tag"
          index += 1
          @options[:owner_tag] = required_option_value(arg, argv[index])
        when /\A--owner-tag=(.+)\z/
          @options[:owner_tag] = Regexp.last_match(1)
        when "--wait-timeout"
          index += 1
          @options[:wait_timeout_s] = Harnex.parse_duration_seconds(
            required_option_value(arg, argv[index]), option_name: "--wait-timeout"
          )
        when /\A--wait-timeout=(.+)\z/
          @options[:wait_timeout_s] = Harnex.parse_duration_seconds(
            Regexp.last_match(1), option_name: "--wait-timeout"
          )
        when "--on-done"
          index += 1
          @options[:on_done] = required_option_value(arg, argv[index])
        when /\A--on-done=(.+)\z/
          @options[:on_done] = required_option_value("--on-done", Regexp.last_match(1))
        when "--max-runtime"
          index += 1
          @options[:max_runtime_s] = Harnex.parse_duration_seconds(
            required_option_value(arg, argv[index]), option_name: "--max-runtime"
          )
        when /\A--max-runtime=(.*)\z/
          @options[:max_runtime_s] = Harnex.parse_duration_seconds(
            Regexp.last_match(1), option_name: "--max-runtime"
          )
        when "--allow-live-parent"
          @options[:allow_live_parent] = true
        when "--require-attribution"
          @options[:require_attribution] = true
        when "--final-gate"
          index += 1
          @options[:final_gates] << required_option_value(arg, argv[index])
        when /\A--final-gate=(.+)\z/
          @options[:final_gates] << required_option_value("--final-gate", Regexp.last_match(1))
        when "--meta"
          index += 1
          @options[:meta] = parse_meta(required_option_value(arg, argv[index]))
        when /\A--meta=(.+)\z/
          @options[:meta] = parse_meta(required_option_value("--meta", Regexp.last_match(1)))
        when "--meta-file"
          index += 1
          @options[:meta_file] = required_option_value(arg, argv[index])
        when /\A--meta-file=(.+)\z/
          @options[:meta_file] = required_option_value("--meta-file", Regexp.last_match(1))
        when *TELEMETRY_FLAGS.keys
          index += 1
          @options[:telemetry][TELEMETRY_FLAGS.fetch(arg)] = required_option_value(arg, argv[index])
        when telemetry_equals_regex
          flag = "--#{Regexp.last_match(1)}"
          @options[:telemetry][TELEMETRY_FLAGS.fetch(flag)] = required_option_value(flag, Regexp.last_match(2))
        when "--artifact-report", "--validation-report"
          index += 1
          @options[:artifact_report] = required_option_value(arg, argv[index])
        when "--require-artifact-report"
          @options[:require_artifact_report] = true
        when /\A--artifact-report=(.+)\z/
          @options[:artifact_report] = required_option_value("--artifact-report", Regexp.last_match(1))
        when /\A--validation-report=(.+)\z/
          @options[:artifact_report] = required_option_value("--validation-report", Regexp.last_match(1))
        when "--cwd"
          index += 1
          @options[:cwd] = expand_existing_directory(required_option_value(arg, argv[index]), option_name: arg)
        when /\A--cwd=(.+)\z/
          @options[:cwd] = expand_existing_directory(required_option_value("--cwd", Regexp.last_match(1)), option_name: "--cwd")
        when "--root"
          index += 1
          @options[:root] = expand_existing_directory(required_option_value(arg, argv[index]), option_name: arg)
        when /\A--root=(.+)\z/
          @options[:root] = expand_existing_directory(required_option_value("--root", Regexp.last_match(1)), option_name: "--root")
        when "--timeout"
          index += 1
          @options[:timeout] = Float(required_option_value(arg, argv[index]))
        when /\A--timeout=(.+)\z/
          @options[:timeout] = Float(required_option_value("--timeout", Regexp.last_match(1)))
        when "--inbox-ttl"
          index += 1
          @options[:inbox_ttl] = Float(required_option_value(arg, argv[index]))
        when /\A--inbox-ttl=(.+)\z/
          @options[:inbox_ttl] = Float(required_option_value("--inbox-ttl", Regexp.last_match(1)))
        else
          reject_unknown_long_flag!(arg) if unknown_long_flag?(arg)
          if cli_name.nil?
            cli_name = arg
          else
            forwarded << arg
          end
        end
        index += 1
      end

      [cli_name, forwarded]
    end

    def telemetry_equals_regex
      @telemetry_equals_regex ||= /\A--(#{TELEMETRY_FLAGS.keys.map { |flag| Regexp.escape(flag.delete_prefix("--")) }.join("|")})=(.+)\z/
    end

    def unknown_long_flag?(arg)
      arg.start_with?("--")
    end

    def reject_unknown_long_flag!(arg)
      flag = arg.split("=", 2).first
      raise OptionParser::InvalidOption,
            "harnex run: unknown flag #{flag}; see harnex run --help"
    end

    def required_option_value(option_name, value)
      raise OptionParser::MissingArgument, option_name if value.nil?
      raise OptionParser::MissingArgument, option_name if value.match?(/\A-[A-Za-z]/)
      return value unless value.start_with?("--")

      flag = value.split("=", 2).first
      raise OptionParser::MissingArgument, option_name if KNOWN_FLAGS.include?(flag)

      value
    end

    def tmux_name_arg?(argv, index, cli_name)
      value = argv[index + 1]
      return false if value.nil? || value == "--" || wrapper_option_token?(value)
      return false if value.start_with?("--")
      return true if cli_name

      cli_candidate_after?(argv, index + 2)
    end

    def cli_candidate_after?(argv, index)
      while index < argv.length
        arg = argv[index]
        case arg
        when "--"
          return false
        when "-h", "--help", "--detach", "--tmux", "--auto-stop", "--require-artifact-report", "--require-attribution", "--allow-live-parent", "--wait-done"
          nil
        when /\A--tmux=/
          nil
        when *VALUE_FLAGS
          index += 1
        when /\A--(?:id|description|host|port|watch|watch-file|stall-after|max-resumes|context|context-file|context-section|meta|meta-file|artifact-report|validation-report|on-done|max-runtime|cwd|root|timeout|inbox-ttl|final-gate|wait-timeout|owner-tag)=/
          nil
        when telemetry_equals_regex
          nil
        when /\A--preset=/
          nil
        else
          return true
        end
        index += 1
      end

      false
    end

    def wrapper_option_token?(arg)
      KNOWN_FLAGS.include?(arg) ||
        arg == "-h" ||
        arg.start_with?(
          "--id=", "--description=", "--tmux=", "--host=", "--port=", "--watch=", "--watch-file=",
          "--stall-after=", "--max-resumes=", "--preset=", "--context=", "--context-file=",
          "--context-section=", "--meta=", "--meta-file=",
          "--artifact-report=", "--validation-report=", "--on-done=", "--max-runtime=", "--cwd=", "--root=", "--timeout=", "--inbox-ttl=",
          "--final-gate=", "--wait-timeout=", "--owner-tag=", *TELEMETRY_EQUALS_PREFIXES
        )
    end

    def resolve_watch_preset!
      preset_name = @options[:preset]
      return if preset_name.nil?

      unless @options[:watch_enabled]
        raise "harnex run: --preset requires --watch"
      end

      preset = WatchPresets.fetch(preset_name)
      unless preset
        valid = WatchPresets.valid_names.join(", ")
        raise "harnex run: unknown --preset #{preset_name.inspect} (valid: #{valid})"
      end

      @options[:stall_after_s] = preset[:stall_after_s] unless @options[:stall_after_explicit]
      @options[:max_resumes] = preset[:max_resumes] unless @options[:max_resumes_explicit]
    end

    def validate_wait_done!
      if @options[:wait_timeout_s] && !@options[:wait_done]
        raise OptionParser::InvalidOption, "harnex run: --wait-timeout requires --wait-done"
      end
      return unless @options[:wait_done]
      raise OptionParser::InvalidOption, "harnex run: --wait-done requires --context or --context-file" unless @options[:context]
      return if @options[:tmux] || @options[:detach]

      raise OptionParser::InvalidOption, "harnex run: --wait-done requires --tmux or --detach"
    end

    def validate_auto_stop_context!
      return unless @options[:auto_stop]
      return if @options[:context]

      raise OptionParser::InvalidOption, "harnex run: --auto-stop requires --context"
    end

    # Retained for compatibility with callers that still pass the strict flag.
    # Session now allocates a harness-owned default receipt path, so an explicit
    # --artifact-report path is no longer required.
    def validate_required_artifact_report!
      true
    end

    # Applied before --context validation so --auto-stop sees the file's text.
    def apply_meta_file!
      return unless @options[:meta_file]

      path = File.expand_path(@options[:meta_file], @launch_cwd)
      unless File.file?(path)
        raise OptionParser::InvalidOption, "harnex run: --meta-file not found: #{@options[:meta_file]}"
      end

      from_file = parse_meta(File.read(path), option_name: "--meta-file")
      @options[:meta] = from_file.merge(@options[:meta] || {})
    end

    # --context-file (#83): the brief's path and the hash of the text actually
    # sent ride in meta, so the started event and dispatch rows name the brief
    # that launched the lane. An explicit meta task_brief wins.
    def apply_context_file!
      if @options[:context_section] && !@options[:context_file]
        raise OptionParser::InvalidOption, "harnex run: --context-section requires --context-file"
      end
      return unless @options[:context_file]
      if @options[:context]
        raise OptionParser::InvalidOption, "harnex run: use --context or --context-file, not both"
      end

      brief = ContextFile.load(
        File.expand_path(@options[:context_file], @launch_cwd),
        section: @options[:context_section]
      )
      @options[:context] = brief[:text]
      provenance = { "context_file" => brief[:path], "context_sha256" => brief[:sha256] }
      provenance["context_section"] = brief[:section] if brief[:section]
      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      @options[:meta] = { "task_brief" => brief[:path] }.merge(metadata).merge(provenance)
    rescue ContextFile::Error => e
      raise OptionParser::InvalidOption, "harnex run: #{e.message}"
    end

    def apply_telemetry_options!
      explicit = @options[:telemetry]
      # A nested Harnex worker's session id identifies the worker itself,
      # which is intentionally not an eligible primary consumer. Nested
      # orchestration must name its external primary explicitly.
      primary = Harnex.ambient_owner_id.to_s
      return if explicit.empty? && primary.empty?

      # Capture the invoker before tmux switches to the server environment.
      # --meta / explicit flags win, including when the inner runner inherits
      # a stale PI_SESSION_ID from that server.
      defaults = primary.empty? ? {} : { "orchestration_session_id" => primary }
      @options[:meta] = defaults.merge(@options[:meta] || {}).merge(explicit)
    end

    # Resolved once, before tmux: the inner runner receives the tagged id in
    # meta and never re-derives it.
    def apply_owner_tag!
      return unless @options[:owner_tag]

      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      base = metadata["orchestration_session_id"] || Harnex.ambient_owner_id
      tagged = Harnex.tagged_owner_id(base, @options[:owner_tag])
      @options[:meta] = metadata.merge("orchestration_session_id" => tagged)
    rescue ArgumentError => e
      raise OptionParser::InvalidArgument, "harnex run: --owner-tag: #{e.message}"
    end

    # Gates travel in meta so tmux/detached children and dispatch rows carry
    # them without a second transport. --final-gate appends to meta's list.
    def apply_final_gates!
      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      declared = metadata["final_gates"]
      unless declared.nil? || (declared.is_a?(Array) && declared.all? { |gate| gate.is_a?(String) })
        raise OptionParser::InvalidOption, "harnex run: meta final_gates must be an array of command strings"
      end
      return if @options[:final_gates].empty?

      gates = Array(declared) + @options[:final_gates]
      if gates.any? { |gate| gate.strip.empty? }
        raise OptionParser::InvalidOption, "harnex run: --final-gate needs a non-empty command"
      end
      if gates.uniq.length > ArtifactReport::MAX_FINAL_GATES
        raise OptionParser::InvalidOption, "harnex run: at most #{ArtifactReport::MAX_FINAL_GATES} final gates"
      end

      @options[:meta] = metadata.merge("final_gates" => gates.uniq)
    end

    def validate_attempt_metadata!
      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      kind = metadata["attempt_kind"].to_s
      return if kind.empty? || Session::ATTEMPT_KINDS.include?(kind)

      raise OptionParser::InvalidOption,
            "harnex run: --attempt-kind must be one of #{Session::ATTEMPT_KINDS.join(', ')}"
    end

    def validate_orchestration_metadata!
      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      role = metadata["orchestration_role"].to_s
      return if role.empty? || Orchestration::ROLES.include?(role)

      raise OptionParser::InvalidOption,
            "harnex run: --orchestration-role must be one of #{Orchestration::ROLES.join(', ')}"
    end

    def validate_required_attribution!
      return unless @options[:require_attribution]

      metadata = @options[:meta].is_a?(Hash) ? @options[:meta] : {}
      missing = %w[project_id phase intent].select { |key| blank_value?(metadata[key]) }
      unless %w[queue_id entry_id issue plan].any? { |key| !blank_value?(metadata[key]) }
        missing << "one of queue_id/entry_id/issue/plan"
      end
      return if missing.empty?

      raise OptionParser::InvalidOption,
            "harnex run: --require-attribution missing #{missing.join(', ')}"
    end

    def blank_value?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def parse_non_negative_integer(value, option_name:)
      integer = Integer(value)
      raise OptionParser::InvalidArgument, "#{option_name} must be 0 or greater" if integer.negative?

      integer
    rescue ArgumentError
      raise OptionParser::InvalidArgument, "#{option_name} must be an integer"
    end

    def expand_existing_directory(value, option_name:)
      path = File.expand_path(value.to_s, @launch_cwd)
      return path if File.directory?(path)

      raise OptionParser::InvalidArgument, "#{option_name} must be an existing directory: #{value}"
    end

    def parse_meta(value, option_name: "--meta")
      parsed = JSON.parse(value)
      return parsed if parsed.is_a?(Hash)

      raise OptionParser::InvalidOption, "#{option_name} must be a JSON object"
    rescue JSON::ParserError => e
      raise OptionParser::InvalidOption, "#{option_name} must be valid JSON: #{e.message}"
    end

    def resolve_artifact_report(repo_root)
      configured = @options[:artifact_report]
      return nil if configured.nil?

      File.expand_path(configured, repo_root)
    end

    def default_inbox_ttl
      value = ENV["HARNEX_INBOX_TTL"]
      return Inbox::DEFAULT_TTL.to_f if value.nil? || value.strip.empty?

      Float(value)
    end
  end
end
