require "application_system_test_case"

class InsightsTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") if page.driver.browser.respond_to?(:execute_cdp)
  end

  # <main> scrolls on the y axis, which makes its overflow-x auto too, so a
  # header wider than a phone pans the whole page sideways.
  # At 390 the two buttons fit on one row once the header wraps; at 320 they
  # must wrap as well.
  test "insights header fits a phone" do
    skip "needs Chrome DevTools device emulation" unless page.driver.browser.respond_to?(:execute_cdp)

    [ 390, 320 ].each do |width|
      # Chrome will not size a window below 500px; emulate a phone's width.
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride",
                                      width: width, height: 844, deviceScaleFactor: 1, mobile: true)
      visit insights_path
      assert_equal width, page.evaluate_script("window.innerWidth")

      header_actions.each do |action|
        rect = box(action)
        assert_operator rect["width"], :>, 0
        assert_operator rect["right"], :<=, width, "a header button runs past a #{width}px screen"
      end
    end

    # The 320 pass checks the header buttons only: the insight cards below are
    # outside this header.
    page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride",
                                    width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
    visit insights_path
    assert_operator page.evaluate_script("document.getElementById('main').scrollWidth"), :<=,
                    page.evaluate_script("document.getElementById('main').clientWidth")
  end

  test "insights header keeps its buttons on the title row on a desktop" do
    # With both sidebars open a 1280px window leaves the page about 420px,
    # which is the phone case again.
    @user.update_columns(show_sidebar: false, show_ai_sidebar: false)
    page.current_window.resize_to(1280, 900)
    visit insights_path
    title = box(find("header h1", text: I18n.t("insights.index.title")))

    header_actions.each do |action|
      rect = box(action)
      assert_operator rect["width"], :>, 0
      assert_operator rect["top"], :<, title["bottom"], "the header buttons should sit beside the title, not under it"
    end
  end

  private

    def header_actions
      within("header") do
        [ find("a", text: I18n.t("insights.index.spending_narrative")),
          find("#insights-refresh button", text: I18n.t("insights.index.refresh")) ]
      end
    end

    def box(element)
      page.evaluate_script("arguments[0].getBoundingClientRect().toJSON()", element)
    end
end
