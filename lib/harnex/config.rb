require "json"

module Harnex
  module Config
    CONFIG_RELATIVE_PATH = File.join(".harnex", "config.json").freeze
    PHASE_POLICIES = %w[warn reject].freeze
    RETENTION_DIRS = %w[events output receipts].freeze
    RETENTION_FIELDS = %w[max_age_days max_bytes].freeze
    LANE_TEMPLATES = %w[worktree_path branch].freeze
    RETENTION_ENV = {
      "events" => {
        "max_age_days" => "HARNEX_EVENTS_MAX_AGE_DAYS",
        "max_bytes" => "HARNEX_EVENTS_MAX_BYTES"
      },
      "output" => {
        "max_age_days" => "HARNEX_OUTPUT_MAX_AGE_DAYS",
        "max_bytes" => "HARNEX_OUTPUT_MAX_BYTES"
      },
      "receipts" => {
        "max_age_days" => "HARNEX_RECEIPTS_MAX_AGE_DAYS",
        "max_bytes" => "HARNEX_RECEIPTS_MAX_BYTES"
      }
    }.freeze
    DEFAULT_RETENTION_LIMITS = RETENTION_DIRS.to_h do |dir|
      [dir, { "max_age_days" => 45, "max_bytes" => 1_073_741_824 }]
    end.freeze

    ConfigError = Class.new(StandardError)

    RepoConfig = Struct.new(:root, :path, :data, keyword_init: true) do
      def present?
        !path.nil? && File.file?(path)
      end

      def phase
        data.is_a?(Hash) ? data["phase"] : nil
      end

      def retention
        data.is_a?(Hash) ? data["retention"] : nil
      end

      def lanes
        data.is_a?(Hash) ? data["lanes"] : nil
      end

      def leases
        data.is_a?(Hash) ? data["leases"] : nil
      end
    end

    module_function

    def load_repo(start_path, env: nil)
      root = env ? DispatchHistory.find_git_root(start_path, env: env) : DispatchHistory.find_git_root(start_path)
      return RepoConfig.new(root: nil, path: nil, data: {}) unless root

      path = File.join(root, CONFIG_RELATIVE_PATH)
      parsed = read_document(path)
      validate_document!(parsed, path)
      RepoConfig.new(root: root, path: path, data: parsed)
    end

    # Lease discovery may look in a different checkout from the command's
    # dispatch root. Do not apply unrelated phase/retention policy from it.
    def leases_at(root)
      path = File.join(root, CONFIG_RELATIVE_PATH)
      begin
        document = read_document(path)
      rescue ConfigError, SystemCallError
        # Extra discovery is not legacy repo config loading. Only a found
        # declaration opts in; normal config consumers still report errors.
        return []
      end
      return [] unless document.is_a?(Hash) && document.key?("leases")

      leases = document.fetch("leases")
      validate_leases!(leases, path)
      leases
    end

    def read_document(path)
      File.file?(path) ? JSON.parse(File.read(path)) : {}
    rescue JSON::ParserError => e
      raise ConfigError, "#{path}: malformed JSON: #{e.message}"
    end

    def validate_document!(document, path)
      unless document.is_a?(Hash)
        raise ConfigError, "#{path}: config must be a JSON object"
      end

      validate_phase!(document["phase"], path) if document.key?("phase")
      validate_retention!(document["retention"], path) if document.key?("retention")
      validate_lanes!(document["lanes"], path) if document.key?("lanes")
      validate_leases!(document["leases"], path) if document.key?("leases")
    end

    def validate_leases!(leases, path)
      raise ConfigError, "#{path}: $.leases must be an array" unless leases.is_a?(Array)

      leases.each_with_index do |entry, index|
        label = "#{path}: $.leases[#{index}]"
        raise ConfigError, "#{label} must be an object" unless entry.is_a?(Hash)
        unless (entry.keys - %w[file lock exempt_env]).empty?
          raise ConfigError, "#{label} supports only file, lock and exempt_env"
        end

        validate_lease_filename!(entry["file"], "#{label}.file")
        validate_lease_filename!(entry["lock"], "#{label}.lock") if entry.key?("lock")
        next unless entry.key?("exempt_env")

        env = entry["exempt_env"]
        next if env.is_a?(String) && env.ascii_only? && env.match?(/\A[A-Z_][A-Z0-9_]*\z/)

        raise ConfigError, "#{label}.exempt_env must match [A-Z_][A-Z0-9_]*"
      end
    end

    def validate_lease_filename!(name, label)
      return if name.is_a?(String) && name.valid_encoding? && !name.empty? && !%w[. ..].include?(name) && !name.match?(/[\/\x00]/)

      raise ConfigError, "#{label} must be a plain file name"
    end

    # #90: where worktree lanes live and what their branches are called,
    # e.g. {"worktree_path": "../{name}", "branch": "night/{mm}{dd}_{name}"}.
    def validate_lanes!(lanes, path)
      raise ConfigError, "#{path}: $.lanes must be an object" unless lanes.is_a?(Hash)

      lanes.each do |key, template|
        unless LANE_TEMPLATES.include?(key)
          raise ConfigError, "#{path}: $.lanes.#{key} is not supported (expected #{LANE_TEMPLATES.join(' or ')})"
        end
        next if template.is_a?(String) && template.include?("{name}")

        raise ConfigError, "#{path}: $.lanes.#{key} must be a string containing {name}"
      end
    end

    def validate_phase!(phase, path)
      unless phase.is_a?(Hash)
        raise ConfigError, "#{path}: $.phase must be an object"
      end

      allowlist = phase["allowlist"]
      unless allowlist.is_a?(Array)
        raise ConfigError, "#{path}: $.phase.allowlist must be an array"
      end

      allowlist.each_with_index do |entry, index|
        next if entry.is_a?(String) && !entry.strip.empty?

        raise ConfigError,
          "#{path}: $.phase.allowlist[#{index}] must be a non-empty string"
      end

      policy = phase["policy"]
      unless PHASE_POLICIES.include?(policy)
        raise ConfigError,
          "#{path}: $.phase.policy must be one of #{PHASE_POLICIES.join(', ')}"
      end
    end

    def retention_limits(start_path = Dir.pwd, env: ENV, config: nil)
      config ||= load_repo(start_path)
      limits = deep_dup_retention_defaults
      retention = config.retention

      if retention
        RETENTION_DIRS.each do |dir|
          next unless retention.key?(dir)

          RETENTION_FIELDS.each do |field|
            next unless retention.fetch(dir).key?(field)

            limits.fetch(dir)[field] = parse_positive_integer!(
              retention.fetch(dir).fetch(field),
              "#{config.path}: $.retention.#{dir}.#{field}"
            )
          end
        end
      end

      RETENTION_ENV.each do |dir, fields|
        fields.each do |field, name|
          next unless env.key?(name)

          limits.fetch(dir)[field] = parse_positive_integer!(
            env.fetch(name),
            name
          )
        end
      end

      limits
    end

    def validate_retention!(retention, path)
      unless retention.is_a?(Hash)
        raise ConfigError, "#{path}: $.retention must be an object"
      end

      retention.each do |dir, value|
        unless RETENTION_DIRS.include?(dir)
          raise ConfigError,
            "#{path}: $.retention.#{dir} is not supported (expected events, output, or receipts)"
        end
        unless value.is_a?(Hash)
          raise ConfigError, "#{path}: $.retention.#{dir} must be an object"
        end

        value.each do |field, limit|
          unless RETENTION_FIELDS.include?(field)
            raise ConfigError,
              "#{path}: $.retention.#{dir}.#{field} is not supported"
          end

          parse_positive_integer!(
            limit,
            "#{path}: $.retention.#{dir}.#{field}"
          )
        end
      end
    end

    def parse_positive_integer!(value, label)
      text = value.to_s.strip
      unless text.match?(/\A[0-9]+\z/)
        raise ConfigError, "#{label} must be a positive integer"
      end

      integer = Integer(text)
      raise ConfigError, "#{label} must be a positive integer" if integer <= 0

      integer
    end

    def deep_dup_retention_defaults
      DEFAULT_RETENTION_LIMITS.transform_values(&:dup)
    end
  end
end
