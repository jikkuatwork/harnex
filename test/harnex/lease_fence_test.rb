require_relative "../test_helper"
require "minitest/mock"
require "open3"
require "shellwords"
require "stringio"

class LeaseFenceTest < Minitest::Test
  CLI = [Gem.ruby, File.expand_path("../../bin/harnex", __dir__)].freeze
  EXEMPT_ENV = "HARNEX_TEST_LEASE_CHECKOUT"

  def setup
    @tmp = File.realpath(Dir.mktmpdir("harnex-lease"))
    @repo = File.join(@tmp, "repo")
    @state = File.join(@tmp, "state")
    @tmux_log = File.join(@tmp, "tmux.log")
    bin = File.join(@tmp, "bin")
    FileUtils.mkdir_p([@repo, bin])
    git("init", "-q", "-b", "main")
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init")
    %w[tmux pi opencode].each do |name|
      path = File.join(bin, name)
      File.write(path, "#!/bin/sh\necho '#{name}' >> '#{@tmux_log}'\nexit 1\n")
      File.chmod(0o755, path)
    end
    @env = { "HARNEX_STATE_DIR" => @state, "PATH" => "#{bin}:#{ENV.fetch('PATH')}", EXEMPT_ENV => nil }
    @lease = File.join(@repo, ".git", "runner.lease")
    config(leases: [{ file: File.basename(@lease), exempt_env: EXEMPT_ENV }])
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def test_delegate_run_and_read_only_ask_refuse_before_side_effects
    lease(checkout: @repo, pid: Process.pid)
    nested = File.join(@repo, "nested")
    Dir.mkdir(nested)
    exclude = File.join(@repo, ".git", "info", "exclude")
    before = File.read(exclude)
    assert_refused cli("delegate", "--cwd", nested, "Task"), pid: Process.pid
    assert_refused cli("run", "pi", "--tmux", "--cwd", nested, "--root", @tmp), pid: Process.pid
    assert_refused cli("ask", "--cwd", nested, "Question"), pid: Process.pid
    assert_equal before, File.read(exclude)
    assert_no_launch
  end

  def test_lease_without_pid_is_live_but_a_dead_pid_is_not
    lease(checkout: @repo)
    assert_refused cli("run", "pi", "--cwd", @repo)
    dead_pid = Process.spawn(Gem.ruby, "-e", "exit")
    Process.wait(dead_pid)
    lease(checkout: @repo, pid: dead_pid)
    assert_can_run
  end

  def test_eperm_also_counts_as_a_live_pid
    lease(checkout: @repo, pid: 1234)
    kill = ->(signal, pid) do
      assert_equal [0, 1234], [signal, pid]
      raise Errno::EPERM
    end
    Process.stub(:kill, kill) do
      assert_raises(Harnex::Leases::Refused) { Harnex::Leases.admit!(@repo) }
    end
  end

  def test_missing_file_and_config_without_leases_leave_launches_unchanged
    assert_can_run
    lease(checkout: @repo)
    config(lanes: { worktree_path: "../{name}" })
    assert_can_run
  end

  # Compatibility group: outputs and destinations below are the 0.30.2
  # behavior, including explicit Git redirection and adapter argv spelling.
  def test_no_lease_preserves_worker_argv_env_history_and_explicit_receipt
    config(lanes: { worktree_path: "../{name}" })
    side = argument_sibling
    %w[log run auth login project].each { |token| Dir.mkdir(File.join(side, token)) }
    env = { "GIT_DIR" => File.join(@repo, ".git"), "GIT_WORK_TREE" => @repo,
            "GIT_INDEX_FILE" => File.join(@repo, ".git", "index"), "GIT_COMMON_DIR" => File.join(@repo, ".git"),
            "GIT_CONFIG_COUNT" => "2", "GIT_CONFIG_KEY_0" => "core.worktree", "GIT_CONFIG_VALUE_0" => @repo,
            "GIT_CONFIG_KEY_1" => "safe.directory", "GIT_CONFIG_VALUE_1" => @repo,
            "GIT_CONFIG_PARAMETERS" => "'user.name'='legacy author'", "GIT_SSH_COMMAND" => "fake ssh" }
    exe = File.join(@tmp, "bin", "opencode")
    File.write(exe, <<~RUBY)
      #!#{Gem.ruby}
      require 'json'
      puts JSON.generate(argv: ARGV, cwd: Dir.pwd, env: ENV.to_h.slice(*#{env.keys.inspect}),
                         receipt: ENV['HARNEX_ARTIFACT_REPORT_PATH'], claims: ENV['HARNEX_ARTIFACT_CLAIMS_PATH'])
    RUBY
    expected_receipt = File.join(side, "reports", "proof.json")
    File.chmod(0o755, exe)
    args = %w[log run auth login --cwd=project --dir project --option=project]
    out, err, status = cli("run", exe, "--id", "legacy-argv", "--cwd", side, "--artifact-report", "reports/proof.json",
                           "--", *args, env: env)
    assert status.success?, out + err
    assert_equal({ "argv" => args, "cwd" => side, "env" => env, "receipt" => expected_receipt,
                   "claims" => "#{expected_receipt}.claims.json" }, JSON.parse(out.lines.last))
    assert_path_exists expected_receipt
    rows = File.readlines(File.join(@repo, ".harnex", "dispatch.jsonl")).map { |line| JSON.parse(line) }
    assert_equal %w[dispatch_start dispatch_end], rows.map { |row| row.fetch("record_type") }
    assert_equal expected_receipt, rows.first.fetch("artifact_report_path")
    refute rows.any? { |row| row.key?("dispatch_history_path") }
    refute_path_exists File.join(side, ".harnex", "dispatch.jsonl")
    refute_path_exists File.join(@state, "dispatch.jsonl")
  end

  def test_run_consumes_handoff_environment_only_with_a_lease_declaration
    env = { "HARNEX_LAUNCH_ADMISSION_FD" => "not an fd", "HARNEX_TMUX_ADMISSION_TOKEN" => "ambient token" }
    probe = "require 'json'; puts JSON.generate(ENV.to_h.slice(*#{env.keys.inspect}))"

    config(leases: [])
    out, err, status = cli("run", Gem.ruby, "--cwd", @repo, "--", "-e", probe, env: env)
    assert status.success?, out + err
    assert_equal env, JSON.parse(out.lines.last)

    config(leases: [{ file: File.basename(@lease) }])
    out, err, status = cli("run", Gem.ruby, "--cwd", @repo, "--", "-e", probe, env: env)
    assert status.success?, out + err
    assert_empty JSON.parse(out.lines.last)
  end

  def test_missing_receipt_path_keeps_tilde_user_component_literal
    report = "reports/~harnex_nonexistent_user/proof.json"
    [[], [{ file: File.basename(@lease) }]].each do |leases|
      config(leases: leases)
      path = File.join(@repo, report)
      out, err, status = cli("run", Gem.ruby, "--cwd", @repo, "--artifact-report", report, "--", "-e", "exit")
      assert status.success?, out + err
      assert_path_exists path
      FileUtils.rm_rf(File.join(@repo, "reports"))
    end
  end

  def test_no_lease_accepts_non_git_broken_link_separate_git_and_bare_layouts
    config(leases: [])
    side = argument_sibling
    File.write(File.join(side, ".git"), "gitdir: #{@tmp}/missing\n")
    assert_can_run(cwd: side)
    assert_can_run(cwd: @tmp)
    bare = File.join(@tmp, "bare-container", ".bare")
    FileUtils.mkdir_p(File.dirname(bare))
    git("clone", "-q", "--bare", @repo, bare)
    assert_can_run(cwd: File.dirname(bare))
    assert_can_run(cwd: bare)
    git("init", "-q", "--separate-git-dir", File.join(@tmp, "metadata"))
    assert_can_run
  end

  def test_no_lease_tmux_preserves_alias_tokens_hook_cwd_and_default_receipt
    config(leases: [])
    side = argument_sibling
    link = File.join(@tmp, "work-alias")
    File.symlink(side, link)
    %w[run log auth login].each { |token| Dir.mkdir(File.join(side, token)) }
    simulate_tmux_pane
    key = "GIT_SSH_COMMAND"
    probe = "require 'json'; puts JSON.generate([ARGV, Dir.pwd, ENV.fetch(#{key.inspect}), ENV.fetch('HARNEX_ARTIFACT_REPORT_PATH')])"
    marker = File.join(@tmp, "hook-cwd")
    cli("run", Gem.ruby, "--tmux", "--cwd", link, "--root", @repo, "--id", "legacy-tmux",
        "--on-done", "pwd -P > #{Shellwords.escape(marker)}", "--", "-e", probe, "--", "run", "log", "auth", "login",
        env: { key => "legacy ssh" })
    record = File.readlines(@tmux_log).find { |line| line.start_with?("[[") }
    refute_nil record, File.read(@tmux_log)
    argv, cwd, ssh, receipt = JSON.parse(record)
    assert_equal [%w[run log auth login], side, "legacy ssh"], [argv, cwd, ssh]
    assert eventually(3) { File.file?(marker) }
    assert_equal @repo, File.read(marker).strip
    row = JSON.parse(File.readlines(File.join(@repo, ".harnex", "dispatch.jsonl")).first)
    assert_equal "legacy-tmux", row.fetch("id")
    expected = Harnex::ArtifactReport.default_path(repo_root: @repo, id: "legacy-tmux", session_id: row.fetch("session_id"))
    assert_equal File.join(@state, "receipts", File.basename(expected)), receipt
    assert_path_exists receipt
  end

  def test_unreadable_lease_fails_closed_on_main_checkout
    ["{broken json", JSON.generate(checkout: "relative"), :directory].each do |contents|
      contents == :directory ? Dir.mkdir(@lease) : File.write(@lease, contents)
      assert_refused cli("ask", "--cwd", @repo, "Question"), unreadable: true
      FileUtils.rm_rf(@lease)
    end
    assert_no_launch
  end

  def test_matching_exemption_does_not_allow_launches
    lease(checkout: @repo)
    env = { EXEMPT_ENV => @repo }
    assert_refused cli("run", "pi", "--cwd", @repo, env: env)
    assert_refused cli("delegate", "--cwd", @repo, "Task", env: env)
    assert_refused cli("ask", "--cwd", @repo, "Question", env: env)
    assert_no_launch
  end

  def test_launch_strips_exemption_even_when_no_lease_is_live
    simulate_tmux_pane
    check_env = "puts ENV.key?(#{EXEMPT_ENV.inspect}) ? 'exemption present' : 'exemption absent'"
    cli("run", Gem.ruby, "--tmux", "--cwd", @repo, "--", "-e", check_env)
    log = File.read(@tmux_log)
    assert_includes log, "exemption absent"
    refute_includes log, "exemption present"
    assert_can_run(env: { EXEMPT_ENV => @repo }, probe: "abort 'exemption leaked' if ENV.key?(#{EXEMPT_ENV.inspect})")
  end

  def test_git_discovery_ignores_redirected_metadata
    other = File.join(@tmp, "other")
    git("init", "-q", other)
    side = File.join(@tmp, "side")
    git("worktree", "add", "-qb", "side", side)
    lease(checkout: side)
    [:GIT_DIR, :GIT_COMMON_DIR].each do |name|
      assert_refused cli("run", "pi", "--cwd", side, env: { name.to_s => File.join(other, ".git") }), checkout: side
    end
    assert_no_launch
  end

  def test_workers_version_probes_and_completion_hooks_lose_git_redirects
    lease(checkout: @repo)
    side = argument_sibling
    env = { "GIT_DIR" => File.join(@repo, ".git"), "GIT_WORK_TREE" => @repo,
            "GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "core.worktree", "GIT_CONFIG_VALUE_0" => @repo }
    log = File.join(@tmp, "redirects")
    executable = File.join(@tmp, "bin", "check-env")
    File.write(executable, <<~RUBY)
      #!#{Gem.ruby}
      bad = #{env.keys.inspect}.select { |key| ENV.key?(key) }
      File.open(#{log.inspect}, "a") { |io| io.puts(([ARGV.first || "worker"] + bad).join(" ")) }
      puts "version 1.0" if ARGV.first == "--version"
      exit(bad.empty? ? 0 : 1)
    RUBY
    File.chmod(0o755, executable)
    hook = "#{Shellwords.escape(executable)} hook"
    out, err, status = cli("run", executable, "--cwd", side, "--root", @repo, "--on-done", hook, env: env)
    assert status.success?, out + err
    assert eventually(3) { File.file?(log) && File.readlines(log).length >= 3 }
    assert_equal %w[--version hook worker], File.readlines(log, chomp: true).sort
  end

  def test_receipt_observes_the_same_git_checkout_and_config_as_the_worker
    lease(checkout: @repo)
    side = argument_sibling
    base = git("rev-parse", "HEAD", dir: side).chomp
    report = File.join(@tmp, "proof.json")
    parameters = %q('user.name'='O'\''Brien' 'core.worktree'='/bad path' 'credential.helper'='cache' 'core.quotePath'='false')
    env = { "GIT_DIR" => File.join(@repo, ".git"), "GIT_WORK_TREE" => @repo, "GIT_COMMON_DIR" => File.join(@repo, ".git"),
            "GIT_INDEX_FILE" => File.join(@repo, ".git", "index"), "GIT_CONFIG_PARAMETERS" => parameters,
            "GIT_CONFIG_COUNT" => "3", "GIT_CONFIG_KEY_0" => "safe.directory", "GIT_CONFIG_VALUE_0" => side,
            "GIT_CONFIG_KEY_1" => "core.worktree", "GIT_CONFIG_VALUE_1" => @repo,
            "GIT_CONFIG_KEY_2" => "user.email", "GIT_CONFIG_VALUE_2" => "test@example.test",
            "GIT_SSH_COMMAND" => "test ssh", "GIT_AUTHOR_NAME" => "External Author" }
    probe = <<~'RUBY'
      require 'json'
      config = %w[user.name user.email safe.directory credential.helper core.quotePath core.worktree].to_h do |key|
        [key, IO.popen(["git", "config", "--get", key], &:read).strip]
      end
      File.write('observed.txt', 'worker change')
      abort unless system('git', 'add', 'observed.txt') && system('git', 'commit', '-qm', 'observe worker')
      puts JSON.generate(config.merge('ssh' => ENV['GIT_SSH_COMMAND'], 'author' => ENV['GIT_AUTHOR_NAME']))
    RUBY
    out, err, status = cli("run", Gem.ruby, "--cwd", side, "--root", @repo, "--artifact-report", report,
                           "--", "-e", probe, env: env)
    assert status.success?, out + err
    assert_equal({ "user.name" => "O'Brien", "user.email" => "test@example.test", "safe.directory" => side,
                   "credential.helper" => "cache", "core.quotePath" => "false", "core.worktree" => "",
                   "ssh" => "test ssh", "author" => "External Author" }, JSON.parse(out.lines.last))
    head = git("rev-parse", "HEAD", dir: side).chomp
    refute_equal base, head
    assert_equal base, git("rev-parse", "HEAD").chomp
    git_observation = JSON.parse(File.read(report)).dig("observed", "git")
    assert_equal [base, head, 1], git_observation.values_at("start_sha", "end_sha", "commits")
  end

  def test_git_discovery_failure_refuses_a_checkout_with_declared_leases
    FileUtils.rm_rf(File.join(@repo, ".git"))
    out, err, status = cli("delegate", "--cwd", @repo, "Task")
    refute status.success?
    assert_empty out
    assert_match(/\Aharnex: refused: .*cannot verify Git layout for lease runner\.lease.*\n\z/, err)
    assert_no_launch
  end

  def test_invalid_nested_git_directory_cannot_borrow_the_parent_common_directory
    nested = File.join(@repo, "nested")
    FileUtils.mkdir_p([File.join(nested, ".git"), File.join(nested, ".harnex")])
    File.write(File.join(nested, ".harnex", "config.json"), JSON.generate(leases: [{ file: "nested.lease" }]))
    assert_equal @repo, git("rev-parse", "--show-toplevel", dir: nested).chomp
    out, err, status = cli("run", "pi", "--cwd", nested)
    refute status.success?
    assert_empty out
    assert_match(/\Aharnex: refused: .*cannot verify Git layout for lease nested\.lease.*\n\z/, err)
    assert_no_launch
  end

  def test_separate_git_directory_with_declared_lease_fails_closed_and_names_holder
    metadata = File.join(@tmp, "metadata")
    git("init", "-q", "--separate-git-dir", metadata)
    side = argument_sibling
    @lease = File.join(metadata, File.basename(@lease))
    git("config", "core.worktree", @repo)
    lease(checkout: @repo, pid: Process.pid)
    [@repo, side].each do |cwd|
      out, err, status = cli("run", "pi", "--cwd", cwd)
      assert_empty out
      refute status.success?
      assert_includes err, "cannot verify Git layout for lease runner.lease; holder PID #{Process.pid}"
    end
    assert_no_launch
  end

  def test_adapter_project_dir_is_a_target_even_with_explicit_cwd_and_root
    lease(checkout: @repo)
    caller = File.join(@tmp, "caller")
    Dir.mkdir(caller)
    [["--dir", @repo], ["--model", "test/model", "--dir=repo"]].each do |agent_args|
      assert_refused cli("run", "opencode", "--cwd", @tmp, "--root", @tmp, "--", *agent_args, cwd: caller), argument: agent_args.last
    end
    sibling = File.join(@tmp, "sibling")
    git("worktree", "add", "-qb", "sibling", sibling)
    executable = File.join(@tmp, "bin", "opencode")
    assert_refused cli("run", executable, "--tmux", "--cwd", sibling, "--", "--dir", @repo, cwd: sibling), argument: @repo
    assert_no_launch
  end

  def test_opencode_subcommand_is_not_a_project_even_if_a_directory_has_that_name
    lease(checkout: @repo)
    side = argument_sibling
    File.symlink(@repo, File.join(side, "run"))
    opencode = File.join(@tmp, "bin", "opencode")
    File.write(opencode, "#!/bin/sh\n[ \"$1\" = run ] && [ \"$2\" = prompt ]\n")
    out, err, status = cli("run", opencode, "--cwd", side, "--", "run", "prompt")
    assert status.success?, out + err
    assert_refused cli("run", opencode, "--cwd", side, "--", "run", "--dir=#{@repo}", "prompt"),
                   argument: "--dir=#{@repo}"
  end

  def test_generic_directory_arguments_are_refused_before_tmux
    lease(checkout: @repo)
    sibling = argument_sibling
    nested = File.join(@repo, "nested")
    Dir.mkdir(nested)
    link = File.join(sibling, "outside-alias")
    File.symlink(nested, link)
    File.symlink(sibling, File.join(@repo, "inside-alias"))
    [
      ["--cwd", @repo], ["-C", "../repo"], ["--cwd=#{@repo}"], ["--cwd", "outside-alias"]
    ].each do |args|
      assert_refused cli("run", Gem.ruby, "--tmux", "--cwd", sibling, "--", *args, env: { "HOME" => @tmp }),
                     argument: args.last
    end
    assert_no_launch
  end

  def test_chained_git_directories_are_resolved_in_order
    lease(checkout: @repo)
    side = argument_sibling
    Dir.mkdir(File.join(side, "nested"))
    out, err, status = cli("run", "git", "--cwd", @tmp, "--", "-C", "argument-sibling", "-C", "nested",
                           "rev-parse", "--show-toplevel")
    assert status.success?, out + err
    assert_includes out, side
    assert_refused cli("run", "git", "--tmux", "--cwd", side, "--", "-C", "nested", "-C", "../../repo", "status"),
                   argument: "../../repo"
    refute_path_exists @tmux_log
  end

  def test_git_c_chain_with_relative_redirect_is_refused_only_under_lease
    side = argument_sibling
    args = ["run", "git", "--cwd", @tmp, "--", "-c", "core.quotePath=false", "-C", side,
            "--work-tree=.", "rev-parse", "--show-toplevel"]
    lease(checkout: @repo)
    out, err, status = cli(*args)
    refute status.success?
    assert_empty out
    assert_includes err, "cannot admit Git -C with relative --git-dir or --work-tree"
    refute_path_exists @state

    config(leases: [])
    out, err, status = cli(*args)
    assert status.success?, out + err
    assert_includes out, side
  end

  def test_generic_argv_can_pass_files_prose_and_sibling_directories
    lease(checkout: @repo)
    sibling = argument_sibling
    file = File.join(@repo, "readme.txt")
    File.write(file, "read-only reference")
    args = [file, "--file=#{file}", "Read the notes from #{@repo} when ready.", sibling,
            "-n5", "-msome prose", "-C#{sibling}", "x" * 10_000]
    marker = File.join(@tmp, "received.json")
    probe = "require 'json'; File.write(#{marker.inspect}, JSON.generate(ARGV))"
    out, err, status = cli("run", Gem.ruby, "--cwd", sibling, "--", "-e", probe, "--", *args)
    assert status.success?, out + err
    assert_equal args, JSON.parse(File.read(marker))
  end

  def test_argument_directory_uses_the_same_lock_as_the_working_directory
    lock = configure_lock
    sibling = argument_sibling
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      out, err, status = cli("run", Gem.ruby, "--tmux", "--cwd", sibling, "--", "--cwd=#{@repo}")
      refute status.success?
      assert_empty out
      assert_includes err, "#{@repo} is leased (lock #{File.basename(lock)} held); holder unknown"
      assert_includes err, "argument \"--cwd=#{@repo}\" targets this checkout; lease runner.lease"
    end
    assert_no_launch
  end

  def test_cwd_symlink_pointing_into_checkout_is_refused
    lease(checkout: @repo)
    nested = File.join(@repo, "nested")
    Dir.mkdir(nested)
    alias_path = File.join(@tmp, "alias")
    File.symlink(nested, alias_path)
    assert_refused cli("ask", "--cwd", alias_path, "Question")
    assert_no_launch
  end

  def test_default_nested_worktree_is_refused_but_sibling_template_can_launch
    lease(checkout: @repo)
    assert_refused cli("delegate", "--cwd", @repo, "--worktree", "nested", "Task")
    refute_path_exists File.join(@repo, ".harnex", "worktrees")
    assert_equal "main\n", git("branch", "--format=%(refname:short)")
    assert_no_launch

    config(leases: [{ file: "runner.lease" }], lanes: { worktree_path: "../{name}" })
    probe = File.join(@tmp, "probe.rb")
    File.write(probe, 'puts %q({"ok":true})')
    out = StringIO.new
    err = StringIO.new
    delegate = Harnex::Delegate.new(["--cwd", @repo, "--no-wait", "--worktree", "sibling", "Task"],
                                   out: out, err: err, harnex_command: [Gem.ruby, probe])
    assert_equal 0, delegate.run, err.string
    assert_path_exists File.join(@tmp, "sibling", ".git")
    # Check the real Runner too: --root points at the leased checkout, but its pane does not.
    assert_can_run(cwd: File.join(@tmp, "sibling"), root: @repo)
  ensure
    lane = Harnex::Lanes.load(@repo, "sibling")
    Harnex::Lanes.forget(lane) if lane
  end

  def test_delegate_does_not_refresh_the_leased_main_index_when_warning
    config(leases: [{ file: File.basename(@lease) }], lanes: { worktree_path: "../{name}" })
    lease(checkout: @repo)
    tracked = File.join(@repo, "tracked")
    File.write(tracked, "unchanged\n")
    old = Time.at(1_600_000_000)
    File.utime(old, old, tracked)
    git("add", "tracked")
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "track file")
    File.utime(old + 10, old + 10, tracked) # Stale stat data, but unchanged content.
    File.write(File.join(@repo, "dirty"), "untracked\n")
    index = File.join(@repo, ".git", "index")
    before = File.binread(index)

    probe = File.join(@tmp, "probe.rb")
    File.write(probe, 'puts %q({"ok":true})')
    err = StringIO.new
    delegate = Harnex::Delegate.new(%W[--cwd #{@repo} --no-wait --worktree sibling Task],
                                   out: StringIO.new, err: err, harnex_command: [Gem.ruby, probe])
    assert_equal 0, delegate.run, err.string
    assert_includes err.string, "the main checkout has"
    assert_equal before, File.binread(index), "git status refreshed the leased index"
  ensure
    lane = Harnex::Lanes.load(@repo, "sibling")
    Harnex::Lanes.forget(lane) if lane
  end

  def test_sibling_delegate_skips_removing_a_leased_merged_worktree
    leased = File.join(@tmp, "merged")
    git("worktree", "add", "-qb", "harnex/merged", leased)
    base = git("rev-parse", "HEAD").chomp
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "lane", dir: leased)
    git("merge", "--ff-only", "harnex/merged")
    lane = { "name" => "merged", "state" => "done", "repo_root" => @repo, "run_root" => @repo,
             "base_sha" => base, "branch" => "harnex/merged", "worktree" => leased }
    save = Harnex::Lanes.save(lane)
    assert Harnex::Lanes.sweepable?(save)
    lock = configure_lock
    lease(checkout: leased, pid: Process.pid)
    probe = File.join(@tmp, "probe.rb")
    File.write(probe, 'puts %q({"ok":true})')
    err = StringIO.new
    delegate = Harnex::Delegate.new(%W[--cwd #{argument_sibling} --no-wait --name sweep-probe Task],
                                   out: StringIO.new, err: err, harnex_command: [Gem.ruby, probe])
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      assert_equal 0, delegate.run, err.string
      assert_path_exists leased
      assert_equal "done", Harnex::Lanes.load(@repo, "merged").fetch("state")
    end
    File.unlink(@lease)
    assert_equal ["merged"], Harnex::Lanes.sweep_merged(@repo)
    refute_path_exists leased
  ensure
    %w[merged sweep-probe].each do |name|
      record = Harnex::Lanes.load(@repo, name)
      Harnex::Lanes.forget(record) if record
    end
  end

  def test_sibling_worker_routes_both_dispatch_rows_out_of_its_leased_attribution_root
    side = argument_sibling
    lease(checkout: @repo)
    id = "sibling-history"
    local = File.join(@repo, ".harnex", "dispatch.jsonl")
    File.write(local, "") # The canonical unfenced stream already exists.
    out, err, status = cli("run", Gem.ruby, "--cwd", side, "--root", @repo, "--id", id,
                           "--", "-e", "abort unless ENV['HARNEX_SESSION_REPO_ROOT'] == #{@repo.inspect}")
    assert status.success?, out + err
    assert_empty File.read(local)
    global = File.join(@state, "dispatch.jsonl")
    rows = File.readlines(global).map { |line| JSON.parse(line) }
    assert_equal %w[dispatch_start dispatch_end], rows.map { |row| row.fetch("record_type") }
    assert_equal [global, global], rows.map { |row| row.fetch("dispatch_history_path") }
    assert_equal @repo, rows.first.fetch("repo_root")
    assert_equal rows.first.fetch("session_id"), rows.last.fetch("session_id")
    File.unlink(@lease)
    config(leases: []) # Resolution must not depend on the lease still being declared.
    out, err, status = Open3.capture3(@env, Gem.ruby, "-I", File.expand_path("../../lib", __dir__), "-rharnex", "-e",
                                     'puts JSON.generate(Harnex::TerminalStatus.resolve(id: ARGV[0], repo_root: ARGV[1]))', id, @repo)
    assert status.success?, err
    assert_equal id, JSON.parse(out).fetch("id")
  end

  def test_run_admits_receipt_and_claims_before_creating_either
    side = argument_sibling
    lease(checkout: @repo)
    first = File.join(@repo, "new", "receipt.json")
    assert_refused cli("run", Gem.ruby, "--tmux", "--cwd", side, "--artifact-report", first)
    refute_path_exists File.dirname(first)

    second = File.join(side, "receipt.json")
    target = File.join(@repo, "claims.json")
    File.write(target, "keep")
    claims = Harnex::ArtifactReport.claims_path(second)
    File.symlink(target, claims)
    assert_refused cli("run", Gem.ruby, "--tmux", "--cwd", side, "--artifact-report", second)
    refute_path_exists second
    assert_equal "keep", File.read(target)
    assert_no_launch
  end

  def test_tmux_and_its_inner_worker_use_the_admitted_physical_cwd
    lease(checkout: @repo)
    safe = File.join(@tmp, "safe")
    Dir.mkdir(safe)
    cwd = File.join(@tmp, "alias")
    File.symlink(safe, cwd)
    runner = Harnex::Runner.new([Gem.ruby, "--tmux", "--cwd", cwd, "--root", @repo])
    runner.define_singleton_method(:wait_for_registration) { |_| { "pid" => Process.pid, "port" => 43210 } }
    runner.define_singleton_method(:annotate_tmux_registry) { |registry| registry }
    called = false
    launch = ->(*args) do
      called = true
      File.unlink(cwd)
      File.symlink(@repo, cwd)
      assert_equal safe, args.fetch(args.index("-c") + 1)
      inner = Shellwords.split(args.last)
      assert_equal safe, inner.fetch(inner.index("--cwd") + 1)
      true
    end
    runner.stub(:system, launch) { capture_io { assert_equal 0, runner.run } }
    assert called, "tmux was not reached"
  end

  def test_foreground_worker_uses_the_admitted_physical_cwd
    lease(checkout: @repo)
    safe = File.join(@tmp, "safe")
    Dir.mkdir(safe)
    cwd = File.join(@tmp, "alias")
    File.symlink(safe, cwd)
    marker = File.join(@tmp, "worker-cwd")
    runner = Harnex::Runner.new([Gem.ruby, "--cwd", cwd, "--root", @repo, "--", "-e", "File.write(ARGV[0], Dir.pwd)", marker])
    retarget = ->(_root) do
      File.unlink(cwd)
      File.symlink(@repo, cwd)
    end
    runner.stub(:validate_repo_phase_policy!, retarget) { capture_io { assert_equal 0, runner.run } }
    assert_equal safe, File.read(marker)
  end

  def test_foreground_binds_only_explicit_directory_options_under_a_lease
    lease(checkout: @repo)
    side = argument_sibling
    link = File.join(@tmp, "argument-link")
    File.symlink(side, link)
    executable = File.join(@tmp, "bin", "argv-probe")
    File.write(executable, "#!#{Gem.ruby}\nrequire 'json'; puts JSON.generate(ARGV)\n")
    File.chmod(0o755, executable)
    args = [link, "--cd=#{link}", "--cwd=#{link}", "--cwd", link, "--", "--cwd=#{link}"]
    out, err, status = cli("run", executable, "--cwd", @tmp, "--", *args)
    assert status.success?, out + err
    assert_equal [link, "--cd=#{link}", "--cwd=#{side}", "--cwd", side, "--", "--cwd=#{link}"], JSON.parse(out.lines.last)
  end

  def test_worktree_creation_uses_the_admitted_physical_destination
    lease(checkout: @repo)
    safe = File.join(@tmp, "safe")
    Dir.mkdir(safe)
    link = File.join(@tmp, "worktree-link")
    File.symlink(safe, link)
    config(leases: [{ file: File.basename(@lease) }], lanes: { worktree_path: "../worktree-link/{name}" })
    probe = File.join(@tmp, "probe.rb")
    File.write(probe, 'puts %q({"ok":true})')
    original = Harnex::Lanes.method(:create_worktree)
    retarget = ->(*args, **options) do
      File.unlink(link)
      File.symlink(@repo, link)
      original.call(*args, **options)
    end
    err = StringIO.new
    delegate = Harnex::Delegate.new(%W[--cwd #{@repo} --no-wait --worktree pinned Task],
                                   out: StringIO.new, err: err, harnex_command: [Gem.ruby, probe])
    code = Harnex::Lanes.stub(:create_worktree, retarget) { delegate.run }
    assert_equal 0, code, err.string
    assert_path_exists File.join(safe, "pinned", ".git")
    refute_path_exists File.join(@repo, "pinned")
  ensure
    lane = Harnex::Lanes.load(@repo, "pinned")
    Harnex::Lanes.forget(lane) if lane
  end

  def test_delegate_rollback_readmits_and_keeps_newly_leased_worktree
    config(leases: [{ file: "runner.lease" }], lanes: { worktree_path: "../{name}" })
    worktree = File.join(@tmp, "rollback")
    probe = File.join(@tmp, "failure.rb")
    File.write(probe, <<~RUBY)
      require 'json'
      File.write(#{@lease.inspect}, JSON.generate(checkout: #{worktree.inspect}, pid: #{Process.pid}))
      abort 'simulated launch failure'
    RUBY
    err = StringIO.new
    delegate = Harnex::Delegate.new(%W[--cwd #{@repo} --no-wait --worktree rollback Task],
                                   out: StringIO.new, err: err, harnex_command: [Gem.ruby, probe])
    assert_equal 1, delegate.run, err.string
    assert_path_exists File.join(worktree, ".git")
    assert_includes err.string, "holder PID #{Process.pid}"
    assert_includes err.string, "kept worktree for recovery at #{worktree}"
  end

  def test_no_lease_delegate_rollback_still_removes_worktree_and_branch
    config(lanes: { worktree_path: "../{name}" })
    probe = File.join(@tmp, "failure.rb")
    File.write(probe, "abort 'simulated launch failure'\n")
    err = StringIO.new
    delegate = Harnex::Delegate.new(%W[--cwd #{@repo} --no-wait --worktree rollback Task],
                                   out: StringIO.new, err: err, harnex_command: [Gem.ruby, probe])
    assert_equal 1, delegate.run, err.string
    refute_path_exists File.join(@tmp, "rollback")
    assert_equal "main\n", git("branch", "--format=%(refname:short)")
    assert_nil Harnex::Lanes.load(@repo, "rollback")
  end

  def test_bare_layout_uses_the_common_directory_and_fails_closed_on_main
    common = File.join(@tmp, ".bare")
    main = File.join(@tmp, "main-checkout")
    side = File.join(@tmp, "side-checkout")
    git("clone", "-q", "--bare", @repo, common)
    git("worktree", "add", "-q", main, "main", dir: common)
    git("worktree", "add", "-qb", "side", side, dir: common)
    @repo = main
    @lease = File.join(common, File.basename(@lease))
    config(leases: [{ file: File.basename(@lease) }])
    lease(checkout: side)
    assert_refused cli("run", "pi", "--cwd", side), checkout: side
    File.write(@lease, "broken")
    assert_refused cli("run", "pi", "--cwd", main), unreadable: true
    assert_no_launch
    assert_can_run(cwd: side)
  end

  def test_worktree_template_inside_leased_sibling_refuses_from_outside
    side = File.join(@tmp, "leased-side")
    git("worktree", "add", "-qb", "side", side)
    lease(checkout: side)
    # A missing destination whose existing ancestor symlinks into the leased worktree.
    File.symlink(side, File.join(@tmp, "through-link"))
    config(leases: [{ file: "runner.lease" }], lanes: { worktree_path: "../through-link/new/{name}" })
    assert_refused cli("delegate", "--cwd", @repo, "--worktree", "blocked", "Task"), checkout: side
    refute_path_exists File.join(side, "new")
    assert_equal "main\nside\n", git("branch", "--format=%(refname:short)")
    assert_no_launch
    # A linked worktree need not have its own copy of the main config.
    assert_refused cli("run", "pi", "--cwd", side), checkout: side
  end

  def test_preflight_refuses_before_writing_the_probe
    lease(checkout: @repo)
    task_root = File.join(@tmp, "task-root")
    assert_refused cli("preflight", "pi", "--cwd", @repo, "--task-root", task_root)
    assert_refused cli("preflight", Gem.ruby, "--cwd", @tmp, "--task-root", task_root, "--", "--cwd=#{@repo}"),
                   argument: "--cwd=#{@repo}"
    assert_refused cli("preflight", Gem.ruby, "--cwd", @tmp, "--task-root", File.join(@repo, "output"))
    refute_path_exists task_root
    assert_no_launch
  end

  def test_reply_relaunch_is_refused_without_mutating_lane_state
    lease(checkout: @repo)
    [nil, "saved-session"].each do |session|
      lane = { "name" => "finished", "kind" => "delegate", "state" => "done", "repo_root" => @repo,
               "run_root" => @repo, "cwd" => @repo, "agent_session_id" => session, "turns" => 1 }
      record = record_lane(lane)
      assert_refused cli("reply", "finished", "--no-wait", "Follow up", cwd: @repo, env: { EXEMPT_ENV => @repo })
      assert_equal lane, JSON.parse(File.read(record))
    end
    refute_path_exists @tmux_log
  end

  def test_reply_to_live_worker_sends_without_launch_admission
    lease(checkout: @repo)
    lane = { "name" => "working", "kind" => "delegate", "state" => "running", "repo_root" => @repo,
             "run_root" => @repo, "cwd" => @repo }
    probe = File.join(@tmp, "send.rb")
    File.write(probe, 'abort unless ARGV.first == "send"; puts %q({"after_seq":42})')
    Harnex::Lanes.stub(:resolve, lane) do
      Harnex::Lanes.stub(:live?, true) do
        Harnex::Lanes.stub(:save, ->(record) { assert_equal 42, record.fetch("after_seq") }) do
          command = Harnex::Reply.new(%w[working --no-wait message], out: StringIO.new, err: StringIO.new,
                                     harnex_command: [Gem.ruby, probe])
          assert_equal 0, command.run
        end
      end
    end
  end

  def test_land_refuses_before_committing_leftovers_and_discard_is_allowed
    side = File.join(@tmp, "landing")
    git("worktree", "add", "-qb", "harnex/landing", side)
    File.write(File.join(side, "uncommitted.txt"), "keep this untouched")
    lane = { "name" => "landing", "state" => "done", "branch" => "harnex/landing", "cwd" => side,
             "repo_root" => @repo, "run_root" => @repo, "worktree" => side, "turns" => 1 }
    lane_file = record_lane(lane)
    head = git("rev-parse", "HEAD")
    lease(checkout: @repo)
    assert_refused cli("land", "landing", cwd: side)
    assert_equal head, git("rev-parse", "HEAD", dir: side)
    assert_equal head, git("rev-parse", "HEAD")
    assert_equal lane, JSON.parse(File.read(lane_file))
    assert_path_exists side
    out, err, status = cli("discard", "landing", cwd: side)
    assert status.success?, out + err
    refute_path_exists side
  end

  def test_land_exempts_only_the_exact_checkout_named_in_the_environment
    side, = prepare_land(@repo)
    lease(checkout: @repo)
    assert_refused cli("land", "landing", cwd: side, env: { EXEMPT_ENV => side })
    alias_path = File.join(@tmp, "alias")
    File.symlink(@repo, alias_path)
    out, err, status = cli("land", "landing", cwd: side, env: { EXEMPT_ENV => alias_path })
    assert status.success?, out + err
    refute_path_exists side
    assert_path_exists File.join(@repo, "uncommitted.txt")
  end

  def test_land_into_a_nested_repository_is_refused
    nested = File.join(@repo, "nested")
    git("init", "-qb", "main", nested)
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init", dir: nested)
    side, = prepare_land(nested)
    lease(checkout: @repo)
    assert_refused cli("land", "landing", cwd: side, env: { EXEMPT_ENV => @repo })
    assert_path_exists File.join(side, "uncommitted.txt")
    refute_path_exists File.join(nested, "uncommitted.txt")
  end

  def test_land_refuses_before_committing_in_a_leased_lane_worktree
    side, = prepare_land(@repo)
    lease(checkout: side)
    before = git("rev-parse", "HEAD", dir: side)
    assert_refused cli("land", "landing", cwd: side, env: { EXEMPT_ENV => side }), checkout: side
    assert_equal before, git("rev-parse", "HEAD", dir: side)
    assert_path_exists File.join(side, "uncommitted.txt")
  end

  def test_holder_can_land_while_its_exclusive_lock_refuses_other_callers
    lock = configure_lock
    side, = prepare_land(@repo)
    lease(checkout: @repo, pid: Process.pid)
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      out, err, status = cli("land", "landing", cwd: side)
      assert_empty out
      refute status.success?
      assert_includes err, "#{@repo} is leased (lock #{File.basename(lock)} held); holder PID #{Process.pid}"
      out, err, status = cli("land", "landing", cwd: side, env: { EXEMPT_ENV => @repo })
      assert status.success?, out + err
      assert_path_exists File.join(@repo, "uncommitted.txt")
      refute_path_exists side
    end
  end

  def test_unreadable_lease_does_not_exempt_land_even_with_matching_env
    lock = configure_lock
    side, record = prepare_land(@repo)
    before = File.read(record)
    File.write(@lease, "broken")
    env = { EXEMPT_ENV => @repo }
    assert_refused cli("land", "landing", cwd: side, env: env), unreadable: true
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      out, err, status = cli("land", "landing", cwd: side, env: env)
      refute status.success?
      assert_empty out
      assert_includes err, "lock #{File.basename(lock)} held); holder unknown"
    end
    assert_equal before, File.read(record)
    assert_path_exists File.join(side, "uncommitted.txt")
  end

  def test_shared_lock_exempts_its_live_holder_in_either_declaration_order
    lock = configure_lock
    side = argument_sibling
    live = { file: File.basename(@lease), lock: File.basename(lock), exempt_env: EXEMPT_ENV }
    inactive = { file: "inactive.lease", lock: File.basename(lock) }
    dead = Process.spawn(Gem.ruby, "-e", "exit")
    Process.wait(dead)
    File.write(File.join(File.dirname(@lease), inactive[:file]), JSON.generate(checkout: @repo, pid: dead))
    lease(checkout: @repo, pid: Process.pid)
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      [[live, inactive], [inactive, live]].each do |entries|
        config(leases: entries)
        ENV.stub(:[], ->(name) { @repo if name == EXEMPT_ENV }) do
          Harnex::Leases.with_admission(merges: [[@repo, side]]) { |admission| refute admission.locked? }
        end
      end
    end
  end

  def test_dead_tmux_inner_releases_the_lock_before_registration_timeout
    lock = configure_lock
    File.write(File.join(@tmp, "bin", "tmux"), <<~SH)
      #!/bin/sh
      case "$1" in
        new-window|new-session) echo created > '#{@tmux_log}'; echo %42 ;;
        display-message) echo '%42 1' ;;
        *) exit 1 ;;
      esac
    SH
    argv = [*CLI, "run", Gem.ruby, "--tmux", "--timeout", "5", "--cwd", @repo]
    Open3.popen3(@env, *argv, chdir: @tmp) do |stdin, _stdout, _stderr, _waiter|
      stdin.close
      assert eventually(3) { File.file?(@tmux_log) }, "pane was not created"
      File.open(lock, "r+") do |holder|
        assert eventually(1.5) { holder.flock(File::LOCK_EX | File::LOCK_NB) },
               "outer runner kept the lock after the inner runner died"
      end
    end
  end

  def test_tmux_ack_releases_the_outer_lock_before_registration
    lock = configure_lock
    File.write(File.join(@tmp, "bin", "tmux"), <<~RUBY)
      #!#{Gem.ruby}
      require "shellwords"
      case ARGV.first
      when "new-window", "new-session"
        assignment = Shellwords.split(ARGV.last).find { |arg| arg.start_with?("HARNEX_TMUX_ADMISSION_TOKEN=") }
        File.write(#{@tmux_log.inspect}, assignment.split("=", 2).last)
        puts "%42"
      when "display-message"
        puts "%42 0 " + File.read(#{@tmux_log.inspect})
      else
        exit 1
      end
    RUBY
    argv = [*CLI, "run", Gem.ruby, "--tmux", "--timeout", "10", "--cwd", @repo]
    Open3.popen3(@env, *argv, chdir: @tmp) do |stdin, _stdout, _stderr, waiter|
      stdin.close
      assert eventually(3) { File.file?(@tmux_log) }, "pane was not created"
      File.open(lock, "r+") do |holder|
        assert eventually(1.5) { holder.flock(File::LOCK_EX | File::LOCK_NB) },
               "outer runner waited for a worker registry instead of the admission acknowledgment"
      end
      assert waiter.alive?, "runner should still be waiting for a fake registry"
    ensure
      Process.kill("TERM", waiter.pid) if waiter.alive?
    end
  end

  def test_exclusive_holder_refuses_all_mutating_paths_but_not_a_sibling
    lock = configure_lock
    git("add", "-f", ".harnex/config.json")
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "Track lease declaration")
    side, lane_file = prepare_land(@repo)
    before = File.read(lane_file)
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      commands = [["run", "pi", "--tmux", "--cwd", @repo], ["ask", "--cwd", @repo, "Question"],
                  ["delegate", "--cwd", @repo, "--worktree", "inside", "Task"], ["land", "landing"]]
      commands.each do |args|
        out, err, status = cli(*args, cwd: @repo)
        assert_empty out
        refute status.success?
        assert_includes err, "#{@repo} is leased (lock #{File.basename(lock)} held)"
      end
      assert_equal before, File.read(lane_file)
      refute_path_exists @tmux_log
      refute_path_exists File.join(@repo, ".harnex", "worktrees")
      assert_can_run(cwd: side, root: @repo)
    end
  end

  def test_shared_lock_not_inherited_and_released_while_child_is_running
    lock = configure_lock
    probe = <<~RUBY
      path = #{lock.inspect}
      identity = File.stat(path)
      (3..255).each do |fd|
        begin
          stat = IO.for_fd(fd, autoclose: false).stat
          abort 'worker inherited lock' if [identity.dev, identity.ino] == [stat.dev, stat.ino]
        rescue Errno::EBADF, ArgumentError
        end
      end
      File.open(path, 'r+') do |holder|
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        until holder.flock(File::LOCK_EX | File::LOCK_NB)
          abort 'lock still held after worker started' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.01
        end
      end
    RUBY
    assert_can_run(probe: probe)
    # Exercise the handoff used by delegate/ask/reply, not just bare `run`.
    command = ["env", "HARNEX_STATE_DIR=#{@state}", *CLI, "run", Gem.ruby, "--cwd", @repo, "--", "-e", probe]
    Harnex::Leases.with_admission(@repo) do |admission|
      out, err, status = admission.capture_run(command)
      assert status.success?, out + err
      assert_empty out
    end
    assert_equal 0o600, File.stat(lock).mode & 0o777
  end

  def test_holder_can_lock_a_sibling_using_an_inactive_checkout_hint
    lock = configure_lock
    side = File.join(@tmp, "leased-sibling")
    git("worktree", "add", "-qb", "side", side)
    dead = Process.spawn(Gem.ruby, "-e", "exit")
    Process.wait(dead)
    lease(checkout: side, pid: dead)
    File.open(lock, "w") do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)
      out, err, status = cli("run", "pi", "--cwd", side)
      refute status.success?
      assert_empty out
      assert_includes err, "#{side} is leased (lock #{File.basename(lock)} held); holder unknown"
      assert_no_launch
      assert_can_run
    end
  end

  def test_land_holds_shared_lock_through_merge_hooks
    lock = configure_lock
    side, = prepare_land(@repo)
    marker = File.join(@tmp, "post-merge")
    git("config", "user.name", "t")
    git("config", "user.email", "t@t")
    hook = File.join(@repo, ".git", "hooks", "post-merge")
    File.write(hook, <<~RUBY)
      #!#{Gem.ruby}
      File.open(#{lock.inspect}, 'r+') do |io|
        File.write(#{marker.inspect}, io.flock(File::LOCK_EX | File::LOCK_NB) ? 'unlocked' : 'held')
      end
    RUBY
    File.chmod(0o755, hook)
    out, err, status = cli("land", "landing", cwd: side)
    assert status.success?, out + err
    assert_equal "held", File.read(marker)
    File.open(lock, "r+") { |io| assert io.flock(File::LOCK_EX | File::LOCK_NB) }
  end

  def test_lock_symlink_fails_closed
    lock = configure_lock
    lease(checkout: @repo)
    File.symlink(@lease, lock)
    out, err, status = cli("run", "pi", "--cwd", @repo)
    refute status.success?
    assert_empty out
    assert_includes err, "lock #{File.basename(lock)}"
    assert_no_launch
  end

  def test_mcp_launch_tools_propagate_refusal_as_a_tool_error
    lease(checkout: @repo)
    requests = [["delegate", { "task" => "Task" }], ["ask", { "question" => "Question" }]].each_with_index.map do |(name, args), id|
      JSON.generate(jsonrpc: "2.0", id: id, method: "tools/call", params: { name: name, arguments: args.merge("cwd" => @repo) })
    end
    out, err, status = cli("mcp", stdin_data: requests.join("\n") + "\n")
    assert status.success?, err
    replies = out.lines.map { |line| JSON.parse(line).fetch("result") }
    assert_equal 2, replies.size
    replies.each do |result|
      assert_equal true, result["isError"]
      assert_equal refusal, result.dig("content", 0, "text")
    end
    refute_path_exists @tmux_log
    refute_path_exists File.join(@state, "lanes")
  end

  def test_mcp_checks_physical_cwd_and_refuses_reply_and_land
    lease(checkout: @repo)
    side, = prepare_land(@repo)
    record_lane("name" => "finished", "kind" => "delegate", "state" => "done", "repo_root" => @repo,
                "run_root" => @repo, "cwd" => @repo, "turns" => 1)
    alias_path = File.join(@tmp, "into-checkout")
    File.symlink(@repo, alias_path)
    requests = [["ask", { "question" => "Question", "cwd" => alias_path }],
                ["reply", { "name" => "finished", "message" => "Follow up", "cwd" => @repo }],
                ["land", { "name" => "landing", "cwd" => side }]].each_with_index.map do |(name, args), id|
      JSON.generate(jsonrpc: "2.0", id: id, method: "tools/call", params: { name: name, arguments: args })
    end
    out, err, status = cli("mcp", stdin_data: requests.join("\n") + "\n")
    assert status.success?, err
    assert_equal 3, out.lines.size
    out.lines.each do |line|
      result = JSON.parse(line).fetch("result")
      assert_equal true, result["isError"]
      assert_equal refusal, result.dig("content", 0, "text")
    end
    refute_path_exists @tmux_log
  end

  private

  def eventually(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.02
    end
    true
  end

  def record_lane(lane)
    lane_file = File.join(@state, "lanes", File.basename(Harnex::Lanes.path(lane.fetch("repo_root"), lane.fetch("name"))))
    FileUtils.mkdir_p(File.dirname(lane_file))
    File.write(lane_file, JSON.generate(lane))
    lane_file
  end

  def argument_sibling
    sibling = File.join(@tmp, "argument-sibling")
    git("worktree", "add", "-qb", "argument-sibling", sibling)
    sibling
  end

  def prepare_land(root)
    side = File.join(@tmp, "landing")
    git("worktree", "add", "-qb", "harnex/landing", side, dir: root)
    File.write(File.join(side, "uncommitted.txt"), "keep this untouched")
    record = record_lane("name" => "landing", "state" => "done", "branch" => "harnex/landing", "cwd" => side,
                         "repo_root" => root, "run_root" => root, "worktree" => side, "turns" => 1)
    [side, record]
  end

  def configure_lock
    config(leases: [{ file: File.basename(@lease), exempt_env: EXEMPT_ENV, lock: "runner.lock" }])
    File.join(File.dirname(@lease), "runner.lock")
  end

  def simulate_tmux_pane
    File.write(File.join(@tmp, "bin", "tmux"), <<~SH)
      #!/bin/sh
      [ "$2" = "-c" ] || exit 1
      cd "$3" || exit 1
      for command; do :; done
      export #{EXEMPT_ENV}='#{@repo}'
      sh -c "$command" >> '#{@tmux_log}' 2>&1
      exit 1
    SH
  end

  def git(*args, dir: @repo)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    assert status.success?, "git #{args.join(' ')}: #{out}"
    out
  end

  def config(payload)
    path = File.join(@repo, ".harnex", "config.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(payload))
  end

  def lease(**payload)
    File.write(@lease, JSON.generate(payload))
  end

  def cli(*args, cwd: @tmp, env: {}, stdin_data: "")
    Open3.capture3(@env.merge(env), *CLI, *args, chdir: cwd, stdin_data: stdin_data)
  end

  def refusal(checkout: @repo, unreadable: false, pid: nil)
    file = File.basename(@lease) + (unreadable ? " is unreadable" : "")
    holder = pid ? "holder PID #{pid}" : "holder unknown"
    "harnex: refused: #{checkout} is leased (#{file}); #{holder}; launch from another worktree or pass a cwd outside it"
  end

  def assert_refused((out, err, status), argument: nil, **options)
    assert_empty out
    refute status.success?
    detail = argument ? "; argument #{argument.inspect} targets this checkout" : ""
    assert_equal refusal(**options) + detail + "\n", err
  end

  def assert_no_launch
    refute_path_exists @tmux_log
    refute_path_exists @state
  end

  def assert_can_run(cwd: @repo, root: cwd, env: {}, probe: "")
    marker = File.join(@tmp, "ran")
    FileUtils.rm_f(marker)
    script = "#{probe}\nFile.write(ARGV[0], Dir.pwd)"
    out, err, status = cli("run", Gem.ruby, "--cwd", cwd, "--root", root, "--", "-e", script, marker, env: env)
    assert status.success?, out + err
    assert_equal cwd, File.read(marker)
  end
end
