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

  def test_git_discovery_failure_refuses_a_checkout_with_declared_leases
    FileUtils.rm_rf(File.join(@repo, ".git"))
    out, err, status = cli("delegate", "--cwd", @repo, "Task")
    refute status.success?
    assert_empty out
    assert_match(/\Aharnex: refused: .*lease files cannot be located.*\n\z/, err)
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
    assert_match(/\Aharnex: refused: .*lease files cannot be located.*\n\z/, err)
    assert_no_launch
  end

  def test_broken_linked_git_marker_without_a_local_config_fails_closed
    side = argument_sibling
    refute_path_exists File.join(side, ".harnex", "config.json")
    File.write(File.join(side, ".git"), "gitdir: #{@tmp}/missing\n")
    out, err, status = cli("run", "pi", "--cwd", side)
    refute status.success?
    assert_empty out
    assert_includes err, "cannot establish owning Git repository"
    assert_no_launch
  end

  def test_separate_git_directory_finds_the_primary_checkout_from_a_linked_tree
    metadata = File.join(@tmp, "metadata")
    git("init", "-q", "--separate-git-dir", metadata)
    side = argument_sibling
    @lease = File.join(metadata, File.basename(@lease))
    refute_path_exists File.join(side, ".harnex", "config.json")
    git("config", "core.worktree", @repo)
    assert_equal @repo, Harnex::Lanes.main_root(side)
    lease(checkout: side)
    assert_refused cli("run", "pi", "--cwd", side), checkout: side
    lease(checkout: @repo)
    assert_can_run(cwd: side)
  end

  def test_adapter_project_dir_is_a_target_even_with_explicit_cwd_and_root
    lease(checkout: @repo)
    caller = File.join(@tmp, "caller")
    Dir.mkdir(caller)
    [["--dir", @repo], ["--model", "test/model", "repo"]].each do |agent_args|
      assert_refused cli("run", "opencode", "--cwd", @tmp, "--root", @tmp, "--", *agent_args, cwd: caller), argument: agent_args.last
    end
    sibling = File.join(@tmp, "sibling")
    git("worktree", "add", "-qb", "sibling", sibling)
    executable = File.join(@tmp, "bin", "opencode")
    assert_refused cli("run", executable, "--tmux", "--cwd", sibling, "--", @repo, cwd: sibling), argument: @repo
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
      ["--cd", @repo], ["-C", "../repo"], ["-C#{@repo}"], ["--cd=#{@repo}"], [@repo],
      ["-d=#{nested}"], ["~/repo/nested"], ["outside-alias"], [File.join(@repo, "inside-alias")]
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

  def test_context_is_checked_if_it_forms_an_actual_directory_argument
    lease(checkout: @repo)
    sibling = argument_sibling
    header = "[harnex session id=context-dir] "
    Dir.mkdir(File.join(sibling, header))
    assert_refused cli("run", Gem.ruby, "--tmux", "--cwd", sibling, "--id", "context-dir", "--context", "/../../repo"),
                   argument: "#{header}/../../repo"
    assert_no_launch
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
      out, err, status = cli("run", Gem.ruby, "--tmux", "--cwd", sibling, "--", "--cd=#{@repo}")
      refute status.success?
      assert_empty out
      assert_equal "harnex: refused: #{@repo} is leased (lock #{File.basename(lock)} held); holder unknown; argument \"--cd=#{@repo}\" targets this checkout\n", err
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
    assert_can_run(cwd: side, root: @repo, probe: "abort unless ENV['HARNEX_SESSION_REPO_ROOT'] == #{@repo.inspect}")
    refute_path_exists File.join(@repo, ".harnex", "dispatch.jsonl")
    rows = File.readlines(File.join(@state, "dispatch.jsonl")).map { |line| JSON.parse(line) }
    assert_equal %w[dispatch_start dispatch_end], rows.map { |row| row.fetch("record_type") }
    assert_equal @repo, rows.first.fetch("repo_root")
    assert_equal rows.first.fetch("session_id"), rows.last.fetch("session_id")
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

  def test_foreground_argv_uses_the_admitted_physical_directories
    lease(checkout: @repo)
    side = argument_sibling
    link = File.join(@tmp, "argument-link")
    File.symlink(side, link)
    marker = File.join(@tmp, "argv.json")
    probe = "require 'json'; File.write(#{marker.inspect}, JSON.generate(ARGV))"
    args = [link, "--cd=#{link}", "-C#{link}", "--cwd", link]
    runner = Harnex::Runner.new([Gem.ruby, "--cwd", @tmp, "--", "-e", probe, "--", *args])
    runner.stub(:validate_repo_phase_policy!, ->(_) { File.unlink(link); File.symlink(@repo, link) }) do
      capture_io { assert_equal 0, runner.run }
    end
    assert_equal [side, "--cd=#{side}", "-C#{side}", "--cwd", side], JSON.parse(File.read(marker))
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
    assert_refused cli("preflight", Gem.ruby, "--cwd", @tmp, "--task-root", task_root, "--", "--cd=#{@repo}"),
                   argument: "--cd=#{@repo}"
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

  def test_reply_checks_a_directory_argument_before_mutating_lane_state
    lease(checkout: @repo)
    sibling = argument_sibling
    lane = { "name" => "finished", "kind" => "delegate", "state" => "done", "repo_root" => @repo,
             "run_root" => @repo, "cwd" => sibling, "agent_session_id" => @repo, "turns" => 1 }
    record = record_lane(lane)
    assert_refused cli("reply", "finished", "--no-wait", "Follow up", cwd: sibling), argument: @repo
    assert_equal lane, JSON.parse(File.read(record))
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
