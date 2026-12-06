# frozen_string_literal: true

require "test_helper"

class LiveConversations::HangUpRequestTest < ActiveSupport::TestCase
  test "a line that is only a request to hang up matches, whatever is said around it" do
    [
      "Hang up.", "hang up", "Zimmer, hang up.", "Okay, hang up please.", "End the call.", "end this call",
      "Stop listening.", "Goodbye!", "Bye.", "Bye bye", "That's all, bye.", "Thanks, you can hang up now.",
      "Alright, that’s it. Hang up.", "Okay. Hang it up. Thank you.", "Go ahead and end the call.", "We're done, goodbye."
    ].each { |line| assert LiveConversations::HangUpRequest.plain?(line), "expected #{line.inspect} to be a hang-up" }
  end

  test "anything more than the request does not match, so Claude decides" do
    [
      "", nil, "Don't hang up yet.", "Do not end the call.", "What happens if I say hang up?", "How do I make you stop listening?",
      "Pause.", "Yes, pause.", "Pause 12.", "Bye 2.", "Pause session 12.", "Tell the deploy session to pause.", "Hang up on the build agent.", "Say bye to Tadas.",
      "Hang up and start a session to fix the build.", "Never hang up on me.", "What's running?", "Can you end the call after this?"
    ].each { |line| assert_not LiveConversations::HangUpRequest.plain?(line), "expected #{line.inspect} not to be a hang-up" }
  end
end
