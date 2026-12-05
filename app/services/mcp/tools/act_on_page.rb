# frozen_string_literal: true

module Mcp
  module Tools
    # One action on the page in the calling session's browser tab, through the
    # DOM: the way to use a page that offers no WebMCP tool for the job.
    # Relayed through the browser extension's side panel
    # (BrowserInteractive::PageToolCall), which is also where the human is asked.
    class ActOnPage < Tool
      tool_name "act_on_page"

      ACTIONS = BrowserToolCall::ACTIONS
      # Which arguments each action reads. Anything else is dropped before the
      # call leaves, so the browser is never handed an argument it did not ask for.
      ARGUMENTS = {
        "click" => %w[ref],
        "type" => %w[ref text submit],
        "select_option" => %w[ref value],
        "press_key" => %w[key ref],
        "scroll" => %w[direction ref],
        "navigate" => %w[url],
        "go_back" => [],
        "wait" => %w[seconds]
      }.freeze
      REQUIRED = {
        "click" => %w[ref], "type" => %w[ref text], "select_option" => %w[ref value], "press_key" => %w[key], "navigate" => %w[url]
      }.freeze
      TEXT_MAX = 10_000

      description <<~DESC
        Do one thing on the web page in the user's browser tab, as the user: they see it happen. Use `ref` numbers from `read_page`. Prefer the page's own WebMCP tools (`list_page_tools`, `call_page_tool`) when one covers the job.

        Actions:
        - `click` (`ref`): click a link, button or other element.
        - `type` (`ref`, `text`, optional `submit: true`): replace a field's contents with `text`; `submit` then presses Enter. Password fields are refused: ask the user to type those.
        - `select_option` (`ref`, `value`): choose an option in a dropdown, by its value or its visible label.
        - `press_key` (`key`, optional `ref`): press a key such as "Enter", "Escape", "Tab" or "ArrowDown" on the element, or on whatever has focus.
        - `scroll` (`direction`: "up", "down", "top" or "bottom"; or `ref` to bring an element into view).
        - `navigate` (`url`): go to an http(s) URL in the same tab. A site the user has not approved for this conversation is withheld until they approve it.
        - `go_back`: the browser's Back.
        - `wait` (`seconds`, at most 10): let the page settle.

        An action that changes something may first wait for the user to approve it in the browser; if they decline, it does not run, and you should not retry without asking. The answer says what happened and the page's URL afterwards. Read the page again to see the result: references do not survive a navigation or a redraw.
      DESC

      input_schema({
        type: "object",
        properties: {
          action: { type: "string", enum: ACTIONS },
          ref: { type: "number", description: "An element's reference number from read_page." },
          text: { type: "string", description: "For type: the text to put in the field." },
          submit: { type: "boolean", description: "For type: press Enter afterwards." },
          value: { type: "string", description: "For select_option: the option's value or visible label." },
          key: { type: "string", description: "For press_key: a key name, e.g. \"Enter\"." },
          direction: { type: "string", enum: %w[up down top bottom], description: "For scroll." },
          url: { type: "string", description: "For navigate: an http(s) URL." },
          seconds: { type: "number", description: "For wait: how long, at most 10." }
        },
        required: [ "action" ]
      })

      def call(args)
        link = BrowserLinkLookup.for!(context)
        action = require_arg(args, "action").to_s
        raise ToolError, "action must be one of #{ACTIONS.join(', ')}." unless ACTIONS.include?(action)

        arguments = args.slice(*ARGUMENTS.fetch(action)).compact
        REQUIRED.fetch(action, []).each do |name|
          raise ToolError, "#{action} needs \"#{name}\"." if arguments[name].nil? || arguments[name].to_s.empty?
        end
        raise ToolError, "scroll needs \"direction\" or \"ref\"." if action == "scroll" && arguments.empty?
        raise ToolError, "text is too long (maximum #{TEXT_MAX.to_fs(:delimited)} characters)." if arguments["text"].to_s.length > TEXT_MAX

        if action == "navigate"
          raise ToolError, "navigate needs an http(s) URL." if BrowserLink.origin_of(arguments["url"]).nil?
        end

        outcome = BrowserInteractive::PageToolCall.new(
          link: link, kind: BrowserToolCall::ACT, name: action, arguments: arguments
        ).call
        raise ToolError, outcome.text unless outcome.ok?

        outcome.text
      end
    end
  end
end
