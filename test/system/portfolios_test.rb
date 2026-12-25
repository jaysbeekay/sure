require "application_system_test_case"

class PortfoliosTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") if cdp?
  end

  # The collapse state is saved with the page's CSRF token and nothing is
  # saved without one, and the test environment renders none unless forgery
  # protection is on.
  test "collapsing a section saves it under the portfolio keys, not the Reports ones" do
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    visit portfolio_path
    record_saved_section_order

    find("section[data-section-key='accounts'] summary").click

    assert_selector "section[data-section-key='accounts'] details:not([open])"
    assert_selector "html[data-order-saved='200']"
    assert_equal true, @user.reload.preferences.dig("portfolio_collapsed_sections", "accounts")
    assert_nil @user.preferences["reports_collapsed_sections"]
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  test "picking an account narrows the page and keeps the choice in the address bar" do
    investment = accounts(:investment)
    crypto_card = "#portfolio-accounts a[href='#{account_path(accounts(:crypto), tab: "holdings")}']"
    visit portfolio_path
    assert_selector crypto_card

    find("button[aria-label='#{I18n.t("portfolios.account_filter.aria_label", account: I18n.t("portfolios.account_filter.all"))}']").click
    find("a[role=menuitemradio]", text: investment.name).click

    assert_no_selector crypto_card
    assert_selector "#portfolio-accounts a[href='#{account_path(investment, tab: "holdings")}']"
    assert_current_path portfolio_path(account_id: investment.id)
  end

  test "a holding's toggle reveals and hides its per-account positions" do
    visit portfolio_path

    toggle = find("#portfolio-holdings tr[data-portfolio-holding='AAPL'] button[aria-controls]")
    detail_id = toggle["aria-controls"]
    assert_no_selector "##{detail_id}"

    toggle.click
    assert_selector "##{detail_id} [data-portfolio-positions='AAPL'] a[href^='/holdings/']"
    assert_equal "true", toggle["aria-expanded"]

    toggle.click
    assert_no_selector "##{detail_id}"
    assert_equal "false", toggle["aria-expanded"]
  end

  # The table scrolls sideways in its own region, so an amount pushed past its
  # edge is still in the DOM: the assertion is on where it is drawn.
  test "an income row's toggle reveals its payments on a phone, amounts in view" do
    payer = Security.create!(ticker: "TSTINC", name: "Test Income Fund")
    account = accounts(:investment)
    account.balances.find_or_create_by!(date: Date.current, currency: "USD") { |balance| balance.balance = 1_000 }
    account.entries.create!(
      name: "Dividend", date: Date.current, amount: -12, currency: "USD",
      entryable: Trade.new(security: payer, qty: 0, price: 0, currency: "USD", investment_activity_label: "Dividend")
    )
    page.current_window.resize_to(390, 844)
    visit portfolio_path

    toggle = find("tr[data-portfolio-income-security='TSTINC'] button[aria-controls]")
    assert_no_selector "tr[data-portfolio-income-payment]"

    toggle.click
    assert_selector "##{toggle["aria-controls"]} tr[data-portfolio-income-payment]", text: "$12.00"
    assert_equal "true", toggle["aria-expanded"]
    region = find("#portfolio-income-securities > [role='region']")
    assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", region),
           "the payments' amounts are past the edge of the table"
    assert_selector "[data-portfolio-income-narrow]"
  end

  test "an expected payment's date and amount are both in view on a phone" do
    payer = Security.create!(ticker: "TSTINC", name: "Test Income Fund")
    account = accounts(:investment)
    Holding.create!(account: account, security: payer, date: Date.current, qty: 10, price: 10, amount: 100, currency: "USD")
    4.times do |quarters|
      account.entries.create!(
        name: "Dividend", date: (Date.current - 20) << (3 * quarters), amount: -12, currency: "USD",
        entryable: Trade.new(security: payer, qty: 0, price: 0, currency: "USD", investment_activity_label: "Dividend")
      )
    end
    page.current_window.resize_to(390, 844)
    visit portfolio_path

    expected = I18n.t("portfolios.income.calendar.around", date: I18n.l((Date.current - 20) >> 3, format: :long))
    assert_selector "tr[data-portfolio-income-expected='TSTINC'] th", text: expected
    region = find("#portfolio-income-calendar [role='region']")
    assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", region),
           "the last payment is past the edge of the table"
  end

  test "a holdings column header sorts the table and flips on a second click" do
    # Name and ticker order disagree ("Aardvark" before "Apple", ZZZ
    # after AAPL), so a name sort that compared tickers would fail.
    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "ZZZ", name: "Aardvark"),
                    date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    visit portfolio_path

    find("#portfolio-holdings th a[href*='sort=name']").click
    assert_selector "#portfolio-holdings th[aria-sort='ascending'] a[href*='sort=name']"
    assert_equal %w[ZZZ AAPL], all("#portfolio-holdings tr[data-portfolio-holding]").map { |row| row["data-portfolio-holding"] }

    find("#portfolio-holdings th a[href*='sort=name']").click
    assert_selector "#portfolio-holdings th[aria-sort='descending'] a[href*='sort=name']"
    assert_equal %w[AAPL ZZZ], all("#portfolio-holdings tr[data-portfolio-holding]").map { |row| row["data-portfolio-holding"] }
  end

  # A name that is clipped still sits in the DOM, so the assertion is on the
  # rendered box: nothing of the name hidden, and the table no wider than its
  # scroll region. With both sidebars closed the table fits its region, so an
  # overflow can only come from the name; the second name is too long for one
  # line and must wrap.
  test "a long security name shows in full without widening the holdings table" do
    @user.update_columns(show_sidebar: false, show_ai_sidebar: false)
    names = {
      "VTI" => "Vanguard Total Stock Market ETF",
      "VTIAX" => "Vanguard Total International Stock Index Fund Admiral Shares Accumulating Class Units Hedged To The Australian Dollar"
    }
    names.each do |ticker, name|
      Holding.create!(account: accounts(:investment), security: Security.create!(ticker: ticker, name: name),
                      date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    visit portfolio_path

    names.each do |ticker, name|
      shown = find("#portfolio-holdings tr[data-portfolio-holding='#{ticker}'] p", exact_text: name)
      assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", shown),
             "#{ticker}'s name is clipped"
    end
    region = find("#portfolio-holdings [role='region']")
    assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", region),
           "the holdings table overflows its scroll region"
  end

  # A pick re-renders the sections frame with the new period: the picker's own
  # label is inside the frame, so it changes only if the frame was replaced.
  test "picking a period re-renders the sections for that period" do
    @user.update!(default_period: "last_30_days")
    visit portfolio_path

    find("button[aria-label='#{I18n.t("UI.period_picker.aria_label", period: "30D")}']").click
    click_link "5Y"

    assert_selector "button[aria-label='#{I18n.t("UI.period_picker.aria_label", period: "5Y")}']"
    assert_selector "turbo-frame#portfolio_sections section[data-section-key='kpis']"
    assert_selector "turbo-frame#portfolio_sections section[data-section-key='value_chart']"
    assert_equal "last_5_years", @user.reload.default_period
  end

  # The index chart reuses the time-series chart controller as it is: the
  # levels are plain numbers, not Money, and the controller must still draw
  # them as a line.
  # The tooltip's arrow compares each point's level with the one before. The
  # levels are plain numbers, not Money, so a comparison that reads `.amount`
  # sees nothing and draws the flat icon on every point of a rising line.
  test "the index chart's tooltip shows a rising level as a rise" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("101") ],
      [ 1.day.ago.to_date, BigDecimal("102") ],
      [ Date.current, BigDecimal("103") ]
    ])

    visit portfolio_path
    find("#portfolioIndexChart svg").hover

    within("#portfolioIndexChart") do
      assert_selector ".lucide-arrow-up-right", visible: :all
      assert_no_selector ".lucide-minus", visible: :all
    end
  end

  test "the index chart draws its levels as a line" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("100") ],
      [ 1.day.ago.to_date, BigDecimal("104.5") ],
      [ Date.current, BigDecimal("102.25") ]
    ])

    visit portfolio_path

    assert_selector "#portfolioIndexChart svg path[d]"
  end

  # The whole loop an admin follows: no rate, so a prompt in place of the two
  # cards; the prompt's link to Preferences; a rate entered there saves on
  # change; back on the page the cards are shown and the prompt is gone.
  test "setting a risk-free rate from the prompt shows Sharpe and Sortino" do
    visit portfolio_path

    within("#portfolio-performance") do
      assert_no_text I18n.t("portfolios.performance.sharpe")
      click_link I18n.t("portfolios.performance.risk_free_rate_link")
    end

    assert_current_path settings_preferences_path
    fill_in I18n.t("settings.preferences.show.risk_free_rate_percent"), with: "4.25"
    find("body").click
    assert_selector "input[name='user[family_attributes][risk_free_rate_percent]'][value='4.25']"
    assert_equal BigDecimal("4.25"), @user.family.reload.risk_free_rate_percent

    visit portfolio_path

    within("#portfolio-performance") do
      assert_text I18n.t("portfolios.performance.sharpe")
      assert_text I18n.t("portfolios.performance.sortino")
      assert_no_selector "#portfolio-risk-free-rate-prompt"
    end
  end

  # <main> scrolls on the y axis, which makes its overflow-x auto too, so one
  # row wider than a phone pans the whole page sideways.
  test "portfolio page does not scroll sideways on a phone" do
    emulate_phone
    visit portfolio_path
    assert_equal 390, page.evaluate_script("window.innerWidth")
    strip = find("#portfolio-allocation [role='group']")

    assert_operator page.evaluate_script("document.getElementById('main').scrollWidth"), :<=,
                    page.evaluate_script("document.getElementById('main').clientWidth")

    kind = within(strip) { find("a", text: I18n.t("portfolios.allocation.groupings.kind")) }
    swipe_to_end_of(kind)
    rect = box(kind)

    assert_operator rect["width"], :>, 0
    assert_operator rect["left"], :>=, 0
    assert_operator rect["right"], :<=, 390
    assert_equal 0, page.evaluate_script("document.getElementById('main').scrollLeft"),
                 "reaching the last grouping should scroll its strip, not the page"
  end

  # The strip sits in the portfolio_sections frame, so picking a grouping
  # re-renders it scrolled back to the start.
  test "a grouping picked on a phone is in view after the strip re-renders" do
    emulate_phone
    visit portfolio_path
    kind = find("#portfolio-allocation [role='group'] a", text: I18n.t("portfolios.allocation.groupings.kind"))
    swipe_to_end_of(kind)
    kind.click

    kind = find("#portfolio-allocation [role='group'] a[aria-current='true']", text: I18n.t("portfolios.allocation.groupings.kind"))
    wait_until { box(kind)["right"] <= 390 && box(kind)["left"] >= 0 }
    rect = box(kind)

    assert_operator rect["width"], :>, 0
    assert_operator rect["left"], :>=, 0
    assert_operator rect["right"], :<=, 390
  end

  test "the allocation groupings stay on one row on a desktop" do
    # With both sidebars open a 1280px window leaves the page about 420px,
    # which is the phone case again.
    @user.update_columns(show_sidebar: false, show_ai_sidebar: false)
    page.current_window.resize_to(1280, 900)
    visit portfolio_path
    strip = find("#portfolio-allocation [role='group']")
    segments = within(strip) { all("a", count: InvestmentStatement::ALLOCATION_GROUPINGS.size) }

    rects = segments.map { |segment| box(segment) }
    assert rects.all? { |rect| rect["width"] > 0 }
    assert_equal 1, rects.map { |rect| rect["top"].round }.uniq.size
    assert_operator page.evaluate_script("arguments[0].scrollWidth", strip), :<=,
                    page.evaluate_script("arguments[0].clientWidth", strip)
  end

  private

    def cdp?
      page.driver.browser.respond_to?(:execute_cdp)
    end

    # Chrome will not size a window below 500px; emulate a phone's width.
    def emulate_phone
      skip "needs Chrome DevTools device emulation" unless cdp?
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride",
                                      width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
    end

    def box(element)
      page.evaluate_script("arguments[0].getBoundingClientRect().toJSON()", element)
    end

    # Scrolls the box that clips the element to its far end, as a swipe
    # would. A clipping box that cannot scroll leaves the element unreachable.
    def swipe_to_end_of(element)
      overflow = page.evaluate_script(<<~JS, element)
        (() => {
          let box = arguments[0].parentElement;
          while (box && box.scrollWidth <= box.clientWidth) box = box.parentElement;
          if (!box) return null;
          box.scrollLeft = box.scrollWidth;
          return getComputedStyle(box).overflowX;
        })()
      JS
      assert_includes %w[auto scroll], overflow, "the strip should scroll so its last grouping can be reached"
    end
end
