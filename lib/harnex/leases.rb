require "shellwords"

module Harnex
  module Leases
    Refused = Class.new(StandardError)
    ACK_FD = "HARNEX_LAUNCH_ADMISSION_FD".freeze
    REDIRECTS = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR].freeze
    private_constant :ACK_FD

    class Admission
      attr_reader :env, :exempt_names

      def initialize(paths, env: nil, exempt_names: [])
        @paths, @env, @exempt_names = paths, env, exempt_names
        @locks = {}
      end

      def active?
        !env.nil?
      end

      def physical(path)
        @paths.fetch(path, path)
      end

      def locked?
        !@locks.empty?
      end

      def lock!(path, checkout, detail: "")
        label = Leases.one_line(File.basename(path))
        io = File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600)
        io.close_on_exec = true
        raise IOError, "not a regular file" unless io.stat.file?
        raise Errno::EWOULDBLOCK unless io.flock(File::LOCK_SH | File::LOCK_NB)

        @locks[path] = io
      rescue Errno::EWOULDBLOCK, Errno::EAGAIN
        raise Refused, "refused: #{checkout} is leased (lock #{label} held)#{detail}"
      rescue SystemCallError, IOError
        raise Refused, "refused: #{checkout}: cannot open or acquire lease lock #{label}#{detail}"
      ensure
        io&.close unless @locks.key?(path)
      end

      def close
        # The forked runner may still hold its copy until worker spawn.
        @locks.each_value(&:close)
        @locks.clear
      end

      # The inner runner rechecks and locks before acknowledging. The pipe
      # conveys no authority; it just avoids holding locks through the turn.
      def capture_run(argv, capture_stderr: true, **options)
        capture = capture_stderr ? :capture3 : :capture2
        return Open3.public_send(capture, *(@env ? [@env] : []), *argv, **options) unless locked?

        reader, writer = IO.pipe
        options[writer.fileno] = writer
        popen = capture_stderr ? :popen3 : :popen2
        Open3.public_send(popen, @env.merge(ACK_FD => writer.fileno.to_s), *argv, options) do |stdin, stdout, third, fourth|
          writer.close
          stdin.close
          errors, wait = capture_stderr ? [third, fourth] : [nil, third]
          out = Thread.new { stdout.read }
          err = Thread.new { errors.read } if errors
          reader.read(1)
          close
          capture_stderr ? [out.value, err.value, wait.value] : [out.value, wait.value]
        end
      ensure
        reader&.close
        writer&.close unless writer&.closed?
      end
    end

    module_function

    def take_admission_pipe
      fd = Integer(ENV.delete(ACK_FD), exception: false)
      return unless fd && fd >= 3

      pipe = IO.for_fd(fd, autoclose: false)
      return unless pipe.stat.pipe?

      pipe.autoclose = true
      pipe.close_on_exec = true
      pipe
    rescue Errno::EBADF, ArgumentError
      nil
    end

    def with_admission(*targets, **options)
      admission = admit!(*targets, **options)
      yield admission
    ensure
      admission&.close
    end

    # Repo paths are discovery context, not write targets. Only land can
    # exempt a merge into the holder's exact checkout, not a launch or a
    # commit/removal in a leased source worktree on a merge elsewhere.
    def admit!(*targets, repo: nil, merges: [], directories: [])
      targets = targets.compact
      dirs = directories.map { |_, path, _| path }
      paths = (targets + merges.flatten + Array(repo) + dirs).compact.uniq
      # Discovery follows symlinks best-effort. An unresolved path is an
      # admission error only after we find a declaration.
      physical = paths.to_h { |path| [path, physical_path(path)] }
      env = checkout_env
      leases = declarations(paths + physical.values.compact, env)
      return Admission.new({}) if leases.empty?

      if (unresolved = physical.find { |_, path| !path })
        _, file, _, main = leases.first
        doc, = read_lease(file, main)
        raise Refused, "refused: cannot resolve #{one_line(unresolved.first)} for lease #{one_line(File.basename(file))}#{owner_detail(doc)}"
      end

      names = leases.filter_map { |_, _, entry, _| entry["exempt_env"] }.uniq
      admission = Admission.new(physical, env: env.merge(names.to_h { |name| [name, nil] }), exempt_names: names)
      launches = (targets + dirs).map { |path| admission.physical(path) }
      lands = merges.map { |root, worktree| [admission.physical(root), admission.physical(worktree)] }
      candidates = (launches + lands.flatten).compact

      leases.group_by(&:first).each do |lock, group|
        if lock
          states = group.filter_map do |_, file, entry, main, default_scope|
            doc, unreadable = read_lease(file, main)
            scope = physical_path(doc ? doc.fetch("checkout") : default_scope)
            next unless inside?(candidates, scope)

            active = unreadable || (doc && live?(doc))
            exempt = active && !unreadable && !blocks?(entry, scope, launches, lands)
            [scope, file, active, exempt, doc]
          end
          exempt_scopes = states.filter_map { |scope, _, _, exempt, _| scope if exempt }
          # A live veto beats an exemption; an inactive declaration on the
          # same lock/scope does not. Evaluate the group in either order.
          block = states.find { |_, _, active, exempt, _| active && !exempt }
          block ||= states.find { |scope, _, _, _, _| !exempt_scopes.include?(scope) }
          if block
            scope, file, active, _, doc = block
            detail = owner_detail(active ? doc : nil) + argument_detail(directories, admission, scope)
            admission.lock!(lock, one_line(scope), detail: "#{detail}; lease #{one_line(File.basename(file))}")
          end
        end

        group.each do |_, file, entry, main|
          doc, unreadable = read_lease(file, main)
          next unless doc && (unreadable || live?(doc))

          scope = physical_path(doc.fetch("checkout"))
          name = one_line(File.basename(file)) + (unreadable ? " is unreadable" : "")
          raise Refused, "refused: cannot resolve checkout for lease #{name}#{owner_detail(doc)}" unless scope
          next unless unreadable ? inside?(candidates, scope) : blocks?(entry, scope, launches, lands)

          raise Refused, "refused: #{one_line(scope)} is leased (#{name})#{owner_detail(doc)}; " \
                         "launch from another worktree or pass a cwd outside it#{argument_detail(directories, admission, scope)}"
        end
      end
      admitted = true
      admission
    ensure
      admission&.close unless admitted
    end

    # Find declarations first. A Git marker alone is not a reason to refuse.
    # Follow a usable linked-worktree marker to discover the primary config.
    def declarations(paths, env)
      ancestors = paths.flat_map do |path|
        cursor = File.absolute_path(path)
        dirs = []
        loop do
          dirs << cursor
          parent = File.dirname(cursor)
          break if parent == cursor

          cursor = parent
        end
        dirs
      rescue SystemCallError, ArgumentError
        []
      end.uniq
      common_dirs = {}
      mains = {}
      roots = ancestors + ancestors.filter_map do |path|
        marker = File.join(path, ".git")
        common = if File.file?(marker)
                   common_dirs[path] = common_dir(path, env)
                 elsif File.directory?(File.join(path, ".bare"))
                   common_dir(File.join(path, ".bare"), env)
                 end
        (mains[common] ||= primary_checkout(common, env)) if common
      end
      configs = roots.uniq.filter_map do |root|
        entries = Config.leases_at(root)
        [physical_path(root) || root, entries] unless entries.empty?
      end.to_h
      configs.flat_map do |root, entries|
        common = common_dirs[root] || common_dir(root, env)
        main = common && (mains[common] ||= primary_checkout(common, env))
        peers = common_dirs.select { |_, dir| common && dir == common }.keys
        supported = main && supported_common?(common, main, env) && common_dir(main, env) == common &&
                    ([root, main] + peers).uniq.all? { |path| Lanes.toplevel(path, env: env) == physical_path(path) }
        entries.map do |entry|
          name, lock = entry.values_at("file", "lock")
          unless supported
            doc, = read_lease(File.join(common, name), main || root) if common
            raise Refused, "refused: #{one_line(root)}: cannot verify Git layout for lease #{one_line(name)}#{owner_detail(doc)}"
          end
          main_declared = Array(configs[main]).any? { |other| other.values_at("file", "lock") == [name, lock] }
          [lock && File.join(common, lock), File.join(common, name), entry, main, main_declared ? main : root]
        end
      end.uniq
    end

    def supported_common?(common, main, env)
      return true if common == File.join(main, ".git")
      return false unless common == File.join(File.dirname(main), ".bare")

      bare, _, ok = Lanes.git(common, "rev-parse", "--is-bare-repository", env: env)
      ok && bare == "true"
    end

    def common_dir(path, env)
      common, _, ok = Lanes.git(path, "rev-parse", "--path-format=absolute", "--git-common-dir", env: env)
      File.realpath(common) if ok && File.directory?(common)
    end

    def primary_checkout(common, env)
      return File.dirname(common) if File.basename(common) == ".git"

      # Also look for a declaration in recognizable unsupported layouts so
      # we can refuse those explicitly rather than silently weaken a lease.
      root = Lanes.bare_main_worktree(common, common, env: env) || Lanes.toplevel(common, env: env)
      File.realpath(root) if root && File.directory?(root)
    end

    def read_lease(path, main)
      begin
        File.lstat(path)
      rescue Errno::ENOENT
        return [nil, false]
      end
      doc = JSON.parse(File.read(path)) if File.file?(path)
      checkout = doc.is_a?(Hash) && doc["checkout"]
      pid = doc.is_a?(Hash) && doc["pid"]
      valid_pid = pid.is_a?(Integer) && (1..2_147_483_647).cover?(pid)
      if checkout.is_a?(String) && checkout.valid_encoding? && checkout.start_with?(File::SEPARATOR) &&
         !checkout.include?("\0") && (!doc.key?("pid") || valid_pid)
        return [doc, false]
      end
      [{ "checkout" => main, "pid" => valid_pid ? pid : nil }, true]
    rescue SystemCallError, IOError, JSON::ParserError
      [{ "checkout" => main }, true]
    end

    def blocks?(entry, scope, launches, lands)
      return true if inside?(launches, scope)

      value = ENV[entry["exempt_env"]] if entry["exempt_env"]
      exempt = value && !value.empty? && physical_path(File.expand_path(value)) == scope
      lands.any? do |merge, worktree|
        inside?([merge, worktree].compact, scope) && !(exempt && merge == scope)
      end
    end

    def live?(doc)
      return true unless doc.key?("pid")

      Process.kill(0, doc.fetch("pid"))
      true
    rescue Errno::EPERM
      true
    rescue Errno::ESRCH
      false
    end

    def checkout_env
      env = REDIRECTS.to_h { |name| [name, nil] }
      count = Integer(ENV["GIT_CONFIG_COUNT"], exception: false)
      if count && count.positive? && count <= ENV.size
        first = (0...count).find { |i| ENV["GIT_CONFIG_KEY_#{i}"]&.casecmp?("core.worktree") }
        if first
          index = first
          (first...count).each do |i|
            key = ENV["GIT_CONFIG_KEY_#{i}"]
            next if key&.casecmp?("core.worktree")

            env["GIT_CONFIG_KEY_#{index}"] = key
            env["GIT_CONFIG_VALUE_#{index}"] = ENV["GIT_CONFIG_VALUE_#{i}"]
            index += 1
          end
          (index...count).each { |i| env["GIT_CONFIG_KEY_#{i}"] = env["GIT_CONFIG_VALUE_#{i}"] = nil }
          env["GIT_CONFIG_COUNT"] = index.zero? ? nil : index.to_s
        end
      end
      if (parameters = ENV["GIT_CONFIG_PARAMETERS"])
        # Git uses single-quoted key/value words (including old 'key=value'
        # form) with escaped apostrophes/bangs. Keep other words verbatim.
        words = parameters.scan(/\G\s*((?:'[^']*'|\\['!]|=)+)(?=\s|\z)/).flatten
        if words.join(" ") == parameters.strip || Shellwords.split(parameters) == words.flat_map { |word| Shellwords.split(word) }
          keep = words.reject { |word| Shellwords.split(word).first&.split("=", 2)&.first&.casecmp?("core.worktree") }
          env["GIT_CONFIG_PARAMETERS"] = keep.empty? ? nil : keep.join(" ") if keep != words
        end
      end
      env
    rescue ArgumentError
      # Leave malformed Git config for Git to diagnose, not the fence.
      env
    end

    # Git top-level options that consume a separate non-directory value.
    GIT_VALUE_OPTIONS = %w[-c --config-env --namespace --super-prefix --attr-source].freeze

    # No scanning of arbitrary positional tokens or option values. Resolve
    # the explicit cwd chain in order; remember the original token for errors.
    def directory_arguments(cli, argv, cwd)
      git = File.basename(cli) == "git"
      project = File.basename(cli) == "opencode" ? "--dir" : nil
      cwd = physical_path(cwd) || cwd
      directories = {}
      chain = relative_redirect = false
      index = 0
      while index < argv.length
        flag, equals, value = argv[index].partition("=")
        break if flag == "--" || (git && !flag.start_with?("-"))

        if git && equals.empty? && GIT_VALUE_OPTIONS.include?(flag)
          index += 2
          next
        end

        changes_cwd = flag == "-C" || flag == "--cwd"
        redirects = git && %w[--git-dir --work-tree].include?(flag)
        if changes_cwd || redirects || flag == project
          prefix = flag + equals
          if equals.empty?
            index += 1
            value = argv[index]
            prefix = ""
          end
          if value && !value.empty?
            absolute = value.start_with?(File::SEPARATOR)
            raw = absolute ? value : File.join(cwd, value)
            directories[index] = [prefix, raw, argv[index]]
            chain ||= flag == "-C"
            relative_redirect ||= redirects && !absolute
            cwd = physical_path(raw) || raw if changes_cwd
          end
        end
        index += 1
      end
      [directories, chain && relative_redirect]
    end

    def argument_detail(directories, admission, scope)
      match = directories.find { |_, path, _| inside?([admission.physical(path)], scope) }
      match ? "; argument #{match.last.inspect} targets this checkout" : ""
    end

    def owner_detail(doc)
      pid = doc && doc["pid"]
      pid ? "; holder PID #{pid}" : "; holder unknown"
    end

    def physical_path(path)
      begin
        File.realpath(path)
      rescue Errno::ENOENT, Errno::ENOTDIR
        return if File.symlink?(path)

        parent = File.dirname(path)
        base = physical_path(parent) unless parent == path
        File.absolute_path(File.basename(path), base) if base
      end
    rescue SystemCallError, ArgumentError
      nil
    end

    def inside?(paths, base)
      return false unless base

      prefix = base.end_with?(File::SEPARATOR) ? base : base + File::SEPARATOR
      paths.any? { |path| path == base || path.start_with?(prefix) }
    end

    def one_line(text)
      text.gsub("\n", '\\n').gsub("\r", '\\r')
    end
  end
end
