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

    # The fallback replaced the account's entry, so Back keeps climbing the
    # trail instead of returning to the account.
    find(BACK).click
    assert_current_path root_path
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
