# frozen_string_literal: true

module HealthHelper
  # The queued-job maintenance panel's rows: every (job_class, queue_name) pair
  # with jobs that are unfinished, unstarted and unclaimed. Memoized per request
  # so the panel and its empty-state check agree on one read.
  #
  # Never raises. This is one panel on a page whose whole job is to be readable
  # when the instance is unwell, and a `good_jobs` read that fails must cost the
  # panel, not the dashboard.
  def queued_job_maintenance_rows
    @queued_job_maintenance_rows ||= QueuedJobMaintenance.breakdown
  rescue StandardError => e
    Rails.logger.error("[health] could not read the queued job breakdown: #{e.class}: #{e.message}")
    []
  end

  def status_banner_class(status)
    case status.status
    when :healthy
      "bg-green-50 border border-green-200"
    when :warning
      "bg-yellow-50 border border-yellow-200"
    when :critical
      "bg-red-50 border border-red-200"
    else
      "bg-gray-50 border border-gray-200"
    end
  end

  def status_text_class(status)
    case status.status
    when :healthy
      "text-green-800"
    when :warning
      "text-yellow-800"
    when :critical
      "text-red-800"
    else
      "text-gray-800"
    end
  end

  def status_subtext_class(status)
    case status.status
    when :healthy
      "text-green-600"
    when :warning
      "text-yellow-600"
    when :critical
      "text-red-600"
    else
      "text-gray-600"
    end
  end

  def status_icon(status)
    case status.status
    when :healthy
      content_tag(:svg, class: "h-5 w-5 text-green-400", xmlns: "http://www.w3.org/2000/svg", viewBox: "0 0 20 20", fill: "currentColor") do
        content_tag(:path, nil, fill_rule: "evenodd", d: "M10 18a8 8 0 100-16 8 8 0 000 16zm3.707-9.293a1 1 0 00-1.414-1.414L9 10.586 7.707 9.293a1 1 0 00-1.414 1.414l2 2a1 1 0 001.414 0l4-4z", clip_rule: "evenodd")
      end
    when :warning
      content_tag(:svg, class: "h-5 w-5 text-yellow-400", xmlns: "http://www.w3.org/2000/svg", viewBox: "0 0 20 20", fill: "currentColor") do
        content_tag(:path, nil, fill_rule: "evenodd", d: "M8.257 3.099c.765-1.36 2.722-1.36 3.486 0l5.58 9.92c.75 1.334-.213 2.98-1.742 2.98H4.42c-1.53 0-2.493-1.646-1.743-2.98l5.58-9.92zM11 13a1 1 0 11-2 0 1 1 0 012 0zm-1-8a1 1 0 00-1 1v3a1 1 0 002 0V6a1 1 0 00-1-1z", clip_rule: "evenodd")
      end
    when :critical
      content_tag(:svg, class: "h-5 w-5 text-red-400", xmlns: "http://www.w3.org/2000/svg", viewBox: "0 0 20 20", fill: "currentColor") do
        content_tag(:path, nil, fill_rule: "evenodd", d: "M10 18a8 8 0 100-16 8 8 0 000 16zM8.707 7.293a1 1 0 00-1.414 1.414L8.586 10l-1.293 1.293a1 1 0 101.414 1.414L10 11.414l1.293 1.293a1 1 0 001.414-1.414L11.414 10l1.293-1.293a1 1 0 00-1.414-1.414L10 8.586 8.707 7.293z", clip_rule: "evenodd")
      end
    else
      content_tag(:svg, class: "h-5 w-5 text-gray-400", xmlns: "http://www.w3.org/2000/svg", viewBox: "0 0 20 20", fill: "currentColor") do
        content_tag(:path, nil, fill_rule: "evenodd", d: "M18 10a8 8 0 11-16 0 8 8 0 0116 0zm-7-4a1 1 0 11-2 0 1 1 0 012 0zM9 9a1 1 0 000 2v3a1 1 0 001 1h1a1 1 0 100-2v-3a1 1 0 00-1-1H9z", clip_rule: "evenodd")
      end
    end
  end

  def status_badge(status)
    badge_class = case status.status
    when :healthy
      "bg-green-100 text-green-800"
    when :warning
      "bg-yellow-100 text-yellow-800"
    when :critical
      "bg-red-100 text-red-800"
    else
      "bg-gray-100 text-gray-800"
    end

    content_tag(:span, status.status.to_s.capitalize, class: "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium #{badge_class}")
  end

  # The pill on the Post-Deploy Tasks panel. `blocked` is not a status the model
  # stores — it is `failed` with the retries spent — but it is the one a reader
  # has to act on, so it gets its own colour.
  def post_deploy_task_status_class(task)
    return "bg-red-100 text-red-800" if task[:blocked]

    case task[:status]
    when "succeeded" then "bg-green-100 text-green-800"
    when "running" then "bg-blue-100 text-blue-800"
    when "failed" then "bg-yellow-100 text-yellow-800"
    else "bg-gray-100 text-gray-800"
    end
  end

  # One agent process as the worker last saw it: a row of AgentProcessReader.
  def agent_process_state(process)
    "#{agent_process_activity(process)}#{", left behind by its turn" if process["left_behind"]}"
  end

  def agent_process_activity(process)
    wait = ->(key) { HealthMonitorService.format_wait(process[key]) }
    case process["state"]
    when "blocked"
      "blocked in the kernel for #{wait.("blocked_seconds")}#{" (#{process["waiting_in"]})" if process["waiting_in"]}"
    when "no_output" then "no output yet, #{wait.("silent_seconds")} after it started"
    when "gone" then "exited"
    when "unknown"
      case process["detail"]
      when "elsewhere" then "not known: started in another container"
      when "unidentified" then "not known: its identity was not recorded"
      else "not known: the worker cannot read it"
      end
    else process["waits_readable"] == false ? "running, kernel waits not readable" : "alive"
    end
  end

  # The pill on each Cron Freshness row. `stale` is what pages; `overdue` is behind
  # but left to the queue gates, so it is a warning colour rather than an alarm.
  def cron_freshness_state_class(state)
    case state
    when :stale then "bg-red-100 text-red-800"
    when :overdue then "bg-yellow-100 text-yellow-800"
    when :fresh then "bg-green-100 text-green-800"
    else "bg-gray-100 text-gray-800"
    end
  end
end
