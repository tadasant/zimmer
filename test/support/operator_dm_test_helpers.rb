# frozen_string_literal: true

# Push off, and Slack standing in for the real one. Nothing here reaches a person.
module OperatorDmTestHelpers
  OPERATOR_SLACK_ID = "UTESTOPERATOR"
  DM_CHANNEL = "DTESTCHANNEL"

  def turn_push_off = AppSetting.editable.update!(push_notifications_enabled: false)

  def set_up_operator
    @operator = User.find_or_create_by!(key: User.admin_key) { |user| user.display_name = "Tadas" }
    @operator.update!(slack_user_ids: [ OPERATOR_SLACK_ID, "USECONDID" ])
    SlackService.stubs(:configured?).returns(true)
    SlackService.stubs(:open_dm).with(OPERATOR_SLACK_ID).returns(DM_CHANNEL)
    @posts = []
    SlackService.stubs(:post_message).with { |**post| @posts << post }.returns({ "ok" => true })
  end
end
