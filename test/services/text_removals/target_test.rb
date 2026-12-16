# frozen_string_literal: true

require "test_helper"

class TextRemovals::TargetTest < ActiveSupport::TestCase
  Document = TextRemovals::Documents::Document

  def found(target, text, key: "transcript")
    document = Document.new(key: key, label: "x", json: :lines, loaded: text)
    target.discover(1, document).map { |needle| [ needle.instance_variable_get(:@value), needle.label ] }
  end

  test "payment cards: the published test numbers of each network, in the ways they are written" do
    cards = [ "4111 1111 1111 1111", "5555-5555-5555-4444", "371449635398431", "3782 822463 10005", "6011111111111117", "30569309025904" ]
    assert_equal cards, found(TextRemovals::Target.pattern("payment_card"), cards.join(" 04/28, ")).map(&:first)
  end

  test "payment cards: not a timestamp, a failed check digit, a decimal or an id" do
    text = "1797395724123 4111111111111112 0.4111111111111111 clones/zimmer-main-1797395724-1323 toolu_4111111111111111 a4111111111111111f 1234 5678 9012 3456"
    assert_empty found(TextRemovals::Target.pattern("payment_card"), text)
  end

  test "social security numbers need their separators" do
    assert_equal [ "219-09-9999", "123 45 6789" ], found(TextRemovals::Target.pattern("us_ssn"), "219-09-9999 219 09 9999 123 45 6789 219099999 000-12-3456 2190-09-9999").map(&:first)
  end

  test "what follows a label: short values keep the label, distinctive ones do not need it" do
    text = %({"t":"Locker pin: 4821, member no: 99881234567 ok"}\n)
    assert_equal [ [ "4821", "Locker pin: " ] ], found(TextRemovals::Target.after("locker pin"), text)
    assert_equal [ [ "99881234567", nil ] ], found(TextRemovals::Target.after("member no"), text)
    assert_equal [ [ "4821, member no: 99881234567 ok", nil ] ], found(TextRemovals::Target.after("locker pin", take: "line"), text)
  end

  test "a line narrows where the value is read from" do
    text = "pin: 111\npin: 222\npin: 333\n"
    assert_equal [ "222" ], found(TextRemovals::Target.after("pin", line: [ 1, 1 ]), text).map(&:first)
    assert_empty found(TextRemovals::Target.after("pin", line: [ 2, 1 ]), text)
    assert_empty found(TextRemovals::Target.after("pin", line: [ 1, 9 ]), text)
  end

  test "a word keeps its own punctuation, and stops where the sentence goes on" do
    word = ->(text) { found(TextRemovals::Target.after("pass", take: "word"), text).map(&:first) }
    assert_equal [ "a,b;c.d" ], word.call("pass: a,b;c.d, then")
    assert_equal [ '#$!zz' ], word.call('pass: #$!zz')
    assert_equal [ "zz9" ], word.call(%({"pass":"zz9"}))
  end

  test "text that was already removed is not found again" do
    %w[word line].each { |take| assert_empty found(TextRemovals::Target.after("pass", take: take), "pass: [TEXT REMOVED]") }
  end

  test "refusals" do
    assert TextRemovals::Target.value("731").too_short?
    { -> { TextRemovals::Target.events("101") } => /SESSION:EVENT/, -> { TextRemovals::Target.events("101:5-900") } => /range/, -> { TextRemovals::Target.events("0:5") } => /no session/, -> { TextRemovals::Target.value(" - ") } => /nothing to remove/,
      -> { TextRemovals::Target.after("card 4111 1111 1111 1111") } => /contains the value/, -> { TextRemovals::Target.after("::") } => /one word/,
      -> { TextRemovals::Target.pattern("x") } => /unknown pattern/ }.each do |call, message|
      assert_match message, assert_raises(TextRemovals::Error, &call).message
    end
  end

  test "the description never repeats what was typed" do
    assert_equal "A typed value, after a label", TextRemovals::Target.value("731", after: "gate code").to_s
    assert_no_match(/gate/, TextRemovals::Target.after("gate code", line: [ 4, 2 ]).to_s)
  end
end
