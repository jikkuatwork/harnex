module Harnex
  module Leases
    Refused = Class.new(StandardError)
    Unreadable = Class.new(StandardError)
    ACK_FD = "HARNEX_LAUNCH_ADMISSION_FD".freeze
    private_constant :Unreadable, :ACK_FD

    class Admission
      attr_reader :exempt_names, :argv, :project_cwd

      def initialize(paths)
        # Take one physical snapshot per input. Use it for both the fence and
        # the operation, rather than resolving a mutable alias a second time.
        @paths = paths.compact.uniq.to_h do |path|
          physical = Leases.physical_path(path)
          raise Refused, "refused: cannot resolve directory #{Leases.one_line(path)}" unless physical

          [path, physical]
        end
        @exempt_names = []
        @locks = {}
      end

      def physical(path)
        @paths.fetch(path) do
          return path if @paths.value?(path)

          raise KeyError, "directory was not admitted: #{path.inspect}"
        end
      end

      def path_forms(path)
        [File.expand_path(path), physical(path)].uniq
      end

      def inspect_argv(argv, cwd, project_arg, subcommand)
        @argv, arguments, ambiguous = Leases.directory_arguments(argv, physical(cwd), project_arg, subcommand)
        index, prefix = project_arg if project_arg
        @project_cwd = @argv.fetch(index).delete_prefix(prefix) if index
        [arguments, ambiguous]
      end

      def locked?
        !@locks.empty?
      end

      def lock!(path, checkout, detail: "")
        return if @locks.key?(path)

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
        # Do not LOCK_UN: after a headless fork the child holds its copy of
        # the open file description until it has spawned the actual worker.
        @locks.each_value(&:close)
        @locks.clear
      end

      # Hand off a high-level command's locks to the low-level runner, which
      # takes its own shared locks before acknowledging. The pipe is not a
      # lock or permission to bypass the check; it only shortens its lifetime.
      def capture_run(argv, capture_stderr: true, **options)
        capture = capture_stderr ? :capture3 : :capture2
        return Open3.public_send(capture, *argv, **options) if @locks.empty?

        reader, writer = IO.pipe
        env = { ACK_FD => writer.fileno.to_s }
        options[writer.fileno] = writer
        popen = capture_stderr ? :popen3 : :popen2
        Open3.public_send(popen, env, *argv, options) do |stdin, stdout, third, fourth|
          writer.close
          stdin.close
          errors, wait = capture_stderr ? [third, fourth] : [nil, third]
          # Do not let a child writing output before admission fill its pipe.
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

    # Claim the pipe before opening any lock descriptors. An inherited number
    # must never be allowed to close a lock (or another fd we open later).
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

    # `repo` is discovery context, not a writer target. Each merge pair is
    # [merge target, lane worktree]; only a merge into the holder's own
    # checkout (not into a nested repo or out of the holder's tree) is exempt.
    # `argv`, when supplied, adds directory targets and binds them to the
    # physical paths checked here. Keep original spelling for diagnostics.
    def admit!(*targets, repo: nil, merges: [], argv: nil, argv_cwd: nil, project_arg: nil, subcommand: nil)
      contexts = Array(repo).compact
      admission = Admission.new(targets + merges.flatten + contexts)
      arguments, ambiguous = argv ? admission.inspect_argv(argv, argv_cwd, project_arg, subcommand) : [[], nil]
      launches = targets.flat_map { |path| admission.path_forms(path) }
      launches = (launches + arguments.flat_map(&:last)).uniq
      lands = merges.map do |root, worktree|
        [admission.path_forms(root), worktree ? admission.path_forms(worktree) : []]
      end
      candidates = (launches + lands.flatten).uniq
      context = candidates + contexts.flat_map { |path| admission.path_forms(path) }
      repos = repositories(context)
      declarations = repos.keys.to_h { |root| [root, Config.leases_at(root)] }
      leases = repos.flat_map do |root, (common, main)|
        entries = declarations.fetch(root)
        if !common && !entries.empty?
          raise Refused, "refused: #{one_line(root)}: lease files cannot be located (no Git common directory)"
        end

        entries.map do |entry|
          admission.exempt_names << entry["exempt_env"] if entry.key?("exempt_env")
          name, lock = entry.values_at("file", "lock")
          # A copied declaration in a linked worktree keeps main's default scope.
          main_declared = declarations.fetch(main).any? { |other| other.values_at("file", "lock") == [name, lock] }
          [lock && File.join(common, lock), File.join(common, name), entry, main, main_declared ? main : root]
        end
      end.uniq
      leases.group_by(&:first).each do |lock, group|
        if lock
          states = group.filter_map do |_, path, entry, main, default_scope|
            hint, unreadable = read_lease(path, main)
            scope = hint ? hint.fetch("checkout") : default_scope
            forms = path_forms(scope)
            next unless inside?(candidates, forms)

            active = hint && live?(hint)
            exempt = active && !unreadable && !blocks?(entry, forms, launches, lands)
            [scope, forms, active, exempt, hint]
          end
          exempt_forms = states.select { |state| state[3] }.flat_map { |state| state[1] }
          # A live, non-exempt declaration always vetoes the exemption. An
          # inactive declaration sharing the holder's lock/scope does not.
          blocking = states.find { |_, _, active, exempt, _| active && !exempt }
          blocking ||= states.find { |_, forms, _, _, _| (forms & exempt_forms).empty? }
          if blocking
            scope, forms, active, _, hint = blocking
            detail = owner_detail(active ? hint : nil) + argument_detail(arguments, forms)
            admission.lock!(lock, one_line(scope), detail: detail)
          end
        end

        # Read again under the shared lock, rather than relying on the routing
        # hint (which the holder can replace before we acquire the lock).
        group.each do |_, path, entry, main, _|
          document, unreadable = read_lease(path, main)
          next unless document && live?(document)

          checkout = document.fetch("checkout")
          checkout_forms = path_forms(checkout)
          next unless unreadable ? inside?(candidates, checkout_forms) : blocks?(entry, checkout_forms, launches, lands)

          name = File.basename(path) + (unreadable ? " is unreadable" : "")
          raise Refused, "refused: #{one_line(checkout)} is leased (#{one_line(name)})#{owner_detail(document)}; " \
                         "launch from another worktree or pass a cwd outside it#{argument_detail(arguments, checkout_forms)}"
        end
      end
      raise Refused, "refused: cannot bind ambiguous directory argument #{ambiguous.inspect}" if ambiguous

      admission.exempt_names.uniq!
      admitted = true
      admission
    ensure
      admission&.close unless admitted
    end

    CWD_OPTIONS = %w[-C --cd --cwd --chdir --directory --dir].freeze

    def directory_arguments(argv, cwd, project_arg, subcommand)
      bound = argv.dup
      directories = []
      ambiguous = nil
      takes_cwd = false
      argv.each_with_index do |argument, index|
        changes_cwd = takes_cwd
        project = project_arg && project_arg.first == index
        takes_cwd = !changes_cwd && !project && CWD_OPTIONS.include?(argument)
        next if index == subcommand || (argument == "--" && !project && !changes_cwd) || takes_cwd

        flag, equals, value = argument.partition("=")
        candidates = [["", argument]]
        if project
          prefix = project_arg.last
          candidates = [[prefix, argument.delete_prefix(prefix)]]
        elsif !changes_cwd
          candidates << [flag + equals, value] if !equals.empty? && flag.b.match?(/\A--?[^-\s][^\s]*\z/)
          candidates << [argument.byteslice(0, 2), argument.byteslice(2..)] if argument.b.match?(/\A-[A-Za-z].+\z/)
        end

        bindings = candidates.filter_map do |prefix, dir|
          physical, forms = argument_directory(dir, cwd, required: project)
          next if forms.empty?

          directories << [argument, forms]
          [prefix, physical]
        end
        next if bindings.empty?

        prefix, physical = bindings.first
        if bindings.size > 1 || !physical || (!project && !changes_cwd && prefix.empty? && argument.start_with?("-"))
          ambiguous ||= argument
        else
          bound[index] = prefix + physical
          # E.g. git -C subdir -C ../other: the second directory is relative
          # to the first, not to the process's launch directory.
          cwd = physical if changes_cwd || CWD_OPTIONS.include?(prefix.delete_suffix("="))
        end
      end
      [bound, directories, ambiguous]
    end

    def argument_directory(value, cwd, required:)
      return [nil, []] if value.empty?

      # Preserve symlink semantics for `..`, but check the lexical expansion
      # too; some CLIs normalize a path before handing it to the OS.
      raw = if value.start_with?(File::SEPARATOR)
              value
            elsif value.start_with?("~")
              home, separator, rest = value.partition(File::SEPARATOR)
              File.expand_path(home, cwd) + separator + rest
            else
              File.join(cwd, value)
            end
      lexical = File.expand_path(raw)
      physical = required ? physical_path(raw) : directory_realpath(raw)
      raise Refused, "refused: cannot resolve project directory #{value.inspect}" if required && !physical

      forms = physical ? [lexical, physical] : []
      if raw != lexical && (alternate = directory_realpath(lexical))
        forms.concat([lexical, alternate])
      end
      [physical, forms.uniq]
    rescue ArgumentError, SystemCallError
      raise Refused, "refused: cannot resolve project directory #{value.inspect}" if required

      [nil, []]
    end

    def directory_realpath(path)
      physical = File.realpath(path)
      physical if File.directory?(physical)
    rescue SystemCallError
      nil
    end

    def argument_detail(arguments, checkout_forms)
      match = arguments.find { |_argument, forms| inside?(forms, checkout_forms) }
      match ? "; argument #{match.first.inspect} targets this checkout" : ""
    end

    def owner_detail(document)
      pid = document && document["pid"]
      pid ? "; holder PID #{pid}" : "; holder unknown"
    end

    def read_lease(path, main)
      # Distinguish absent from a present but broken symlink or special file.
      begin
        File.lstat(path)
      rescue Errno::ENOENT
        return [nil, false]
      end
      raise Unreadable unless File.file?(path)

      lease = JSON.parse(File.read(path))
      checkout = lease.is_a?(Hash) && lease["checkout"]
      unless checkout.is_a?(String) && checkout.valid_encoding? && checkout.start_with?(File::SEPARATOR) && !checkout.include?("\0")
        raise Unreadable
      end
      if lease.key?("pid")
        pid = lease["pid"]
        raise Unreadable unless pid.is_a?(Integer) && (1..2_147_483_647).cover?(pid)
      end
      [lease, false]
    rescue SystemCallError, IOError, JSON::ParserError, Unreadable
      [{ "checkout" => main }, true]
    end

    def blocks?(entry, forms, launches, lands)
      return true if inside?(launches, forms)

      name = entry["exempt_env"]
      value = name && ENV[name]
      exempt = value && !value.empty? && (path_forms(value) & forms).any?
      lands.any? do |merge, worktree|
        (inside?(merge, forms) || inside?(worktree, forms)) && !(exempt && (merge & forms).any?)
      end
    end

    def live?(document)
      !document.key?("pid") || alive?(document.fetch("pid"))
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::EPERM
      true
    rescue Errno::ESRCH
      false
    end

    def repositories(paths)
      roots = paths.uniq.flat_map do |path|
        # Check enclosing lexical repos as well as physical paths. A config
        # can survive missing/broken Git metadata, so don't require .git first.
        enclosing = []
        cursor = path
        loop do
          if git_marker?(cursor) || File.file?(File.join(cursor, Config::CONFIG_RELATIVE_PATH))
            enclosing << cursor
          end
          parent = File.dirname(cursor)
          break if cursor == parent

          cursor = parent
        end
        enclosing
      end
      roots = roots.map { |root| File.realpath(root) }.uniq
      roots.each_with_object({}) do |root, repos|
        next if repos.key?(root)

        common = Lanes.common_dir(root)
        # An invalid .git (including an empty directory) can send Git up to a
        # parent repo. Check the boundary even if a marker was present.
        top = common && Lanes.toplevel(root)
        common = nil unless top && physical_path(top) == root
        main = common ? Lanes.main_root(root, common: common) : root
        if (!common && git_marker?(root)) || !main || (common && !git_marker?(main))
          raise Refused, "refused: #{one_line(root)}: lease files cannot be located (cannot establish owning Git repository)"
        end
        main = File.realpath(main)
        repos[root] = [common, main]
        roots << main unless repos.key?(main)
      end
    end

    def git_marker?(path)
      git = File.join(path, ".git")
      File.exist?(git) || File.symlink?(git)
    end

    def path_forms(path)
      [expanded_path(path), physical_path(path)].compact.uniq
    end

    def expanded_path(path)
      File.expand_path(path)
    rescue ArgumentError
      nil
    end

    def physical_path(path)
      File.realpath(path)
    rescue Errno::ENOENT, Errno::ENOTDIR
      # Resolve the existing prefix of a not-yet-created worktree, but do
      # not preserve a dangling symlink that may later point anywhere.
      return if File.symlink?(path)

      parent = File.dirname(path)
      base = physical_path(parent) unless parent == path
      File.join(base, File.basename(path)) if base
    rescue SystemCallError
      nil
    end

    def inside?(paths, bases)
      bases.any? do |base|
        prefix = base.end_with?(File::SEPARATOR) ? base : base + File::SEPARATOR
        paths.any? { |path| path == base || path.start_with?(prefix) }
      end
    end

    def one_line(text)
      text.gsub("\n", '\\n').gsub("\r", '\\r')
    end
  end
end
