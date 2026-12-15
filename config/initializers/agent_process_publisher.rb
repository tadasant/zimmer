# frozen_string_literal: true

# Publish what the worker can see of its agent processes, for the health report the web
# container serves. The gate is AgentProcessPublisher.should_start?: the worker only.
#
# Inside `after_initialize` because an `app/` constant cannot be loaded from an initializer
# body (config/initializers/queue_liveness_watchdog.rb).
Rails.application.config.after_initialize do
  AgentProcessPublisher.start! if AgentProcessPublisher.should_start?
end
