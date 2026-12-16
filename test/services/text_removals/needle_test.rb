# frozen_string_literal: true

require "test_helper"

# Every value here is made up, or a card network's published test number.
class TextRemovals::NeedleTest < ActiveSupport::TestCase
  CARD = "4111111111111111"

  def remove(text, value, label: nil)
    TextRemovals::Spans.replace(text, TextRemovals::Spans.find(text, [ TextRemovals::Needle.new(value, label: label) ]))
  end

  test "a number is found with spaces, dashes, neither, and escaped separators, however it was given" do
    forms = [ CARD, "4111 1111 1111 1111", "4111-1111-1111-1111", "4111 1111 1111 1111", '4111\n1111\n1111\n1111', '4111\\\\u00a01111 1111 1111' ]
    forms.each do |stored|
      forms.each { |given| assert_equal "a [TEXT REMOVED], b", remove("a #{stored}, b", given), "#{given.inspect} in #{stored.inspect}" }
    end
  end

  test "a number inside a longer number is left alone, and one after a written-out line break is not" do
    assert_equal "94111111111111111", remove("94111111111111111", CARD)
    assert_equal '"x\n[TEXT REMOVED]\n"', remove(%q("x\n4111111111111111\n"), CARD)
  end

  test "text is found through JSON escaping at any depth, and whatever its case" do
    value = %q(Flat "B", 12/a Élan Road)
    once = value.to_json
    twice = once.to_json
    [ value, once[1..-2], twice[3..-4], value.upcase, 'Flat \u0022B\u0022, 12\/a Élan  Road' ].each do |stored|
      assert_equal "<[TEXT REMOVED]>", remove("<#{stored}>", value), stored
    end
  end

  test "a short value with a label is removed only where the label is" do
    text = %q(gate code: 731 and 731 items; "gate code": "731"; Gate\n code\t| 731)
    assert_equal %q(gate code: [TEXT REMOVED] and 731 items; "gate code": "[TEXT REMOVED]"; Gate\n code\t| [TEXT REMOVED]), remove(text, "731", label: "gate code:")
  end

  test "a short code is not cut out of an identifier" do
    assert_equal "id 123456ab", remove("id 123456ab", "123456")
  end

  test "a long run of backslashes does not stall the search" do
    text = "gate" + ("\\" * 50_000) + "x"
    assert_equal text, remove(text, "731", label: "gate code")
  end

  test "a value stored as a JSON number leaves valid JSON behind" do
    line = %({"a":{"n":#{CARD}},"s":"#{CARD}"}\n)
    out = TextRemovals::Spans.replace(line, TextRemovals::Spans.find(line, [ TextRemovals::Needle.new(CARD) ]), json_lines: true)
    assert_equal({ "a" => { "n" => "[TEXT REMOVED]" }, "s" => "[TEXT REMOVED]" }, JSON.parse(out))
    assert out.end_with?("\n")
  end

  test "a thinking block whose text changed is dropped whole, because its signature carries the original" do
    content = [ { type: "thinking", thinking: "use #{CARD}", signature: "sig" }, { type: "thinking", thinking: "ok", signature: "keep" }, { type: "text", text: "done" } ]
    line = JSON.generate(type: "assistant", message: { content: content }) + "\n"
    out = JSON.parse(TextRemovals::Spans.replace(line, TextRemovals::Spans.find(line, [ TextRemovals::Needle.new(CARD) ]), json_lines: true))
    assert_equal [ { "type" => "text", "text" => "[TEXT REMOVED]" }, content[1].stringify_keys, content[2].stringify_keys ], out["message"]["content"]
  end
end
