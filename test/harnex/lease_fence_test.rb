require_relative "../test_helper"
require "open3"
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
    %w[tmux pi].each do |name|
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
    assert_refused cli("delegate", "--cwd", nested, "Task")
    assert_refused cli("run", "pi", "--tmux", "--cwd", nested, "--root", @tmp)
    assert_refused cli("ask", "--cwd", nested, "Question")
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
    require "minitest/mock"
    lease(checkout: @repo, pid: 1234)
    kill = ->(signal, pid) do
      assert_equal [0, 1234], [signal, pid]
      raise Errno::EPERM
    end
    Process.stub(:kill, kill) do
      assert_raises(Harnex::Leases::Refused) { Harnex::Leases.check!(@repo) }
    end
  end

  def test_missing_file_and_config_without_leases_leave_launches_unchanged
    assert_can_run
    lease(checkout: @repo)
    config(lanes: { worktree_path: "../{name}" })
    assert_can_run
  end

  def test_unreadable_lease_fails_closed_on_main_checkout
    ["{broken json", JSON.generate(checkout: "relative"), :directory].each do |contents|
      contents == :directory ? Dir.mkdir(@lease) : File.write(@lease, contents)
      assert_refused cli("ask", "--cwd", @repo, "Question"), unreadable: true
      FileUtils.rm_rf(@lease)
    end
    assert_no_launch
  end

  def test_exemption_must_resolve_to_checkout_not_a_descendant
    lease(checkout: @repo)
    nested = File.join(@repo, "nested")
    Dir.mkdir(nested)
    assert_refused cli("run", "pi", "--cwd", @repo, env: { EXEMPT_ENV => nested })
    alias_path = File.join(@tmp, "alias")
    File.symlink(@repo, alias_path)
    assert_can_run(env: { EXEMPT_ENV => alias_path })
  end

  def test_relative_exemption_survives_tmux_chdir_and_environment
    lease(checkout: @repo)
    simulate_tmux_pane
    cli("run", Gem.ruby, "--tmux", "--cwd", @repo, "--", "-e", "puts 'worker ran'",
        env: { EXEMPT_ENV => "repo" })
    assert_includes File.read(@tmux_log), "worker ran"
    refute_includes File.read(@tmux_log), "is leased"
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

  def test_bare_layout_uses_the_common_directory_and_fails_closed_on_main
    common = File.join(@tmp, "shared.git")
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
    refute_path_exists task_root
    assert_no_launch
  end

  def test_finished_lane_can_be_replied_to_without_a_run_bypass
    lease(checkout: @repo)
    record_lane("name" => "finished", "kind" => "delegate", "state" => "done", "repo_root" => @repo,
                "run_root" => @repo, "cwd" => @repo, "agent_session_id" => "saved-session", "turns" => 1)
    assert_refused cli("run", "pi", "--tmux", "--cwd", @repo, "--", "--session", "saved-session")
    simulate_tmux_pane
    File.write(File.join(@tmp, "bin", "pi"), <<~SH)
      #!/bin/sh
      if [ "$1" = "--version" ]; then echo 0.90.0; exit; fi
      echo "Pi started: $*" >> '#{@tmux_log}'
      exit 1
    SH
    out, err, = cli("reply", "finished", "--no-wait", "Follow up", cwd: @repo)
    # The existing reply reached the Pi subprocess; the fixture is not a Pi server.
    assert_path_exists @tmux_log, out + err
    assert_includes File.read(@tmux_log), "Pi started:"
    assert_includes File.read(@tmux_log), "--session saved-session"
    refute_includes File.read(@tmux_log), "is leased"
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
    assert_no_launch
  end

  def test_mcp_keeps_the_lexical_cwd_when_a_symlink_points_out_of_the_lease
    lease(checkout: @repo)
    lexical = File.join(@repo, "out")
    File.symlink(@tmp, lexical)
    request = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call",
                            params: { name: "ask", arguments: { "question" => "Question", "cwd" => lexical } })
    out, err, status = cli("mcp", stdin_data: request + "\n")
    assert status.success?, err
    result = JSON.parse(out).fetch("result")
    assert_equal true, result["isError"]
    assert_equal refusal, result.dig("content", 0, "text")
    assert_no_launch
  end

  private

  def record_lane(lane)
    lane_file = File.join(@state, "lanes", File.basename(Harnex::Lanes.path(lane.fetch("repo_root"), lane.fetch("name"))))
    FileUtils.mkdir_p(File.dirname(lane_file))
    File.write(lane_file, JSON.generate(lane))
    lane_file
  end

  def simulate_tmux_pane
    File.write(File.join(@tmp, "bin", "tmux"), <<~SH)
      #!/bin/sh
      [ "$2" = "-c" ] || exit 1
      cd "$3" || exit 1
      for command; do :; done
      unset #{EXEMPT_ENV}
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

  def refusal(checkout: @repo, unreadable: false)
    file = File.basename(@lease) + (unreadable ? " is unreadable" : "")
    "harnex: refused: #{checkout} is leased (#{file}); launch from another worktree or pass a cwd outside it"
  end

  def assert_refused((out, err, status), **options)
    assert_empty out
    refute status.success?
    assert_equal refusal(**options) + "\n", err
  end

  def assert_no_launch
    refute_path_exists @tmux_log
    refute_path_exists @state
  end

  def assert_can_run(cwd: @repo, root: cwd, env: {})
    marker = File.join(@tmp, "ran")
    FileUtils.rm_f(marker)
    out, err, status = cli("run", Gem.ruby, "--cwd", cwd, "--root", root, "--", "-e", "File.write(ARGV[0], Dir.pwd)", marker, env: env)
    assert status.success?, out + err
    assert_equal cwd, File.read(marker)
  end
end
