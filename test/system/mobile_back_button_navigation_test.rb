require "application_system_test_case"

# The phone top bar's Back arrow goes back through the app's own history when
# there is some, and otherwise follows its link to the parent breadcrumb.
class MobileBackButtonNavigationTest < ApplicationSystemTestCase
  BACK = "nav.lg\\:hidden a[data-controller='history-back']".freeze

  setup do
    sign_in users(:family_admin)
    @account = accounts(:depository)
  end

  test "Back returns to the page the account was opened from" do
    phone_size
    visit transactions_path
    assert_no_selector BACK

    # A Turbo visit, as a tap on an in-app link makes.
    page.execute_script("Turbo.visit(#{account_path(@account).to_json})")
    assert_selector "main h2", text: @account.name

    find(BACK).click
    assert_current_path transactions_path
    assert_no_selector BACK
  end

  test "Back on a cold-opened page goes to its parent breadcrumb" do
    phone_size
    visit account_path(@account)
    assert_selector "main h2", text: @account.name

    find(BACK).click
    assert_current_path accounts_path
  end

  # Goal > Goals > Plan, all in the application layout. Following the fallback
  # replaces the cold-opened entry, so Back on the goals list keeps climbing
  # to Plan instead of returning to the goal.
  test "Back from a cold-opened page keeps climbing the trail" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    phone_size
    visit goal_path(goals(:vacation_italy))
    assert_selector BACK

    find(BACK).click
    assert_current_path goals_path

    find(BACK).click
    assert_current_path plan_path
  end

  test "desktop shows no Back arrow" do
    visit account_path(@account)
    assert_selector "main h2", text: @account.name

    assert_no_selector BACK
  end

  private
    def phone_size
      page.driver.browser.manage.window.resize_to(390, 844)
    end
end
