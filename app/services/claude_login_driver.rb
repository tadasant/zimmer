# frozen_string_literal: true

# Drives `claude auth login --claudeai` for the UI Authenticate flow.
#
# Unlike Codex device-auth, the Claude CLI cannot complete on its own: it prints
# an OAuth authorization URL, then blocks on a "Paste code here if prompted >"
# stdin prompt. The user authorizes in their browser, copies the resulting code,
# and pastes it into the UI; RuntimeLoginJob writes it to the held-open CLI's
# stdin. We point CLAUDE_CONFIG_DIR at a scratch dir so the login writes its
# identity/credentials there instead of clobbering the worker's live ~/.claude.
class ClaudeLoginDriver < RuntimeLoginDriver
  # The OAuth authorization URL the CLI prints. The host has moved between CLI
  # releases — claude.com/cai/oauth/authorize, platform.claude.com/oauth/authorize
  # (the --console variant), and, from Claude Code 2.1.330,
  # claude.ai/oauth/authorize — and a miss here is silent: the CLI still prints
  # its paste prompt, so the panel would sit on "waiting for link…" forever. So
  # the pattern accepts any path ending in /oauth/authorize on an Anthropic-owned
  # host (claude.ai, claude.com, anthropic.com and their subdomains) rather than
  # pinning one spelling. The tail is built from URL_CHAR rather than `\S` so a
  # match stops at a control character instead of swallowing the terminal
  # decoration around the link — see RuntimeLoginDriver::URL_CHAR.
  URL_REGEX = %r{https://(?:[a-z0-9-]+\.)*(?:claude\.ai|claude\.com|anthropic\.com)(?:/[\w.-]+)*/oauth/authorize\?#{URL_CHAR}+}i
  # The CLI's stdin prompt that signals it is ready for the pasted auth code.
  PASTE_PROMPT = /Paste code here/i
  # Lines the CLI prints when a login can't complete. `Login failed:` is the
  # canonical one (it carries the underlying cause, e.g. a DNS/network error from
  # the token exchange — "Login failed: getaddrinfo ESERVFAIL platform.claude.com");
  # the others cover a rejected or expired pasted code. Ordered longest-signal
  # first; the first pattern that matches the output wins.
  FAILURE_LINE_PATTERNS = [
    /Login failed:[^\n]*/i,
    /Invalid code[^\n]*/i,
    /(?:code|token)[^\n]*(?:expired|invalid)[^\n]*/i
  ].freeze

  def command
    [ "auth", "login", "--claudeai" ]
  end

  def env(config_dir)
    { "CLAUDE_CONFIG_DIR" => config_dir }
  end

  def parse_verification(clean_buffer)
    { url: clean_buffer[URL_REGEX], code: nil }
  end

  def completion_mode
    :paste
  end

  def paste_prompt
    PASTE_PROMPT
  end

  # Read the scratch config dir the CLI populated and store the credentials.
  # Gated by a strict identity check: the email the CLI authenticated as must
  # equal the account's email, so a user can't accidentally attach the wrong
  # subscription to a pool row. Stores the same oauth_config shape every other
  # capture path does — { "claude_json" => ..., "credentials_json" => ... }.
  def capture!(config_dir, account)
    credentials_path = credentials_path_in(config_dir)
    raise "claude login did not produce credentials" unless credentials_path && File.exist?(credentials_path)

    credentials_json = JSON.parse(File.read(credentials_path))
    claude_json_path = File.join(config_dir, ".claude.json")
    claude_json = File.exist?(claude_json_path) ? JSON.parse(File.read(claude_json_path)) : {}

    captured_email = ClaudeAccount.extract_oauth_email(claude_json["oauthAccount"])
    if captured_email.present? && captured_email.casecmp?(account.email) == false
      raise "claude login authenticated as #{captured_email}, expected #{account.email}"
    end

    unless complete_oauth?(credentials_json)
      raise "claude login credentials are incomplete (missing accessToken or refreshToken)"
    end

    # A complete token pair is not a working one. This is an activation path like
    # any other — the row it writes goes straight into the rotation pool — so it
    # gets the same non-consuming probe rotation and bootstrap use (#239): present
    # the freshly-minted access token and see whether Anthropic honours it. A
    # probe that cannot reach Anthropic says nothing and does not block the login.
    captured_token = credentials_json.dig("claudeAiOauth", "accessToken")
    probe = QuotaCheckService.check_with_token(captured_token)
    if probe.rejected?
      raise "claude login produced credentials Anthropic rejected — the login did not complete against a usable account"
    end

    account.update!(
      oauth_config: { "claude_json" => claude_json, "credentials_json" => credentials_json },
      status: :active
    )

    # The probe above is the one piece of evidence anybody has about this brand
    # new token, and the card is about to be asked what it means. Recorded AFTER
    # the write, because storing a new access token retires whatever verdict the
    # row was carrying — see ClaudeAccount#credential_state. An unreachable probe
    # records nothing and the row reads "stored, unverified", which is the truth.
    account.record_credential_probe!(probe, probed_token: captured_token)

    # The row above is the whole capture, including for the account that is
    # CURRENT. That used to be the trap: writing only the DB made a successful
    # re-auth of the current account a no-op, because the live
    # ~/.claude/.credentials.json every session read kept the broken tokens and
    # the UI said "authenticated" while every transcript said "Not logged in ·
    # Please run /login" (issue #618, holes 2 and 3). With the shared file gone,
    # re-auth is scratch login → validate → write the DB → done: there is no
    # second store for the update to fail to reach, no separate Switch step to
    # make it take, and the next session to spawn reads the new token out of the
    # row.

    # A human just re-authenticated this account, which is the only signal that
    # actually retires the needs_reauth nag. Release the alert throttle here rather
    # than from ClaudeAccount's status callback: plenty of machinery writes
    # `active` without a human involved (the auto-heal sweep, a recovery probe),
    # and releasing on those turns a drained pool into an alert per attempt.
    account.clear_reauth_alert!
    AccountOutage.login_restored!(account.runtime)

    # Sessions parked because the pool had no usable account wait on the sweep in
    # QuotaResetCheckerJob. A human re-authenticating is the clearest recovery
    # signal there is, so run that sweep now rather than up to fifteen minutes later.
    AuthOutageParkService.request_prompt_wake!
  end

  # The Claude CLI keeps its interactive TUI open after a successful code paste
  # ("Login successful!" without exiting), so the login job can't rely on a PTY
  # EOF to know it's done. It instead watches for the credentials file landing in
  # the scratch dir with a usable OAuth token pair — exactly the precondition
  # capture! needs — and captures as soon as it appears.
  #
  # It also requires the identity file (.claude.json carrying an email) to be
  # present, so capture!'s email-identity guard is actually exercised on the
  # proactive path. The old EOF path got this for free because the CLI had fully
  # exited by then; firing the instant .credentials.json lands could otherwise
  # capture in the window before the identity write and silently skip the
  # "authenticated as X, expected Y" check that keeps the wrong subscription from
  # attaching to a pool row.
  def credentials_ready?(config_dir)
    path = credentials_path_in(config_dir)
    return false unless path
    return false unless complete_oauth?(JSON.parse(File.read(path)))

    identity_email(config_dir).present?
  rescue JSON::ParserError, Errno::ENOENT
    # A file is mid-write (or vanished); treat as not-ready and retry next tick.
    false
  end

  # Pull the CLI's own "Login failed: …" (or rejected/expired-code) line out of
  # its output so a failed capture reports the real cause. Walks the cleaned
  # buffer newest-line-first and returns the matched substring of the most recent
  # line carrying any failure pattern: the CLI reprints the paste prompt and can
  # emit several attempts, so the latest reason is the operative one and must not
  # be shadowed by a stale earlier failure. nil when nothing matches, so the job
  # never resorts to dumping the verification URL/prompt noise.
  def login_failure_hint(clean_buffer)
    return nil if clean_buffer.blank?

    hit = clean_buffer.lines.reverse_each.filter_map do |line|
      FAILURE_LINE_PATTERNS.filter_map { |pattern| line[pattern] }.first
    end.first
    return nil if hit.blank?

    hit = hit.strip
    hit.length > 200 ? "#{hit[0, 197]}..." : hit
  end

  private

  # The email the CLI authenticated as, read from the scratch .claude.json the
  # login writes alongside the credentials. nil until that identity file lands.
  def identity_email(config_dir)
    claude_json_path = File.join(config_dir, ".claude.json")
    return nil unless File.exist?(claude_json_path)
    ClaudeAccount.extract_oauth_email(JSON.parse(File.read(claude_json_path))["oauthAccount"])
  end

  # A credentials_json holds a complete, usable subscription token pair. Delegates
  # to the single completeness invariant so the login boundary and the
  # token-persistence paths can never disagree on what "complete" means. Tolerant
  # of a non-object top-level value (a polling predicate must never raise).
  def complete_oauth?(credentials_json)
    ClaudeAccount.complete_claude_oauth?(credentials_json)
  end

  # CLAUDE_CONFIG_DIR layouts differ across CLI versions: some write
  # .credentials.json directly into the config dir, others nest it under
  # .claude/. Probe both.
  def credentials_path_in(config_dir)
    [
      File.join(config_dir, ".credentials.json"),
      File.join(config_dir, ".claude", ".credentials.json")
    ].find { |p| File.exist?(p) }
  end

  def executable_candidates
    [ "/home/rails/.local/bin/claude", File.join(Dir.home, ".local/bin/claude"), "claude" ]
  end
end
