require "test_helper"

module Supervisor
  class AccountOutagesControllerTest < ActionDispatch::IntegrationTest
    setup do
      @outage = AccountOutage.create!(runtime: "claude_code", kind: AccountOutage::QUOTA,
        started_at: 1.hour.ago, last_parked_at: Time.current)
    end

    test "lists and shows outages" do
      get supervisor_account_outages_url
      assert_response :success
      assert_match "claude_code", response.body

      get supervisor_account_outage_url(@outage)
      assert_response :success
      assert_match "quota", response.body
    end
  end
end
