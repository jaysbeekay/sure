require "test_helper"

# The sections the page leaves to load on their own.
class PortfoliosDeferredSectionsTest < ActionDispatch::IntegrationTest
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    @accounts = Array.new(2) do |i|
      create_portfolio_account(family: @user.family, name: "Broker #{i}").tap do |account|
        account.update!(owner: @user)
        [ 40, 20, 0 ].each { |days| lay_balance account: account, date: days.days.ago.to_date, opening: 1_000, closing: 1_000 }
      end
    end
  end

  test "the page leaves the comparison and the income to frames that load when seen" do
    Portfolio::SectionRegistry.any_instance.expects(:comparison_section).never
    Portfolio::SectionRegistry.any_instance.expects(:income_section).never

    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_equal %w[comparison income], frames.keys
    frames.each_value { |frame| assert_equal "lazy", frame["loading"] }
    assert_select "#portfolio-comparison, #portfolio-income", count: 0
  end

  test "each frame gets its section for the page's period and account" do
    get portfolio_path(start_date: "2026-08-01", end_date: "2026-08-31", account_id: @accounts.first.id)
    query = Rack::Utils.parse_query(URI(frames.fetch("income")["src"]).query)
    assert_equal({ "start_date" => "2026-08-01", "end_date" => "2026-08-31", "account_id" => @accounts.first.id }, query)

    get portfolio_path(period: "last_30_days")
    frames.each do |key, frame|
      get frame["src"], headers: { "Turbo-Frame" => frame["id"] }
      assert_response :success
      assert_select "turbo-frame##{frame["id"]} #portfolio-#{key}", count: 1
    end
  end

  # A frame can load after the user picked another period in a second tab.
  test "loading a frame does not change the user's default period" do
    get portfolio_path(period: "last_90_days")
    sources = frames.values.map { |frame| frame["src"] }
    @user.update!(default_period: "last_7_days")

    sources.each { |src| get src }

    assert_equal "last_7_days", @user.reload.default_period
  end

  test "a frame asks for its section in the language of the page" do
    get portfolio_path(period: "last_30_days", locale: "de")

    frames.each_value { |frame| assert_equal "de", Rack::Utils.parse_query(URI(frame["src"]).query)["locale"] }
  end

  test "a section the page does not defer is not found" do
    %w[kpis holdings unknown].each do |key|
      get section_portfolio_path(key: key)
      assert_response :not_found, key
    end
  end

  # The page falls back to every account, and says so in its filter. A section
  # arriving on its own would show their figures under the one account's name.
  test "a section for an account that can no longer be shown is not found" do
    account = @accounts.first
    get section_portfolio_path(key: "income", account_id: account.id)
    assert_response :success

    account.update!(exclude_from_reports: true)

    get section_portfolio_path(key: "income", account_id: account.id)
    assert_response :not_found
  end

  test "a section is preview-gated like the page" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get section_portfolio_path(key: "income")

    assert_redirected_to root_path
  end

  private
    def frames
      css_select("[data-section-key] turbo-frame").to_h { |frame| [ frame["id"].delete_prefix("portfolio_section_"), frame ] }
    end
end
