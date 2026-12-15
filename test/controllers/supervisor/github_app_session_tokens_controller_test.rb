require "test_helper"

module Supervisor
  class GithubAppSessionTokensControllerTest < ActionDispatch::IntegrationTest
    setup do
      @row = GithubAppSessionToken.create!(session_id: sessions(:running).id, repository: "tadasant/zimmer",
                                           repository_scope: "repository", installation_id: 42,
                                           token_fingerprint: "a" * 64, expires_at: 1.hour.from_now,
                                           last_error: "GitHub answered 500")
    end

    test "index and show render the token's record" do
      get supervisor_github_app_session_tokens_url
      assert_response :success
      assert_match "Repository Scope", response.body, "each token's scope is in the list"
      assert_select "tbody td", text: "repository"

      get supervisor_github_app_session_token_url(@row)
      assert_response :success
      assert_match "tadasant/zimmer", response.body
      assert_match "GitHub answered 500", response.body
    end

    test "the panel is read-only" do
      actions = Rails.application.routes.routes
        .select { |route| route.defaults[:controller] == "supervisor/github_app_session_tokens" }
        .map { |route| route.defaults[:action] }

      assert_equal %w[index show], actions.sort
    end
  end
end
