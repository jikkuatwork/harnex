module Harnex
  # A checkout fence for new launches and merges, not a lock-acquisition protocol.
  module Leases
    Refused = Class.new(StandardError)

    module_function

    # `repo` is discovery context, not a target (e.g. run --root or the main
    # checkout that provides a delegate's worktree template).
    def check!(*targets, repo: nil, exact: false)
      candidates = targets.flat_map { |path| path_forms(path) }.uniq
      roots = repo_roots(candidates + (repo ? path_forms(repo) : []))
      exemptions = {}
      roots.each do |root|
        entries = Config.leases_at(root)
        next if entries.empty?

        common, _, ok = Lanes.git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
        next unless ok

        entries.each do |entry|
          name = entry.fetch("file")
          env_name = entry["exempt_env"]
          value = env_name && ENV[env_name]
          # Preserve the caller's exemption across tmux's separate environment
          # and chdir, including an unset value (the server may have a stale one).
          exemptions[env_name] = absolute_env_value(value) if env_name

          begin
            checkout = live_checkout(File.join(common, name))
          rescue Unreadable
            checkout = Lanes.main_root(root) || root
            name = "#{name} is unreadable"
          end
          next unless checkout

          forms = path_forms(checkout)
          next if forms.none? { |base| candidates.any? { |path| matches?(path, base, exact) } }
          next if value && !value.empty? && (path_forms(value) & forms).any?

          raise Refused, "refused: #{one_line(checkout)} is leased (#{one_line(name)}); " \
                         "launch from another worktree or pass a cwd outside it"
        end
      end
      exemptions
    end

    Unreadable = Class.new(StandardError)
    private_constant :Unreadable

    def live_checkout(path)
      # Distinguish absent from a present but broken symlink or special file.
      begin
        File.lstat(path)
      rescue Errno::ENOENT
        return nil
      end
      raise Unreadable unless File.file?(path)

      lease = JSON.parse(File.read(path))
      checkout = lease.is_a?(Hash) && lease["checkout"]
      unless checkout.is_a?(String) && checkout.valid_encoding? && checkout.start_with?(File::SEPARATOR) && !checkout.include?("\0")
        raise Unreadable
      end
      return checkout unless lease.key?("pid")

      pid = lease["pid"]
      raise Unreadable unless pid.is_a?(Integer) && pid.positive?

      checkout if alive?(pid)
    rescue SystemCallError, IOError, JSON::ParserError, RangeError
      raise Unreadable
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::EPERM
      true
    rescue Errno::ESRCH
      false
    end

    def repo_roots(paths)
      roots = paths.uniq.flat_map do |path|
        # Include enclosing lexical repos even if a nested repo or a symlink
        # would make Git report a different toplevel from the candidate itself.
        enclosing = []
        cursor = path
        loop do
          enclosing << cursor if File.exist?(File.join(cursor, ".git"))
          parent = File.dirname(cursor)
          break if cursor == parent

          cursor = parent
        end
        enclosing
      end
      roots = roots.map { |root| physical_path(root) || root }.uniq
      roots.flat_map { |root| [root, Lanes.main_root(root)] }.compact.uniq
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
      # A planned worktree need not exist yet. Resolve its existing prefix so
      # a template through a directory symlink is still checked physically.
      parent = File.dirname(path)
      base = physical_path(parent) unless parent == path
      File.join(base, File.basename(path)) if base
    rescue SystemCallError
      nil
    end

    def matches?(path, base, exact)
      path == base || (!exact && path.start_with?(base.end_with?(File::SEPARATOR) ? base : base + File::SEPARATOR))
    end

    def absolute_env_value(value)
      return value if value.nil? || value.empty? || value.start_with?(File::SEPARATOR)

      tilde_path = expanded_path(value) if value.start_with?("~")
      tilde_path || File.join(Dir.pwd, value)
    end

    def one_line(text)
      text.gsub("\n", '\\n').gsub("\r", '\\r')
    end
  end
end
