# frozen_string_literal: true

require "open3"

# The gate in front of every test that starts a real container.
#
# Such a test runs under CI, where a missing Docker FAILS so the coverage cannot go quiet,
# and on a developer machine that has Docker. It does not run inside a sysbox container,
# which is where an agent session on a nested-Docker worker runs: the suite is parallel, and
# several nested containers starting at once can stall the nested runtime for everything else
# that shares it. test/contracts/container_tests_gate_contract_test.rb holds every test file
# to using this.
module ContainerTestHelpers
  # Call before the first `docker` command.
  #
  # @param compose [Boolean] whether the test also needs the compose plugin
  def require_container_runtime!(compose: false)
    under_ci = ENV["CI"].present? # so setting CI by hand inside sysbox runs them there
    if !under_ci && ContainerTestHelpers.inside_sysbox?
      skip "starts real containers, and this is a sysbox container: nested containers starting in " \
           "parallel can stall the Docker daemon other sessions share. It runs under CI."
    end
    return if docker_answers?("info") && (!compose || docker_answers?("compose", "version"))

    needed = compose ? "Docker with the compose plugin" : "Docker"
    flunk "#{needed} is required for this test under CI" if under_ci
    skip "#{needed} is not available; this test runs under CI"
  end

  # Sysbox mounts its own filesystem over parts of /proc in every container it runs, and
  # containers nested in one inherit those mounts.
  def self.inside_sysbox?(mounts = "/proc/mounts")
    File.foreach(mounts).any? { |line| line.start_with?("sysboxfs /proc/") }
  rescue SystemCallError
    false
  end

  private

  def docker_answers?(*command)
    _out, _err, status = Open3.capture3("docker", *command)
    status.success?
  rescue SystemCallError
    false
  end
end
