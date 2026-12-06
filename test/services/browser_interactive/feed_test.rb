# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class BrowserInteractive::FeedTest < ActiveSupport::TestCase
  test "the first user message is the human's words, tool results go, tool calls become names" do
    session = sessions(:waiting)
    session.metadata = { "original_prompt" => "What is in my cart?" }
    session.stubs(:formatted_conversation).returns([
      { role: "user", content: "<context-about-user's-current-view>…</context-about-user's-current-view>\n\nWhat is in my cart?", transcript_index: 0, timestamp: "t0" },
      { role: "assistant", content: "**Using tool: Bash**\nlist\n```\nls\n```", has_tool_use: true, transcript_index: 1 },
      { role: "user", content: "**Tool Result:**\n```\nfile\n```", has_tool_result: true, transcript_index: 2 },
      { role: "assistant", content: "Two widgets.\n\n**Using tool: Read**", has_tool_use: true, transcript_index: 3 },
      { role: "user", content: "Thanks", transcript_index: 4 }
    ])

    messages = BrowserInteractive::Feed.messages(session)
    assert_equal [ 0, 1, 3, 4 ], messages.map { |m| m[:index] }
    assert_equal "What is in my cart?", messages[0][:text]
    assert_equal [ "", [ "Bash" ] ], messages[1].values_at(:text, :tools)
    assert_equal [ "Two widgets.", [ "Read" ] ], messages[2].values_at(:text, :tools)
    assert_equal "Thanks", messages[3][:text]

    assert_equal [ 3, 4 ], BrowserInteractive::Feed.messages(session, after: 1).map { |m| m[:index] }
    assert_equal "Thanks", BrowserInteractive::Feed.messages(session, after: 3).first[:text], "a later user message is never swapped for the original prompt"
  end
end
