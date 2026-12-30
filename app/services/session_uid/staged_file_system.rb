# frozen_string_literal: true

module SessionUid
  # The file system the config post-processor sees during a staged prepare
  # (PrepareStage): the files a prepare generates are the stage's, whatever the clone has
  # under those names, and every other path is the clone's.
  #
  # The post-processor keeps the real working directory, because it writes that path into
  # the config it generates.
  class StagedFileSystem < FileSystemAdapter
    STAGED = [ McpJsonConfigFormat::MCP_CONFIG_FILENAME, ".claude" ].freeze

    def initialize(clone:, working_directory:, stage:)
      @clone = clone
      @staged = STAGED.to_h { |name| [ File.join(working_directory, name), File.join(stage, name) ] }
    end

    # Every operation that takes one path first.
    %i[read write each_line exists? directory? glob children symlink? mtime mkdir_p rm_rf readable? binwrite binread open_binary].each do |operation|
      define_method(operation) do |path, *args, **options, &block|
        @clone.public_send(operation, located(path), *args, **options, &block)
      end
    end

    def chmod(mode, path) = @clone.chmod(mode, located(path))

    def rename(src, dest) = @clone.rename(located(src), located(dest))

    def cp_r(src, dest, exclude: []) = @clone.cp_r(located(src), located(dest), exclude: exclude)

    private

    def located(path)
      path = path.to_s
      @staged.each do |real, staged|
        return staged + path.delete_prefix(real) if path == real || path.start_with?("#{real}/")
      end
      path
    end
  end
end
