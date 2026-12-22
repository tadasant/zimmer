# frozen_string_literal: true

# Reports which jobs and which code use the worker's CPU. The gate is
# WorkerCpuSampler.should_start?: the worker only.
Rails.application.config.after_initialize do
  WorkerCpuSampler.start! if WorkerCpuSampler.should_start?
end
