# frozen_string_literal: true

# Service for cleaning up Docker Compose resources associated with a clone directory.
#
# When agent sessions use Docker containers (via .agent-containers/docker-compose.dev.yml),
# archiving the session should tear down those containers, volumes, and networks.
# Without this they accumulate in whichever daemon `docker` reaches: the worker's nested
# daemon on a deployed Zimmer (docs/operate/nested-docker.md), the host's on a workstation.
#
# The compose file is never read. It is the session's, and parsing one is not passive: it
# can pull in other files, read the caller's environment and name programs for the CLI to
# run, all with the app's privileges. What the stack consists of is asked of the daemon
# instead. Compose labels every container with the directory its project was started from,
# which finds the clone's projects, and `docker compose -p <name> down` removes a project
# by its labels alone. The file's existence is only a cheap "this clone may have a stack".
#
# Usage:
#   DockerComposeCleanupService.cleanup(clone_path)
#
class DockerComposeCleanupService
  COMPOSE_FILE_RELATIVE_PATH = ".agent-containers/docker-compose.dev.yml"
  COMPOSE_DOWN_TIMEOUT = 120 # seconds — overall timeout for tearing down one clone's stacks
  CONTAINER_STOP_TIMEOUT = 30 # seconds — per-container stop grace period passed to docker compose

  PROJECT_LABEL = "com.docker.compose.project"
  WORKING_DIR_LABEL = "com.docker.compose.project.working_dir"

  # Compose's own rule for a project name. Anything else did not come from Compose.
  PROJECT_NAME = /\A[a-z0-9][a-z0-9_-]*\z/

  # Compose looks for a file to load in its working directory and every parent, even when
  # the project is given by name. Nothing but root can put one here.
  NEUTRAL_DIRECTORY = "/"

  # The variables that name a file for Compose to load, wherever it runs from.
  NO_COMPOSE_FILE = { "COMPOSE_FILE" => nil, "COMPOSE_ENV_FILES" => nil, "COMPOSE_PROJECT_NAME" => nil }.freeze

  # `docker ps` failed, so what there is to remove is unknown.
  class ListingFailed < StandardError; end

  class << self
    # Clean up Docker Compose resources for a clone directory: every project started from
    # the clone's compose directory loses its containers, volumes, and networks.
    #
    # @param clone_path [String] the path to the clone directory
    # @return [Boolean] true if cleanup was attempted, false if skipped (no compose file)
    def cleanup(clone_path)
      return false unless clone_path

      compose_file = File.join(clone_path, COMPOSE_FILE_RELATIVE_PATH)
      return false unless File.exist?(compose_file)

      deadline = BoundedSubprocess.monotonic_now + COMPOSE_DOWN_TIMEOUT
      projects = projects_started_from(File.dirname(File.expand_path(compose_file)), deadline)
      if projects.any?
        Rails.logger.info "[DockerComposeCleanupService] Tearing down #{projects.join(', ')}, started from #{clone_path}"
      end
      projects.each { |project| run_compose_down(project, deadline) }
      true
    rescue ListingFailed
      # Already logged, at WARN: a worker without nested Docker has no daemon to ask, so
      # this is how every cleanup there goes.
      false
    rescue StandardError => e
      Rails.logger.error "[DockerComposeCleanupService] Error during Docker cleanup for #{clone_path}: #{e.class} - #{e.message}"
      # Don't re-raise — Docker cleanup failure should not prevent clone directory cleanup
      false
    end

    private

    # @return [Array<String>] names of the Compose projects whose containers, running or
    #   not, were all started from `directory`
    #
    # All of them, because two clones can use one project name (the dev stack's compose file
    # hardcodes one), and taking a project down takes all of it. A shared one is left for
    # the other clone's cleanup, or for DockerCleanupJob once it is stale.
    def projects_started_from(directory, deadline)
      projects = container_labels(WORKING_DIR_LABEL, directory, PROJECT_LABEL, deadline).grep(PROJECT_NAME)
      projects.select do |project|
        others = container_labels(PROJECT_LABEL, project, WORKING_DIR_LABEL, deadline) - [ directory ]
        next true if others.empty?

        Rails.logger.info "[DockerComposeCleanupService] Leaving #{project}: it also has containers from #{others.join(', ')}"
        false
      end
    end

    # The distinct values of `wanted` on every container whose `label` is `value`.
    def container_labels(label, value, wanted, deadline)
      stdout, stderr, status = run_docker(
        [ "docker", "ps", "--all", "--filter", "label=#{label}=#{value}", "--format", %({{.Label "#{wanted}"}}) ],
        deadline
      )
      return stdout.lines.map(&:strip).uniq if SubprocessStatus.success?(status)

      log_failure("Listing the containers with #{label}=#{value}", stdout, stderr, status)
      raise ListingFailed
    end

    def run_compose_down(project, deadline)
      stdout, stderr, status = run_docker(
        [ "docker", "compose", "-p", project,
          "down", "-v", "--remove-orphans",
          "--timeout", CONTAINER_STOP_TIMEOUT.to_s ],
        deadline
      )

      if SubprocessStatus.success?(status)
        Rails.logger.info "[DockerComposeCleanupService] Docker Compose down succeeded for #{project}"
      else
        log_failure("Docker Compose down for #{project}", stdout, stderr, status)
      end
    end

    def run_docker(command, deadline)
      remaining = [ deadline - BoundedSubprocess.monotonic_now, 1 ].max
      BoundedSubprocess.run(command, timeout: remaining, env: NO_COMPOSE_FILE, cwd: NEUTRAL_DIRECTORY)
    end

    def log_failure(what, stdout, stderr, status)
      Rails.logger.warn "[DockerComposeCleanupService] #{what} failed " \
        "(#{SubprocessStatus.describe_failure(status)}): stdout=#{stdout.to_s.truncate(500)} stderr=#{stderr.to_s.truncate(500)}"
    end
  end
end
