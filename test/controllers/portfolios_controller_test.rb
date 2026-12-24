require "test_helper"

class PortfoliosControllerTest < ActionDispatch::IntegrationTest
  include SqlQueryCapture
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    enable_preview(@user)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access to the dashboard" do
    disable_preview(@user)

    get portfolio_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  # The class-level gate covers every action, so the one endpoint that writes
  # cannot save preferences for a page its caller is not allowed to see.
  test "preference writes are preview-gated like the page" do
    disable_preview(@user)

    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts] } },
      as: :json

    assert_redirected_to root_path
    assert_nil @user.reload.preferences["portfolio_section_order"]
  end

  test "a request the gate turns away does not save its period as the user's default" do
    disable_preview(@user)
    @user.update!(default_period: "last_30_days")

    get portfolio_path(period: "last_5_years")

    assert_redirected_to root_path
    assert_equal "last_30_days", @user.reload.default_period
  end

  test "a preview user's period pick is still saved as their default" do
    @user.update!(default_period: "last_30_days")

    get portfolio_path(period: "last_365_days")

    assert_response :success
    assert_equal "last_365_days", @user.reload.default_period
  end

  # The KPI row reads the family's income totals. Those used a ::boolean cast
  # on provider pending flags, so one flag PostgreSQL cannot parse raised out
  # of the aggregation and took the whole page down with it.
  test "the hub renders when an income entry carries a non-boolean pending flag" do
    accounts(:investment).entries.create!(
      name: "Dividend", date: Date.current, amount: -12, currency: "USD",
      entryable: Transaction.new(investment_activity_label: "Dividend", extra: { "plaid" => { "pending" => "maybe" } })
    )

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "kpis", count: 1
  end

  # The rendered Value header is what a user clicks: a custom range rides
  # along, since it lives only in the request; a named period does not,
  # since Periodable saves it as the user's default and the page shows that.
  test "the holdings Value header keeps a custom range and leaves a named period out" do
    @user.update!(default_period: "last_30_days")

    get portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30")
    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    query = Rack::Utils.parse_query(URI(value_href).query)
    assert_equal({ "start_date" => "2026-01-01", "end_date" => "2026-06-30", "sort" => "value" }, query.except("dir"))

    get portfolio_path(period: "last_90_days")
    assert_equal "last_90_days", @user.reload.default_period, "the named period must be saved for the link to leave it out"
    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    query = Rack::Utils.parse_query(URI(value_href).query)
    assert_equal({ "sort" => "value" }, query.except("dir"))
  end

  # The fixture family holds AAPL in accounts(:investment), so both sections
  # have something to show.
  test "renders the hub, its turbo frame and every section the family has data for" do
    get portfolio_path

    assert_response :success
    assert_select "h1", text: I18n.t("portfolios.show.title")
    assert_select "turbo-frame#portfolio_sections"

    # The fixture family holds AAPL in accounts(:investment), so every
    # section has something to show. Data quality stays hidden: AAPL is priced
    # today and the keyless securities fallback gives it a provider, so there
    # is nothing to fix.
    %w[kpis value_chart holdings accounts allocation].each do |key|
      assert_select "[data-section-key=?]", key, count: 1
    end
  end

  test "the period picker reflects the requested period" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    # DS::MenuItem marks the current row with role=menuitemradio + aria-checked
    # (not aria-current), so that is what the picker's selection looks like.
    assert_select "a[href=?][aria-checked=?]", portfolio_path(period: "last_5_years"), "true"
    assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "5Y")
    assert_equal "last_5_years", @user.reload.default_period
  end

  # The pickers share the heading's row rather than taking one of their own
  # between the heading and the first section, and that row is the frame's
  # first child so the first section follows it.
  test "the period picker shares the heading's row, directly above the sections" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    assert_select "turbo-frame#portfolio_sections > div:first-child > header h1",
      text: I18n.t("portfolios.show.title")
    assert_select "turbo-frame#portfolio_sections > div:first-child > header + div [data-controller='DS--menu']" do
      assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "5Y")
    end
    assert_select "turbo-frame#portfolio_sections > div:first-child + div[role=list]"
  end

  # Each picker link re-renders the frame, and the frame sends every other
  # link inside it (an account card, say) to the whole page.
  test "the picker links target the sections frame, and the frame breaks out for everything else" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    assert_select "turbo-frame#portfolio_sections[target=_top]"
    assert_select "a[href=?][data-turbo-frame=?]", portfolio_path(period: "last_30_days"), "portfolio_sections"
  end

  # A period pick keeps the holdings table's sort, so picking a period does
  # not reset the order the user chose.
  test "the picker links carry the holdings sort" do
    get portfolio_path(period: "last_5_years", sort: "name", dir: "asc")

    assert_response :success
    assert_select "a[href=?][data-turbo-frame=?]", portfolio_path(dir: "asc", period: "last_30_days", sort: "name"), "portfolio_sections"
  end

  test "an unknown period falls back rather than erroring" do
    get portfolio_path(period: "not_a_period")

    assert_response :success
    assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "30D")
  end

  test "the KPI row prints the statement's own figures" do
    period = Period.last_30_days
    statement = InvestmentStatement.new(@family, user: @user)
    helpers = ApplicationController.helpers

    expected = [
      helpers.format_money(statement.portfolio_value_money),
      helpers.format_money(statement.net_contributions(period: period)),
      helpers.format_money(statement.totals(period: period).total_income)
    ]
    expected << helpers.format_money(statement.day_change.value) if statement.day_change
    expected << helpers.format_money(statement.unrealized_gains_trend.value) if statement.unrealized_gains_trend
    expected << helpers.format_money(statement.period_return_trend(period: period).value) if statement.period_return_trend(period: period)

    get portfolio_path(period: "last_30_days")

    assert_response :success
    expected.each do |amount|
      assert_match amount, response.body, "the KPI row should print #{amount}"
    end
  end

  # An account whose currency has no rate is left out of the period return
  # rather than converted at parity, and the card has to say so: a partial
  # figure that does not announce itself reads as a whole one.
  test "the period return card says how many accounts it left out" do
    hint = I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 2)

    get portfolio_path(period: "last_30_days")
    assert_response :success
    assert_no_match hint, response.body, "the fixture must convert every account, or this proves nothing"

    InvestmentStatement.any_instance.stubs(:period_return_unconvertible_count).returns(2)
    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_select "[data-section-key=kpis] p", text: "#{Period.last_30_days.comparison_label} · #{hint}"
  end

  test "the day change card says how many positions it covers" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("day_change"), "every fixture position must have a previous snapshot, or this proves nothing"

    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    get portfolio_path
    assert_response :success

    # AAPL and HALF in the first account have a previous snapshot; HALF in the
    # second broker does not.
    assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: 2, total: 3), kpi_card_hint("day_change")
  end

  test "the unrealised P&L card says how many positions have no cost basis" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("unrealized_pnl"), "every fixture position must have a cost basis, or this proves nothing"

    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "NOBASIS", name: "Without basis"),
                    date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    # Cash has no cost basis by nature, so it is not a gap.
    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "CASHX", name: "Cash", kind: "cash"),
                    date: Date.current, qty: 5, price: 1, amount: 5, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.unrealized_missing_cost_basis", count: 1), kpi_card_hint("unrealized_pnl")
  end

  test "the value card shows not enough data when no account converts" do
    accounts = InvestmentStatement.new(@family, user: @user).investment_accounts
    assert_nil ExchangeRate.find_by(from_currency: "EUR", to_currency: "USD"), "the premise: EUR has no rate into USD"
    accounts.update_all(currency: "EUR")

    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.no_data"), kpi_card_figure("value")
    assert_includes kpi_card_hint("value"), I18n.t("portfolios.kpi_row.unconvertible_accounts", count: accounts.size)
  end

  test "the value card says how many accounts it left out" do
    get portfolio_path
    assert_response :success
    value = kpi_card_figure("value")
    as_of = I18n.t("portfolios.kpi_row.as_of", date: I18n.l(Date.current, format: :long))
    assert_equal as_of, kpi_card_hint("value")

    @family.accounts.create!(name: "Euro broker", balance: 500, currency: "EUR", accountable: Investment.new, owner: @user)
    get portfolio_path
    assert_response :success

    assert_equal value, kpi_card_figure("value"), "the convertible accounts' value must stand"
    assert_equal "#{as_of} · #{I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 1)}", kpi_card_hint("value")
  end

  test "the value card still prints a genuine zero" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.update_all(balance: 0)

    get portfolio_path
    assert_response :success

    assert_equal ApplicationController.helpers.format_money(Money.new(0, @family.currency)), kpi_card_figure("value")
  end

  test "the value chart shows no data when no account converts" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.each { |account| seed_end_balances(account) }
    get portfolio_path(period: "last_30_days")
    assert_response :success
    assert_select "#portfolioValueChart", 1, "the fixture must chart in USD, or this proves nothing"
    assert_no_match ApplicationController.helpers.format_money(Money.new(0, @family.currency)), css_select("#portfolio-value-chart").first.text

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path(period: "last_30_days")
    assert_response :success

    chart = css_select("#portfolio-value-chart").first
    assert chart, "the value chart section should render"
    assert_no_match ApplicationController.helpers.format_money(Money.new(0, @family.currency)), chart.text
    assert_select "#portfolioValueChart", 0
    assert_includes chart.text, I18n.t("portfolios.value_chart.no_data")
  end

  test "the value chart retains a closed broker's history when the active brokers have no exchange rate" do
    move_investments_to_currency_without_rate("JPY")
    broker = @family.accounts.create!(name: "Former broker", balance: 500, currency: "USD", accountable: Investment.new, owner: @user)
    day = 5.days.ago.to_date
    lay_balance account: broker, date: day, opening: 500, closing: 500
    broker.update!(status: "disabled", disabled_at: day + 2.days)

    get portfolio_path(period: "last_7_days")

    assert_response :success
    chart = css_select("#portfolioValueChart").first
    assert chart
    points = JSON.parse(chart["data-time-series-chart-data-value"]).fetch("values")
    point = points.find { |value| value.fetch("date") == day.iso8601 }
    assert_equal 500, point.fetch("value").fetch("amount").to_d
    assert_equal I18n.t("portfolios.kpi_row.no_data"), kpi_card_figure("value")
  end

  test "the net contributions card counts securities transferred into the portfolio" do
    account = accounts(:investment)
    period = Period.last_7_days
    before = InvestmentStatement.new(@family, user: @user).net_contributions(period: period)
    security_journal account: account, date: 2.days.ago.to_date, qty: 5, price: 100

    get portfolio_path(period: "last_7_days")

    assert_response :success
    assert_equal ApplicationController.helpers.format_money(before + Money.new(500, account.currency)), kpi_card_figure("net_contributions")
  end

  test "the value chart still draws when only some accounts convert" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.each { |account| seed_end_balances(account) }
    yen = @family.accounts.create!(name: "Yen broker", balance: 50_000, currency: "JPY", accountable: Investment.new, owner: @user)
    seed_end_balances(yen)

    get portfolio_path(period: "last_30_days")
    assert_response :success

    assert_select "#portfolioValueChart", 1
    assert_includes kpi_card_hint("value"), I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 1)
    assert_equal kpi_card_figure("value"), css_select("#portfolio-value-chart p").first.text.squish
  end

  test "the day change and unrealised P&L cards show not enough data when no account converts" do
    no_data = I18n.t("portfolios.kpi_row.no_data")
    # A stored cost basis, as a synced broker keeps it, so the unrealised
    # figure does not rest on USD trades the currency move would orphan.
    Holding.where(account: InvestmentStatement.new(@family, user: @user).investment_accounts).update_all(cost_basis: 150)
    get portfolio_path
    assert_response :success
    assert_not_equal no_data, kpi_card_figure("day_change"), "the fixture must have a day change, or this proves nothing"
    assert_not_equal no_data, kpi_card_figure("unrealized_pnl"), "the fixture must have an unrealised P&L, or this proves nothing"

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path
    assert_response :success

    assert_equal no_data, kpi_card_figure("day_change")
    assert_equal no_data, kpi_card_figure("unrealized_pnl")
  end

  test "the value chart says it has no data once when no account converts" do
    no_data = I18n.t("portfolios.value_chart.no_data")
    move_investments_to_currency_without_rate("JPY")

    get portfolio_path(period: "last_30_days")
    assert_response :success

    assert_select "#portfolio-value-chart p", text: no_data, count: 1
  end

  test "the net contributions and income cards show not enough data when no account converts" do
    no_data = I18n.t("portfolios.kpi_row.no_data")
    get portfolio_path
    assert_response :success
    assert_not_equal no_data, kpi_card_figure("net_contributions")
    assert_not_equal no_data, kpi_card_figure("income")

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path
    assert_response :success

    assert_equal no_data, kpi_card_figure("net_contributions")
    assert_equal no_data, kpi_card_figure("income")
  end

  test "the net contributions and income cards still print a genuine zero" do
    Entry.where(account: InvestmentStatement.new(@family, user: @user).investment_accounts).destroy_all

    get portfolio_path
    assert_response :success

    zero = ApplicationController.helpers.format_money(Money.new(0, @family.currency))
    assert_equal zero, kpi_card_figure("net_contributions")
    assert_equal zero, kpi_card_figure("income")
  end

  # A holding in a currency with no rate converts to zero on both legs, so it
  # adds nothing to the day change or the unrealised P&L. The cards have to
  # count it out, or a partial figure reads as a whole one.
  test "the day change card counts out a position whose currency has no rate" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", rate: 1.1, date: Date.current)
    euro_broker = foreign_broker_holding("EUR", ticker: "EURX")

    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("day_change"), "every position converts and has a previous snapshot, so nothing is left out"

    assert_nil ExchangeRate.find_by(from_currency: "JPY", to_currency: "USD"), "the premise: JPY has no rate into USD"
    foreign_broker_holding("JPY", ticker: "YENX")
    get portfolio_path
    assert_response :success

    current = InvestmentStatement.new(@family, user: @user).current_holdings.to_a
    assert_includes current.map(&:account), euro_broker, "the converting foreign position must count, or the negative case proves nothing"
    total = current.size
    assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: total - 1, total: total), kpi_card_hint("day_change")
  end

  test "the unrealised P&L card counts out a position whose currency has no rate" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("unrealized_pnl"), "every fixture position must convert and have a cost basis, or this proves nothing"

    assert_nil ExchangeRate.find_by(from_currency: "JPY", to_currency: "USD"), "the premise: JPY has no rate into USD"
    foreign_broker_holding("JPY", ticker: "YENX", cost_basis: 1_000)
    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.unrealized_unconvertible", count: 1), kpi_card_hint("unrealized_pnl")
  end

  test "the value chart is mounted with the statement's series" do
    seed_investment_balances

    period = Period.last_30_days
    series = InvestmentStatement.new(@family, user: @user).value_series(period: period)
    assert_operator series.values.size, :>=, 2, "fixture setup should produce a chartable series"

    get portfolio_path(period: "last_30_days")

    assert_response :success
    chart = css_select("#portfolioValueChart").first
    assert chart, "the value chart should be mounted"
    data = JSON.parse(chart["data-time-series-chart-data-value"])
    assert_equal series.values.size, data["values"].size
  end

  # The value shown is the series' last point, so the caption dates that
  # point: the end of a past period, not today.
  test "the value chart is dated by its last point, not by today" do
    account = accounts(:investment)
    (0..45).each do |days_ago|
      account.balances.create!(date: days_ago.days.ago.to_date, balance: 10_000 + days_ago, cash_balance: 5_000, currency: "USD")
    end
    period_end = 20.days.ago.to_date
    series = InvestmentStatement.new(@family, user: @user).value_series(period: Period.custom(start_date: 40.days.ago.to_date, end_date: period_end))
    assert_equal period_end, series.values.last&.date, "fixture setup should chart up to the period's end"

    get portfolio_path(start_date: 40.days.ago.to_date.iso8601, end_date: period_end.iso8601)

    assert_response :success
    assert_select "#portfolio-value-chart p", text: I18n.t("portfolios.value_chart.as_of", date: I18n.l(period_end, format: :long))
    assert_select "#portfolio-value-chart p", text: I18n.t("portfolios.value_chart.as_of", date: I18n.l(Date.current, format: :long)), count: 0
  end

  # The chart reads the picked period, not the default one.
  test "the value chart follows the picked period" do
    seed_investment_balances

    get portfolio_path(period: "last_7_days")
    week = JSON.parse(css_select("#portfolioValueChart").first["data-time-series-chart-data-value"])["values"].size
    get portfolio_path(period: "last_30_days")
    month = JSON.parse(css_select("#portfolioValueChart").first["data-time-series-chart-data-value"])["values"].size

    assert_equal InvestmentStatement.new(@family, user: @user).value_series(period: Period.last_7_days).values.size, week
    assert_operator week, :<, month
  end

  # A return is a rate, not an amount. The card takes `money:` and `trend:` as
  # well, and both format with a currency symbol, so the failure this guards
  # against is a 21% return rendering as $0.21 -- plausible-looking, and wrong
  # by two orders of magnitude and a unit.
  test "a return renders as a percentage, not as money" do
    Portfolio::Performance.any_instance.stubs(:time_weighted_return).returns(BigDecimal("0.2134"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-performance" do
      assert_select "p", text: /21\.34%/
    end
    assert_no_match(/\$0\.21/, response.body, "a rate must not be formatted as currency")
  end

  # The money-weighted return is solved per unit of the PERIOD'S SPAN, not as a
  # holding-period figure. Capital that arrives part-way through is therefore
  # expressed over the whole period: money invested for half of a ten-day
  # period and gaining 10% reports about 21% (1.1 ** (10/5) - 1), where TWR
  # reports 10%.
  #
  # The UI must not label that a holding-period return. This
  # is the card copy most likely to produce a "my broker says something
  # different" report, so the wording is pinned rather than left to drift, in
  # both locales -- a German reader gets the same warning or none at all.
  test "the money-weighted card says it is a period figure, in every locale" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    # A fragment, not the whole hint: it carries an apostrophe and an em dash,
    # which render HTML-escaped and would never match the raw string.
    assert_match(/Money-weighted, over the period/, response.body)

    %i[en de].each do |locale|
      label = I18n.t("portfolios.performance.mwr", locale: locale)
      hint = I18n.t("portfolios.performance.mwr_hint", locale: locale)

      assert_match(/period|Zeitraum/i, label,
                   "#{locale} label must say the figure is over the period, not a holding-period return")
      assert_match(/when money was invested|wann Geld angelegt wurde/i, hint,
                   "#{locale} hint must say the figure reflects when money was invested")
    end
  end

  # Flows that change sign more than once can fit more than one rate, and the
  # figure is one of them. Both money-weighted cards say so when the solve
  # flags it, and neither does otherwise.
  test "both money-weighted cards say when the rate may be one of several" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(BigDecimal("0.4"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    note = I18n.t("portfolios.performance.mwr_ambiguous_hint")
    mwr_labels = [ I18n.t("portfolios.performance.mwr"), I18n.t("portfolios.performance.annualized_mwr") ]
    noted_cards = lambda do
      css_select("#portfolio-performance .grid > div").select { |card| card.text.include?(note) }.map { |card| card.at_css("span").text.strip }
    end

    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(false)
    get portfolio_path
    assert_empty noted_cards.call, "an unambiguous rate carries no note"

    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(true)
    get portfolio_path
    assert_equal mwr_labels, noted_cards.call

    %i[en de].each do |locale|
      assert_match(/more than one|mehrere/i, I18n.t("portfolios.performance.mwr_ambiguous_hint", locale: locale), locale)
    end
  end

  # Under a year the annualised figure is withheld and the card reads "no
  # data". The note qualifies a figure, so that card carries none; the period
  # card, which still shows its rate, keeps it.
  test "the annualised money-weighted card notes no figure it withholds" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(true)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    note = I18n.t("portfolios.performance.mwr_ambiguous_hint")

    get portfolio_path

    assert_response :success
    cards = css_select("#portfolio-performance .grid > div").to_h { |card| [ card.at_css("span").text.strip, card.text ] }
    annualized = cards.fetch(I18n.t("portfolios.performance.annualized_mwr"))
    assert_includes annualized, I18n.t("portfolios.performance.annualized_hint")
    assert_not_includes annualized, note
    assert_includes cards.fetch(I18n.t("portfolios.performance.mwr")), note
  end

  # "Left out" is true of the chained TWR and of nothing else on this section. A
  # suppressed day keeps its place in the series: volatility counts it as an
  # observation of zero, and its flows stay in the money-weighted series. Three
  # of the six figures on the card are computed from a day the banner told the
  # reader was omitted, so the wording is pinned in both locales rather than left
  # to drift back.
  test "the suppressed-days banner says a day was counted as zero, in every locale" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([ Date.current ])

    get portfolio_path
    assert_response :success

    assert_match(/counted as a zero return/, response.body)

    %i[en de].each do |locale|
      %i[one other].each do |count|
        line = I18n.t("portfolios.performance.suppressed_days.#{count}", locale: locale)

        assert_match(/zero return|Nullrendite/i, line,
                     "#{locale}.#{count} must say the day was counted as zero")
        assert_no_match(/left out|ausgelassen/i, line,
                        "#{locale}.#{count} must not say the day was omitted: it is still in the series")
      end
    end
  end

  # Every figure may be withheld: a missing rate, too short a history, or a
  # valuation-only scope. The section still renders and says so, where a
  # vanishing section reads as "this page does not do that".
  test "the performance section states that figures are withheld rather than vanishing" do
    Portfolio::Performance.any_instance.stubs(:time_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:annualized_time_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:volatility).returns(nil)
    Portfolio::Performance.any_instance.stubs(:max_drawdown).returns(nil)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(true)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "performance", count: 1
    assert_match I18n.t("portfolios.performance.rate_missing"), response.body
    assert_match I18n.t("portfolios.kpi_row.no_data"), response.body
  end

  # Eight cards of the same shape: distinct figures per card, so a card that
  # printed its neighbour's would show. Six are rates; Sharpe and Sortino are
  # ratios, printed as plain numbers rather than percentages.
  test "each return card prints its own figure" do
    @family.update!(risk_free_rate_percent: 4)
    {
      time_weighted_return: "0.1", annualized_time_weighted_return: "0.2", money_weighted_return: "0.3",
      annualized_money_weighted_return: "0.4", volatility: "0.05", max_drawdown: "0.06",
      sharpe: "1.254", sortino: "-2.5"
    }.each { |method, rate| Portfolio::Performance.any_instance.stubs(method).returns(BigDecimal(rate)) }
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    cards = css_select("#portfolio-performance .grid > div").to_h do |card|
      [ card.at_css("span").text.strip, card.at_css("p").text.strip ]
    end
    expected = { twr: "10.00%", annualized_twr: "20.00%", mwr: "30.00%", annualized_mwr: "40.00%",
                 volatility: "5.00%", max_drawdown: "6.00%", sharpe: "1.25", sortino: "-2.50" }
    assert_equal expected.transform_keys { |key| I18n.t("portfolios.performance.#{key}") }, cards
    assert_select "#portfolio-risk-free-rate-prompt", count: 0
  end

  # Volatility counts a day with nothing held as a zero return and the two
  # ratios leave it out, so both cards say so, and so does the banner that
  # counts such days -- but only while the ratios are on the page.
  test "the section says sharpe and sortino leave out days with nothing held" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([ Date.current ])
    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(false)
    Portfolio::Performance.any_instance.stubs(:sharpe).returns(nil)
    Portfolio::Performance.any_instance.stubs(:sortino).returns(nil)
    banner_note = I18n.t("portfolios.performance.suppressed_days_ratios")
    @family.update!(risk_free_rate_percent: 4)

    get portfolio_path
    assert_response :success
    assert_not_includes response.body, banner_note, "no ratio is shown"

    Portfolio::Performance.any_instance.stubs(:sharpe).returns(BigDecimal("0.36"))
    get portfolio_path
    assert_includes response.body, banner_note

    hints = css_select("#portfolio-performance .grid > div").to_h { |card| [ card.at_css("span").text.strip, card.text ] }
    [ :sharpe, :sortino ].each do |key|
      hint = hints.fetch(I18n.t("portfolios.performance.#{key}"))
      assert_includes hint, "Days with nothing held are left out."
      assert_not_includes hint, "zero return"
    end
  end

  # With an account whose flows are unknown the ratios are withheld, and the
  # cards say why rather than reading as an ordinary missing figure. Both
  # sides from the same page.
  test "the sharpe and sortino cards say why they are withheld when flows are unknown" do
    @family.update!(risk_free_rate_percent: 4)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    why = I18n.t("portfolios.performance.risk_adjusted_flows_unknown")
    card_text = -> { css_select("#portfolio-performance .grid > div").select { |card| card.at_css("span").text.strip == I18n.t("portfolios.performance.sharpe") }.map(&:text).join }

    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(true)
    get portfolio_path
    assert_response :success
    assert_includes card_text.call, why

    # Flows not yet known, but no account valued by hand: no reason given.
    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(false)
    Portfolio::Performance.any_instance.stubs(:valuation_tracked_in_scope?).returns(false)
    get portfolio_path
    assert_response :success
    assert_includes card_text.call, I18n.t("portfolios.performance.sharpe_hint")
    assert_not_includes card_text.call, why
  end

  # Until the family sets a rate there is nothing to measure against: the two
  # cards are not shown, and a prompt says where to set one. Only an admin can
  # set it, so only an admin is linked to the setting.
  test "sharpe and sortino are replaced by a prompt until a risk-free rate is set" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_equal 6, labels.size
    assert_not_includes labels, I18n.t("portfolios.performance.sharpe")
    assert_not_includes labels, I18n.t("portfolios.performance.sortino")
    assert_select "#portfolio-risk-free-rate-prompt", text: /#{Regexp.escape(I18n.t("portfolios.performance.risk_free_rate_prompt"))}/
    assert_select "#portfolio-risk-free-rate-prompt a[href=?]", settings_preferences_path

    member = users(:family_member)
    enable_preview(member)
    accounts(:investment).share_with!(member, permission: "read_only", include_in_finances: true)
    sign_in member
    get portfolio_path

    assert_response :success
    assert_select "#portfolio-risk-free-rate-prompt", text: /#{Regexp.escape(I18n.t("portfolios.performance.risk_free_rate_prompt_member"))}/
    assert_select "#portfolio-risk-free-rate-prompt a", count: 0
  end

  # A time-weighted return removes external flows by definition. With any
  # valuation-tracked account in the scope its deposits are unknown and chain
  # as return, so the cards and the chart caption must not claim they were
  # removed. Asserted both ways from the same page, so a label that never
  # changes fails one side.
  test "the return cards and index caption say time-weighted only when every account's flows are known" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 1.day.ago.to_date, BigDecimal("100") ], [ Date.current, BigDecimal("150") ]
    ])
    removed = /effect of (your contributions|money you paid in or took out) removed/

    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(true)
    get portfolio_path
    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_includes labels, I18n.t("portfolios.performance.twr")
    assert_includes labels, I18n.t("portfolios.performance.annualized_twr")
    assert_select "#portfolio-index-chart p", text: I18n.t("portfolios.index_chart.explainer")
    assert_match removed, response.body

    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(false)
    get portfolio_path
    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_includes labels, I18n.t("portfolios.performance.value_return")
    assert_includes labels, I18n.t("portfolios.performance.annualized_value_return")
    assert_not_includes labels, I18n.t("portfolios.performance.twr")
    assert_not_includes labels, I18n.t("portfolios.performance.annualized_twr")
    assert_select "#portfolio-index-chart p", text: I18n.t("portfolios.index_chart.explainer_value_return")
    assert_no_match removed, response.body, "nothing on the page may say deposits were removed"
    assert_match(/not removed/, response.body)
  end

  # The same claim, in both locales: the value-return copy says the flows are
  # NOT removed, and never that they were.
  test "the value-return copy says deposits are not removed, in every locale" do
    %i[en de].each do |locale|
      [
        I18n.t("portfolios.performance.value_return_hint", locale: locale),
        I18n.t("portfolios.index_chart.explainer_value_return", locale: locale)
      ].each do |copy|
        assert_match(/not removed|nicht herausgerechnet/i, copy, "#{locale}: #{copy}")
        assert_no_match(/time-weighted|zeitgewichtet/i, copy, "#{locale}: #{copy}")
      end
      assert_no_match(/time-weighted|zeitgewichtet/i, I18n.t("portfolios.performance.value_return", locale: locale))
      assert_no_match(/time-weighted|zeitgewichtet/i, I18n.t("portfolios.performance.annualized_value_return", locale: locale))
    end
  end

  # The index chart is mounted with the levels the registry built, and only
  # when there is a line to draw.
  test "the index chart is mounted with the rebased levels" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("100") ],
      [ 1.day.ago.to_date, BigDecimal("104.5") ],
      [ Date.current, BigDecimal("102.25") ]
    ])

    get portfolio_path

    assert_response :success
    chart = css_select("#portfolioIndexChart").first
    assert chart, "the index chart should be mounted"
    values = JSON.parse(chart["data-time-series-chart-data-value"])["values"]
    assert_equal [ "100.0", "100.0", "104.5", "102.25" ], values.map { |v| v["value"].to_s }, "the base of 100, then the levels"
  end

  test "the index chart section is absent when there is no line to draw" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([ [ Date.current, BigDecimal("100") ] ])

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "index_chart", count: 0
    assert_select "#portfolioIndexChart", count: 0
  end

  test "renders sections in the saved order, collapsed where the user left them" do
    @user.update_section_preferences("portfolio", order: %w[value_chart kpis], collapsed: { "kpis" => true })

    get portfolio_path

    assert_response :success
    # The saved order places the chart first; sections it does not mention
    # follow in declaration order. `drivers` is absent on purpose: this
    # family's period moves no value, so every component is zero and the
    # section hides rather than printing a table of zeros that reconciles to
    # zero. `index_chart` and `comparison` are absent for the same kind of
    # reason: no account holds a balance on two days of the period, so there
    # is no time-weighted return to draw, rather than a flat line of 100s
    # chained from calendar rows of zeros. `data_quality` is absent because
    # the fixture holding has nothing to fix.
    assert_equal %w[value_chart kpis performance realized_gains income holdings accounts allocation retirement],
      css_select("[data-section-key]").map { |node| node["data-section-key"] }
    assert_select "[data-section-key=kpis][data-reports-section-collapsed-value=?]", "true"
    assert_select "[data-section-key=value_chart][data-reports-section-collapsed-value=?]", "false"
  end

  test "shows an empty state with an add-account link when the family has no investment accounts" do
    user = users(:empty)
    enable_preview(user)
    sign_in user
    assert_empty InvestmentStatement.new(user.family, user: user).investment_accounts

    get portfolio_path

    assert_response :success
    assert_match I18n.t("portfolios.empty_state.title"), response.body
    assert_select "a[href=?]", new_account_path
    assert_select "[data-section-key]", count: 0
    assert_select "turbo-frame#portfolio_sections", count: 0
  end

  test "saves the section order and collapsed set under the portfolio namespace only" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts], portfolio_collapsed_sections: { accounts: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[accounts], @user.preferences["portfolio_section_order"]
    assert @user.section_collapsed?("portfolio", "accounts")
    assert_nil @user.preferences["reports_section_order"]
    assert_nil @user.preferences["reports_collapsed_sections"]
  end

  test "drops preference keys that are not the portfolio's own" do
    patch update_preferences_portfolio_path,
      params: { preferences: { reports_section_order: %w[x] } },
      as: :json

    assert_response :ok
    assert_nil @user.reload.preferences["reports_section_order"]
  end

  # `drivers` is a key not in Portfolio::SectionRegistry::KEYS, and is
  # dropped like any other unknown key.
  test "drops section keys the registry does not know, in both shapes" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[kpis nonsense value_chart], portfolio_collapsed_sections: { kpis: true, nonsense: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[kpis value_chart], @user.section_order("portfolio")
    assert_equal({ "kpis" => true }, @user.preferences["portfolio_collapsed_sections"],
      "an unknown key must not be written into the user's preferences")
  end

  test "stores the holdings section in the saved order and collapsed set" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts holdings], portfolio_collapsed_sections: { holdings: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[accounts holdings], @user.preferences["portfolio_section_order"]
    assert_equal({ "holdings" => true }, @user.preferences["portfolio_collapsed_sections"])

    get portfolio_path
    assert_equal %w[accounts holdings], css_select("[data-section-key]").map { |node| node["data-section-key"] }.first(2)
    assert_select "[data-section-key=holdings][data-reports-section-collapsed-value=?]", "true"
  end

  test "a preferences body that is not an object is refused and writes nothing" do
    before = @user.reload.preferences.dup

    patch update_preferences_portfolio_path, params: { preferences: "foo" }

    assert_response :bad_request
    assert_equal before, @user.reload.preferences
  end

  test "an order that is not a list leaves the saved order alone" do
    @user.update!(preferences: @user.preferences.merge("portfolio_section_order" => %w[accounts]))

    [ "accounts", { accounts: 1 } ].each do |order|
      patch update_preferences_portfolio_path, params: { preferences: { portfolio_section_order: order } }, as: :json

      assert_response :ok
      assert_equal %w[accounts], @user.reload.preferences["portfolio_section_order"], "order #{order.inspect} must not be stored"
    end
  end

  test "deduplicates the saved order, first occurrence winning" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts accounts] } },
      as: :json

    assert_response :ok
    assert_equal %w[accounts], @user.reload.preferences["portfolio_section_order"]
  end

  test "a collapsed payload that is not an object is dropped rather than raised on" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_collapsed_sections: "true", portfolio_section_order: %w[accounts] } },
      as: :json

    assert_response :ok
    @user.reload
    assert_nil @user.preferences["portfolio_collapsed_sections"]
    assert_equal %w[accounts], @user.preferences["portfolio_section_order"]
  end

  test "renders sections collapsed where the user left them" do
    get portfolio_path
    assert_select "[data-section-key=accounts][data-reports-section-collapsed-value=?]", "false"
    assert_select "[data-section-key=accounts] > details[open] > summary"

    @user.update_section_preferences("portfolio", collapsed: { "accounts" => true })
    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=accounts][data-reports-section-collapsed-value=?]", "true"
    assert_select "[data-section-key=accounts] > details:not([open]) > summary"
  end

  test "the sortable container posts to the portfolio endpoint under its own namespace" do
    get portfolio_path

    assert_response :success
    assert_select "[data-controller~=sortable-list][data-sortable-list-url-value=?][data-sortable-list-param-value=?]",
                  update_preferences_portfolio_path, "preferences.portfolio_section_order"
    assert_select "[data-section-key=accounts][data-reports-section-url-value=?][data-reports-section-preference-key-value=?]",
                  update_preferences_portfolio_path, "portfolio"
  end

  test "the nav shows Portfolio on desktop only, and never without the preview flag" do
    get portfolio_path

    assert_response :success
    assert_select "ul li a[href=?]", portfolio_path, minimum: 1
    assert_select "nav[data-viewport-target=bottomNav] a[href=?]", portfolio_path, count: 0

    disable_preview(@user)
    get root_path

    assert_response :success
    assert_select "a[href=?]", portfolio_path, count: 0
  end

  # Portfolio is the only desktop-only entry, so every other item still
  # reaches both bars: the mobile bar is the desktop rail without Portfolio,
  # plus the mobile-only Assistant.
  test "every other nav item still renders in both bars" do
    get root_path
    assert_response :success

    desktop = css_select("ul li a").map { |link| link["href"] }
    mobile = css_select("nav[data-viewport-target=bottomNav] a").map { |link| link["href"] }

    assert_includes desktop, portfolio_path
    assert_equal desktop - [ portfolio_path ], mobile - [ chats_path ]
    assert_includes mobile, chats_path if @family.assistant_enabled?
  end

  test "accounts grid links every countable investment account to its holdings tab and skips excluded shares" do
    other = users(:family_member)
    shared = @family.accounts.create!(name: "Shared brokerage", balance: 500, currency: "USD", accountable: Investment.new, owner: other)
    shared.share_with!(@user, permission: "read_only", include_in_finances: false)

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:investment), tab: "holdings")
    assert_select "#portfolio-accounts a[href=?]", account_path(shared, tab: "holdings"), count: 0
    assert_equal InvestmentStatement.new(@family, user: @user).investment_accounts.count, css_select("#portfolio-accounts a").size
    # The cards sit in a narrow grid cell, so they truncate and show focus.
    assert_select "#portfolio-accounts a.focus-ring p.truncate", minimum: 2
  end

  # Each card's logo falls back to its provider's, read through
  # AccountProvider#provider, so the provider records are loaded with the
  # accounts rather than once per card.
  test "the accounts grid loads provider-linked accounts without a query per card" do
    link_investment_account(0)
    one = provider_queries { get portfolio_path }

    link_investment_account(1)
    link_investment_account(2)
    three = provider_queries { get portfolio_path }

    assert_response :success
    assert_select "#portfolio-accounts a", minimum: 3
    assert_equal one, three, "loading the linked accounts' providers grew with the number of cards"
  end

  # Two account lists, each read once: the current scope (the cards, the
  # holdings and the KPI figures) and the historical scope the value chart
  # reads, which also keeps a disabled account up to its cut-off.
  test "the investment accounts are queried once per page" do
    queries = capture_sql_queries { get portfolio_path }

    assert_response :success
    assert_select "#portfolio-accounts a", minimum: 1
    # The cards select `accounts.*`; an `any?`/`empty?` check selects `1 AS one`.
    # The layout's sidebar reads accounts with its own select list. Data
    # quality's negative-position check narrows the scope to unlinked accounts
    # in a query of its own, which is a subset and not a second read. The
    # retirement section's funding-link check reads the plan's linked
    # accounts, not the investment scope.
    matching = queries.select do |sql|
      sql.match?(/\ASELECT (DISTINCT )?("accounts"\.\*|1 AS one) FROM "accounts"/) && sql.include?(%("accounts"."exclude_from_reports")) &&
        !sql.include?(%("accounts"."id" NOT IN)) && !sql.include?(%("retirement_plan_accounts"))
    end
    assert_equal 2, matching.size, matching.join("\n")
    assert_equal 2, matching.uniq.size, "one scope was read twice:\n#{matching.join("\n")}"
  end

  # Without an id tiebreaker Postgres may return same-named accounts in any
  # order, so the cards could swap places between requests. The ids descend
  # in insertion order, so storage order and id order disagree.
  test "accounts with the same name are listed in id order" do
    same = %w[f d b].map do |digit|
      @family.accounts.create!(id: "#{digit * 8}-0000-4000-8000-000000000000", name: "Same brokerage", balance: 100,
                               currency: "USD", accountable: Investment.new, owner: @user)
    end

    get portfolio_path

    assert_response :success
    hrefs = css_select("#portfolio-accounts a").map { |a| a["href"] }
    shown = hrefs.filter_map { |href| same.find { |account| href == account_path(account, tab: "holdings") } }
    assert_equal same.sort_by(&:id), shown
  end

  # The empty state shows whenever the viewer counts no investment account,
  # which includes a family whose investment accounts are all excluded.
  test "the empty state does not claim the family has no investment accounts" do
    user = users(:empty)
    enable_preview(user)
    sign_in user
    user.family.accounts.create!(name: "Excluded brokerage", balance: 100, currency: "USD", accountable: Investment.new,
                                 owner: user, exclude_from_reports: true)

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key]", count: 0
    assert_match I18n.t("portfolios.empty_state.title"), response.body
    assert_no_match(/yet/i, I18n.t("portfolios.empty_state.title"))
  end

  test "holdings table renders one row per security with its per-account positions" do
    second = create_second_aapl_account(qty: 20, price: 215)
    statement = InvestmentStatement.new(@family, user: @user)
    row = statement.holdings_table_rows.find { |r| r.ticker == "AAPL" }
    assert_equal 2, row.positions.size, "fixture must hold AAPL in two accounts"

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL']", count: 1
    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL'] [data-portfolio-value]", text: ApplicationController.helpers.format_money(row.amount_money)
    toggle = css_select("#portfolio-holdings tr[data-portfolio-holding='AAPL'] button[aria-expanded='false'][aria-controls]").first
    assert toggle, "the summary row must carry a collapsed toggle"
    detail = css_select("#portfolio-holdings tr##{toggle["aria-controls"]}[hidden]").first
    assert detail, "the toggle must point at the hidden detail row"
    positions = css_select(detail, "[data-portfolio-positions='AAPL'] a[href^='/holdings/']")
    assert_equal 2, positions.size
    assert_includes positions.map { |a| a["href"] }, holding_path(second.holdings.first)
  end

  test "holdings table lists a position with no exchange rate, its value unavailable" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = @family.accounts.create!(owner: @user, name: "Brokerage JPY", balance: 750_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    security = Security.create!(ticker: "JPL", name: "Tokyo Listed")
    Holding.create!(account: account, security: security, date: Date.current, qty: 5, price: 150_000, amount: 750_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    unavailable = I18n.t("shared.holding_value.unavailable")
    no_rate = I18n.t("shared.holding_value.no_exchange_rate")
    assert_equal "#{unavailable} #{no_rate}", css_select("#portfolio-holdings tr[data-portfolio-holding='JPL'] [data-portfolio-value]").text.squish
    assert_select "#portfolio-holdings tr[data-portfolio-holding='JPL'] [data-portfolio-weight]", text: unavailable
    row = css_select("#portfolio-holdings tr[data-portfolio-holding='JPL']").text
    assert_equal 2, row.scan(no_rate).size, "the return gives the same reason"
    assert_no_match I18n.t("portfolios.holdings.no_cost_basis"), row
  end

  test "holdings table counts the positions a row's value leaves out" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = @family.accounts.create!(owner: @user, name: "Brokerage JPY", balance: 750_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    Holding.create!(account: account, security: securities(:aapl), date: Date.current, qty: 5, price: 150_000, amount: 750_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL'] [data-portfolio-value] [data-holding-value-note]", text: I18n.t("shared.holding_value.unvalued_positions", count: 1)
  end

  test "holdings table sorts through links that flip the active column's direction" do
    zzz = Security.create!(ticker: "ZZZ", name: "Zeta")
    Holding.create!(account: accounts(:investment), security: zzz, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    get portfolio_path(sort: "name", dir: "asc")
    assert_response :success

    assert_equal %w[AAPL ZZZ], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
    assert_select "#portfolio-holdings th[aria-sort='ascending'] a[href*=?][href*=?]", "dir=desc", "sort=name"
    assert_select "#portfolio-holdings th a[href*=?][href*=?]", "dir=desc", "sort=value"
    assert_select "#portfolio-holdings th[aria-sort]", count: 1

    get portfolio_path(sort: "value", dir: "asc")
    assert_equal %w[ZZZ AAPL], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
    assert_select "#portfolio-holdings th[aria-sort='ascending'] a[href*=?][href*=?]", "dir=desc", "sort=value"
  end

  # Anything outside the statement's whitelists falls back to the default
  # sort, value descending, and never reaches a link.
  test "holdings sort params are whitelisted before they reach the sort links" do
    get portfolio_path(sort: "drop table", dir: "sideways")
    assert_response :success

    assert_select "#portfolio-holdings th[aria-sort='descending'] a[href*=?][href*=?]", "dir=asc", "sort=value"
    assert_select "#portfolio-holdings th[aria-sort]", count: 1
    assert_select "#portfolio-holdings a[href*=?]", "drop", count: 0
    assert_select "#portfolio-holdings a[href*=?]", "sideways", count: 0
  end

  test "holdings table flags a row whose position has no cost basis" do
    priced = Security.create!(ticker: "BASIS", name: "With basis")
    Holding.create!(account: accounts(:investment), security: priced, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    # Neither a stored basis nor a buy trade to compute one from, so
    # Holding#avg_cost is nil and the row is flagged. AAPL is deliberately
    # not the example: it has a fixture trade, so its basis is computable
    # even though nothing is stored on the holding.
    unknown = Security.create!(ticker: "NOBASIS", name: "Without basis")
    Holding.create!(account: accounts(:investment), security: unknown, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    # One security, a known basis in one account and none in another: the row
    # warns, yet still shows the average cost of the position that has one.
    partial = Security.create!(ticker: "PARTIAL", name: "Partly known basis")
    second_broker = accounts(:investment).family.accounts.create!(name: "Second broker", balance: 10, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: partial, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: second_broker, security: partial, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    row_hint = I18n.t("portfolios.holdings.missing_cost_basis_hint")
    position_hint = I18n.t("portfolios.holdings.position_missing_cost_basis_hint")
    eight = Regexp.escape(ApplicationController.helpers.format_money(Money.new(8, "USD")))

    assert_select "tr[data-portfolio-holding='NOBASIS']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/
    assert_select "tr[data-portfolio-holding='NOBASIS'] span[title=?]", row_hint
    assert_select "[data-portfolio-positions='NOBASIS'] span[title=?]", position_hint, text: "—"
    assert_select "tr[data-portfolio-holding='AAPL']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/, count: 0,
      message: "AAPL's basis is computable from its trade, so the row must not warn"
    assert_select "tr[data-portfolio-holding='BASIS']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/, count: 0
    assert_select "tr[data-portfolio-holding='BASIS']", text: /#{eight}/

    assert_select "tr[data-portfolio-holding='PARTIAL'] span[title=?]", row_hint
    assert_select "tr[data-portfolio-holding='PARTIAL']", text: /#{eight}/,
      message: "a partly known basis still shows the average cost the row hint describes"
    assert_select "[data-portfolio-positions='PARTIAL'] span[title=?]", position_hint, count: 1
    # AAPL stores no basis but has a buy trade, so its position shows the
    # computed average cost rather than the missing-basis dash.
    aapl_cost = statement_avg_cost("AAPL")
    assert_select "[data-portfolio-positions='AAPL'] span[title=?]", position_hint, count: 0
    assert_select "[data-portfolio-positions='AAPL'] td", text: ApplicationController.helpers.format_money(aapl_cost)
  end

  test "holdings table renders its figures with design-system parts in the page's locale" do
    second = create_second_aapl_account(qty: 20, price: 215)
    statement = InvestmentStatement.new(@family, user: @user)
    row = statement.holdings_table_rows.find { |r| r.ticker == "AAPL" }
    assert row.unrealized, "precondition: AAPL has a return to show"

    get portfolio_path(locale: "de")
    assert_response :success

    aapl = "#portfolio-holdings tr[data-portfolio-holding='AAPL']"
    # DS::ProgressRing: a decorative svg the adjacent percentage labels, not
    # the legacy partial's hard-coded gray track.
    assert_select "#{aapl} svg[aria-hidden='true'] circle", minimum: 2
    assert_select "#{aapl} circle.text-gray-300", count: 0
    expected = I18n.with_locale(:de) { ApplicationController.helpers.number_to_percentage(row.unrealized.percent, precision: 1) }
    assert_select "#{aapl} [data-trend-percent]", text: "(#{expected})"
    assert_match ",", expected, "precondition: German writes a decimal comma"
    assert_select "#{aapl} p.wrap-anywhere", text: row.name
    assert_select "[data-portfolio-positions='AAPL'] th", text: I18n.t("portfolios.holdings.columns.cost_basis_per_share", locale: :de)
    assert second
  end

  # The row's warning badge explains itself on hover only through its title,
  # so the explanation is also visible text in the row's details.
  test "a row without a full cost basis explains it in its details as visible text" do
    unknown = Security.create!(ticker: "NOBASIS", name: "Without basis")
    Holding.create!(account: accounts(:investment), security: unknown, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    toggle = css_select("#portfolio-holdings tr[data-portfolio-holding='NOBASIS'] button[aria-controls]").first
    assert_select "tr##{toggle["aria-controls"]} p", text: I18n.t("portfolios.holdings.missing_cost_basis_hint")
  end

  test "a day change that covers only some positions says how many" do
    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_select "tr[data-portfolio-holding='HALF'] [data-day-change-partial]",
      text: I18n.t("portfolios.holdings.day_change_partial", covered: 1, total: 2)
    assert_select "tr[data-portfolio-holding='AAPL'] [data-day-change-partial]", count: 0
  end

  test "a partial day change counts only the positions it could cover" do
    ExchangeRate.stubs(:provider).returns(nil)
    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    yen_broker = @family.accounts.create!(name: "Brokerage JPY", balance: 150_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")
    Holding.create!(account: yen_broker, security: security, date: Date.current, qty: 1, price: 150_000, amount: 150_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    assert_select "tr[data-portfolio-holding='HALF'] [data-day-change-partial]",
      text: I18n.t("portfolios.holdings.day_change_partial", covered: 1, total: 2)
  end

  test "the page's query count is bounded and does not grow with holdings" do
    build_portfolio(accounts: 10, securities: 6)
    baseline = capture_sql_queries { get portfolio_path }
    assert_response :success

    # Measured: 87 queries for this page (layout included) at 10 accounts and
    # 60 holdings, none of them per holding. The ceiling is that figure plus a
    # little headroom, not a guess; the assertion below is the one that matters.
    #
    # It rose from 61 with the account comparison, which costs one
    # Portfolio::Performance per line. That cost is capped at five accounts plus
    # the portfolio (D7), which is what the test below this one proves: it is
    # bounded, not merely currently small.
    assert_operator baseline.size, :<=, PORTFOLIO_QUERY_CEILING, "GET /portfolio issued #{baseline.size} queries"

    build_portfolio(accounts: 10, securities: 2, existing_accounts: @family.accounts.where("name LIKE 'Bulk %'").to_a)
    grown = capture_sql_queries { get portfolio_path }
    assert_response :success

    assert_equal baseline.size, grown.size, "adding 20 holdings changed the query count:\n#{(grown - baseline).join("\n")}"
  end

  # Measured 101, ceiling 103. Headroom was 6 for every previous pair and is 2
  # now, which is a choice and not an oversight: the ceiling is the number the
  # next section has to justify raising, and the two tests above, not this
  # constant, are what prove the count does not grow with holdings. This comment
  # said 95 until the income section (#123), but `main` already measured 97 when
  # that landed; the 95 -> 97 drift is not attributed to any change below. The
  # figure has moved six times:
  #
  #   54 -> 61  the performance section: one Portfolio::Performance for the
  #             request, memoised on the registry, which is its only caller
  #   61 -> 87  the account comparison: one more Portfolio::Performance per
  #             line, capped at five accounts plus the portfolio (D7)
  #   87 -> 95  the retirement section (#127): the viewer's plan, one
  #             DISTINCT ON balances read, and one IncomeStatement median with
  #             the account-id lookups it always makes. Per request, not per
  #             account or holding
  #   97 -> 99  the income section (#123, 4.1a): the trailing twelve months'
  #             Portfolio::Performance, a second window beside the period's
  #   99 -> 101 the income table (4.1b): one by-security read per window, the
  #             period's and the trailing year's. Per request: Performance#income
  #             is its own cache entry, so the comparison's six Performances do
  #             not run it (folded into the shared metrics it cost 106)
  #  102 -> 103 upstream's cache freshness key (we-promise/sure#4235): one
  #             MAX(exchange_rates.updated_at) per request. Its accounts read
  #             replaces MAX(accounts.updated_at), so that one is even. CI
  #             counts one query more than a local run (104), hence 105
  #  103 -> 109 the v2 return series (we-promise/sure#4197): each
  #             Portfolio::DailyReturns refuses a liability account before it
  #             is queried, one existence check per series -- the portfolio's
  #             and up to five comparison lines, so bounded by D7's cap. With
  #             the same one-query CI margin as above, 111
  #  111 -> 117 the sidebar's sparkline versions (we-promise/sure#4675,
  #             we-promise/sure#4692), merged with the 2026-11-10 upstream sync:
  #             the layout's account groups now key each sparkline on its
  #             account's balances, provider links and syncs, read in batched
  #             queries once per page. The same six on fork main's 111 in the
  #             same environment, none of them per holding
  #  117 -> 119 IncomeStatement#cache_freshness_key now carries
  #             family.tags_version (we-promise/sure#5136), merged with the
  #             2026-11-18 upstream sync: one count/max read of tags and one of
  #             taggings, once per page. Measured in the same environment: 116
  #             on fork main, 118 here, and those two are the only difference
  #             apart from the period-return rate lookups swapped one for one
  #  119 -> 120 merged with the 2026-11-22 upstream sync. Measured in the same
  #             environment: 118 on fork main, 120 here. Holding.preload_avg_costs
  #             (we-promise/sure#4902) asks once which accounts sell by fifo
  #             for holdings with no buy, and Family#missing_data_provider?
  #             now goes on to the exchange-rate check under the keyless
  #             securities fallback (we-promise/sure#5318), which reads account
  #             and entry currencies. The account cards reuse the statement's
  #             accounts (we-promise/sure#5306), one fewer. All once per page
  #  120 -> 123 merged with the 2026-11-24 upstream sync. Measured in the same
  #             environment: 120 on the 2026-11-22 sync, 123 here. Upstream's
  #             investment contributions (we-promise/sure#5070) read the
  #             accounts that settle trades and key their cache on the
  #             confirmed transfers, and the balance sheet and account cards
  #             each preload a Crypto accountable; the account_shares
  #             preload is gone, one fewer. All once per page
  #  123 -> 126 merged with the 2026-12-03 upstream sync. Measured in the same
  #             environment: 123 on the 2026-11-24 sync, 126 here. Upstream's
  #             average-cost preload reads splits in a query of its own
  #             (we-promise/sure#4151), and data quality now flags positions
  #             that went below zero, read for all investment accounts at once
  #             (an accounts query and a holdings query). All once per page
  #  126 -> 140 merged with the 2026-12-08 upstream sync. Measured in the same
  #             environment: 123 on fork main, 137 here. Upstream's KPI row
  #             (we-promise/sure#5817, #5818) reads its coverage and exclusion
  #             counts -- value and unrealised unconvertible counts, day change
  #             coverage, unpriced journal accounts -- each once per page
  #  140 -> 143 the income calendar (#1128): one Portfolio::Performance over the
  #             three years it infers from. Measured in the same environment:
  #             140 on fork main, 143 here. Once per page, and not per payer
  #             (see "the income section's query count does not grow with
  #             payers or payments")
  #
  # No rise is per holding, and the comparison's is bounded rather than
  # merely small: the two tests above prove both, and those assertions -- not
  # this constant -- are the ones that matter.
  PORTFOLIO_QUERY_CEILING = 143

  test "the grouping param is whitelisted before it reaches the picker links" do
    get portfolio_path(sort: "name", dir: "asc", by: "kind")
    assert_response :success
    assert_select "a[href=?]", "#{portfolio_path}?by=kind&dir=asc&period=last_5_years&sort=name"

    # The grouping is whitelisted here; the holdings sort is whitelisted by
    # the statement (see "holdings sort params are whitelisted before they
    # reach the sort links").
    get portfolio_path(by: "nonsense")
    assert_response :success
    assert_select "a[href=?]", "#{portfolio_path}?period=last_5_years"
  end

  # The classification groupings are reachable by URL the moment they are in
  # ALLOCATION_GROUPINGS, because the controller whitelists against that
  # constant. This asserts each one renders rather than 500s -- including on a
  # portfolio with nothing classified, which is every portfolio until the
  # provider and default slices land.
  test "every classification grouping renders, and is actually the grouping asked for" do
    %w[asset_class asset_sub_class sector region].each do |grouping|
      get portfolio_path(by: grouping)

      assert_response :success, "?by=#{grouping} did not render"
      # A 200 alone proves nothing: `params[:by].presence_in(ALLOCATION_GROUPINGS)`
      # returns nil for a grouping dropped from the constant, and the page then
      # renders the DEFAULT grouping with the same 200. Assert the picker marks
      # this grouping active, which only happens when it survived the whitelist.
      assert_select %([data-portfolio-allocation="#{grouping}"]), { count: 1 },
                    "?by=#{grouping} fell back to the default grouping"
    end
  end

  test "a saved order with repeated keys renders each section once" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[value_chart kpis value_chart kpis] } },
      as: :json

    assert_response :ok
    assert_equal %w[value_chart kpis], @user.reload.section_order("portfolio")

    get portfolio_path
    assert_response :success
    keys = css_select("[data-section-key]").map { |node| node["data-section-key"] }
    assert_equal keys.uniq, keys
    assert_equal %w[value_chart kpis], keys.first(2)
  end

  test "holdings table sorts through links that keep the grouping" do
    zzz = Security.create!(ticker: "ZZZ", name: "Zeta")
    Holding.create!(account: accounts(:investment), security: zzz, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    get portfolio_path(sort: "name", dir: "asc", by: "kind")
    assert_response :success

    assert_equal %w[AAPL ZZZ], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
    assert_select "#portfolio-holdings th[aria-sort='ascending'] a[href=?]", "#{portfolio_path}?by=kind&dir=desc&sort=name"
    assert_select "#portfolio-holdings th a[href=?]", "#{portfolio_path}?by=kind&dir=desc&sort=value"
    assert_select "#portfolio-holdings th[aria-sort]", count: 1

    get portfolio_path(sort: "value", dir: "asc")
    assert_equal %w[ZZZ AAPL], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
  end

  # Nothing else renders this partial with a payout in it: the fixture family
  # pays no income. A bad i18n key, or Money.new on a nil total, would reach a
  # user before it reached a test.
  test "the income section renders its totals, its chart and its fees" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("42.5") } ],
      total: BigDecimal("42.5"), fees: BigDecimal("4"),
      average_value: BigDecimal("2000"), fee_ratio: BigDecimal("0.002")
    )

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=income] #portfolio-income" do
      assert_select "[data-controller=bar-chart][data-bar-chart-data-value*=?]", "42.5"
      assert_select "p", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(42.5, "USD")))}/
      assert_select "p.privacy-sensitive", text: /0\.20%/,
        message: "4 of 2,000 is a fifth of a percent, and it blurs with the figures around it"
    end
    assert_select "#portfolio-income span", text: /#{Regexp.escape(I18n.t("portfolios.income.reversals"))}/, count: 0,
      message: "no month netted negative, so the legend has nothing to name"
  end

  # A "Fee" rebate is a :fee with a negative amount (Portfolio::FlowClassifier),
  # so a period whose rebates exceed its charges sums to a negative fee. That is
  # a real figure, and hiding it would say the period cost nothing.
  test "the income section shows a net fee rebate" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("42.5") } ],
      total: BigDecimal("42.5"), fees: BigDecimal("-5"),
      average_value: BigDecimal("2000"), fee_ratio: BigDecimal("-0.0025")
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.fees", period: Period.last_30_days.label)
    assert_select "#portfolio-income p.privacy-sensitive",
      text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(-5, "USD")))}/
  end

  test "the income legend names reversals when a month netted negative" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("-8") } ],
      total: BigDecimal("-8"), fees: BigDecimal(0),
      average_value: BigDecimal("2000"), fee_ratio: nil
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income span", text: /#{Regexp.escape(I18n.t("portfolios.income.reversals"))}/
    assert_select "#portfolio-income [data-controller=bar-chart][data-bar-chart-expense-label-value=?]",
      I18n.t("portfolios.income.reversals")
  end

  # A net-negative year is a real figure (reversals larger than payouts), and
  # hiding it beside "nothing was paid" would state a total that is not true.
  test "the income section shows a negative trailing total when the period paid nothing" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [], total: BigDecimal("-8"), fees: BigDecimal(0),
      average_value: BigDecimal("2000"), fee_ratio: nil
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income p", text: /#{Regexp.escape(I18n.t("portfolios.income.trailing_total"))}/
  end

  # The table adds up to the figure above the chart: the security rows, the row
  # for income no security was recorded for, and the total. Rendered through the
  # page so the registry's locals and the partial are exercised together.
  test "the income section lists income by security with an unattributed row and a total" do
    aapl = securities(:aapl)
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("42.5") } ],
      total: BigDecimal("42.5"), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil,
      by_security: { aapl.id.to_s => BigDecimal("30") }
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income-securities" do
      assert_select "tr[data-portfolio-income-security=AAPL] td", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(30, "USD")))}/
      assert_select "tr[data-portfolio-income-unattributed] td", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(BigDecimal("12.5"), "USD")))}/
      assert_select "tr[data-portfolio-income-total] td", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(BigDecimal("42.5"), "USD")))}/
    end
  end

  # The case the unattributed row exists for, at its limit: a provider that
  # records no security at all. With nothing attributed there are no security
  # rows, and a table guarded on them alone vanishes -- taking the only
  # explanation of where the income came from with it.
  test "the income table still renders when none of the income is tied to a security" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("12.5") } ],
      total: BigDecimal("12.5"), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil,
      by_security: {}
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income-securities" do
      assert_select "tr[data-portfolio-income-security]", count: 0
      assert_select "tr[data-portfolio-income-unattributed] td", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(BigDecimal("12.5"), "USD")))}/
      assert_select "tr[data-portfolio-income-total]"
    end
  end

  test "the income table has no unattributed row when every dividend names a security" do
    aapl = securities(:aapl)
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("30") } ],
      total: BigDecimal("30"), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil,
      by_security: { aapl.id.to_s => BigDecimal("30") }
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income-securities tr[data-portfolio-income-security=AAPL]"
    assert_select "#portfolio-income-securities tr[data-portfolio-income-unattributed]", count: 0
  end

  # A yield and the absence of one are both rendered by this partial, and the
  # page cannot be made to hold a cost-basis fixture for either without a
  # holdings graph, so the partial is rendered with the locals the registry builds.
  test "the income table prints a yield where there is one and a dash where there is not" do
    aapl = securities(:aapl)
    msft = securities(:msft)
    securities_table = Portfolio::IncomeBySecurity.new(
      amounts: { aapl.id.to_s => BigDecimal(30), msft.id.to_s => BigDecimal(10) }, total: BigDecimal(40),
      events: [], reinvested: {}
    )

    html = ApplicationController.render(
      partial: "portfolios/income",
      locals: {
        statement: InvestmentStatement.new(@family, user: @user), period: Period.last_30_days, as_of: Date.current,
        income: { buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal(40) } ], total: BigDecimal(40),
                  fees: BigDecimal(0), average_value: BigDecimal(0), fee_ratio: nil },
        trailing: { total: BigDecimal(40) }, bars: [ { label: "Mar 2026", short_label: "Mar", income: 40.0, expense: 0.0 } ],
        securities: securities_table, yields: { aapl.id.to_s => BigDecimal("0.05"), msft.id.to_s => nil },
        changes: {}, per_share: {}, calendar: { upcoming: [], withheld: [] }, rate_missing: false
      }
    )
    page = Nokogiri::HTML.fragment(html)

    assert_match(/5\.00%/, page.at_css("tr[data-portfolio-income-security=AAPL]").text)
    assert_no_match(/%/, page.at_css("tr[data-portfolio-income-security=MSFT]").text,
                    "no yield for MSFT: a dash, not 0.00%")
    assert_includes page.at_css("tr[data-portfolio-income-security=MSFT]").text, "—"
  end

  # Rendered from real entries: each row opens on the payments behind its
  # amount, and the amounts of both kinds of row reach the page.
  test "an income row opens on its payments, newest first, with the change on the previous year" do
    travel_to Date.new(2026, 9, 15) do
      dividends = income_history(days_ago: { 10 => 12, 100 => 10, 400 => 20 })
      unnamed = income_transaction account: accounts(:investment), date: Date.new(2026, 9, 1), amount: 7

      get portfolio_path(period: "last_365_days")

      assert_response :success
      assert_select "#portfolio-income-securities" do
        assert_select "tr[data-portfolio-income-security=TSTINC] button[aria-controls='portfolio-income-securities-detail-0']"
        assert_select "tr#portfolio-income-securities-detail-0[hidden]" do
          assert_equal [ dividends[10].id, dividends[100].id ],
                       css_select("#portfolio-income-securities-detail-0 tr[data-portfolio-income-payment]").map { |row| row["data-portfolio-income-payment"] }
          assert_select "td.privacy-sensitive p", text: money(12)
          assert_select "td.privacy-sensitive p", text: I18n.t("portfolios.income.payments.per_share", amount: "$0.30"), message: "12 over the 40 shares held"
          assert_select "span.privacy-sensitive", text: I18n.t("portfolios.income.payments.two_years", current: money(22), previous: money(20))
        end
        assert_select "tr[data-portfolio-income-security=TSTINC] td.privacy-sensitive .text-success", text: "+10.0%"
        assert_select "[data-portfolio-income-narrow].privacy-sensitive", text: /\+10\.0%/, message: "a phone drops the column"
        assert_select "tr#portfolio-income-securities-detail-1 tr[data-portfolio-income-payment='#{unnamed.id}']"
        assert_select "tr[data-portfolio-income-total] button", count: 0
      end
      assert_select "[data-portfolio-income-payers]", text: I18n.t("portfolios.income.payers", count: 1)
      assert_select "[data-portfolio-income-split]", count: 0, message: "nothing was reinvested"
    end
  end

  test "the income section splits cash received from reinvested once something was reinvested" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 10 => 12 })
      accounts(:investment).entries.create!(
        name: "Reinvestment", date: Date.new(2026, 9, 6), amount: 9, currency: "USD",
        entryable: Trade.new(security: @payer, qty: 1, price: 9, currency: "USD", investment_activity_label: "Reinvestment")
      )

      get portfolio_path(period: "last_30_days")

      assert_select "[data-portfolio-income-split=cash_received] p.privacy-sensitive", text: money(3)
      assert_select "[data-portfolio-income-split=reinvested] p.privacy-sensitive", text: money(9)
      assert_select "#portfolio-income-securities-detail-0 p.privacy-sensitive", text: I18n.t("portfolios.income.payments.reinvested", amount: money(9), total: money(12))
    end
  end

  test "an income row with no year to compare with says why in its detail" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 10 => 12 }, held_since: Date.new(2026, 3, 1))

      get portfolio_path(period: "last_30_days")

      assert_select "tr[data-portfolio-income-security=TSTINC] td", text: "—", minimum: 1
      assert_select "tr[data-portfolio-income-security=TSTINC] td", text: /%/, count: 0
      assert_select "#portfolio-income-securities-detail-0 p", text: /#{Regexp.escape(I18n.t("portfolios.income.payments.not_compared.partial_year"))}/
    end
  end

  # Shown under a period that paid nothing too: the calendar is about what
  # comes next.
  test "the income section lists the next expected payment, marked as inferred" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 40 => 36.4, 132 => 30, 222 => 30, 314 => 30 })

      get portfolio_path(period: "last_30_days")

      assert_select "#portfolio-income p", text: I18n.t("portfolios.income.no_income", period: Period.last_30_days.label)
      assert_select "#portfolio-income-calendar" do
        assert_select "h3", text: I18n.t("portfolios.income.calendar.title")
        assert_select "span", text: I18n.t("portfolios.income.calendar.inferred")
        assert_select "tr[data-portfolio-income-expected=TSTINC]" do
          assert_select "td p", text: I18n.t("portfolios.income.calendar.around", date: I18n.l(Date.new(2026, 11, 6), format: :long))
          assert_select "p", text: I18n.t("portfolios.income.calendar.basis.quarterly", payments: 4)
          assert_select "td.privacy-sensitive p", text: money(36.4)
          assert_select "td.privacy-sensitive p", text: I18n.t("portfolios.income.payments.per_share", amount: "$0.91")
        end
      end
    end
  end

  test "a payment expected by now is said to be missing, not still to come" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 100 => 30, 192 => 30, 282 => 30, 374 => 30 })

      get portfolio_path(period: "last_30_days")

      assert_select "tr[data-portfolio-income-expected=TSTINC] p", text: I18n.t("portfolios.income.calendar.not_recorded")
    end
  end

  test "the income section has no calendar when nothing pays on a cadence" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 10 => 12, 100 => 10, 130 => 9, 400 => 20 })

      get portfolio_path(period: "last_30_days")

      assert_select "#portfolio-income-securities"
      assert_select "#portfolio-income-calendar", count: 0
    end
  end

  test "the income section names a security the calendar withholds, and why" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 40 => 30, 132 => 30, 222 => 30, 314 => 30 })
      eur = create_portfolio_account(family: @family, currency: "EUR")
      eur.update!(owner: @user)
      income_trade account: eur, date: Date.current - 40, amount: 5, security: @payer

      get portfolio_path(period: "last_30_days")

      assert_select "#portfolio-income-calendar p", text: I18n.t("portfolios.income.calendar.withheld", securities: "TSTINC")
      assert_select "tr[data-portfolio-income-expected]", count: 0
    end
  end

  test "two income payments on one day each show what the day came to per share" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 10 => 24 })
      income_trade account: accounts(:investment), date: Date.current - 10, amount: 16, security: @payer

      get portfolio_path(period: "last_30_days")

      assert_select "tr[data-portfolio-income-payment] p", text: I18n.t("portfolios.income.payments.per_share_joint", amount: "$1.00"), count: 2
    end
  end

  test "the income section's query count does not grow with payers or payments" do
    travel_to Date.new(2026, 9, 15) do
      income_history(days_ago: { 10 => 12 })
      one = capture_sql_queries { get portfolio_path(period: "last_30_days") }
      assert_select "tr[data-portfolio-income-security]", count: 1

      3.times { |index| income_history(ticker: "TSTINC#{index}", days_ago: { 11 => 5, 20 => 5 }) }
      four = capture_sql_queries { get portfolio_path(period: "last_30_days") }
      assert_select "tr[data-portfolio-income-security]", count: 4

      assert_equal one.size, four.size, (four - one).join("\n")
    end
  end

  # R13: the totals are reported whatever happens, so the section has to say
  # when something was left out of them. It says so where the figures are -- in
  # both branches, since an income section that reads "nothing was paid" because
  # every payout was unconvertible would be the worst place to stay quiet.
  test "the income section warns that a missing exchange rate leaves income out" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(true)
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("42.5") } ],
      total: BigDecimal("42.5"), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income", text: /#{Regexp.escape(I18n.t("portfolios.income.rate_missing_title"))}/
  end

  test "the income section warns about a missing exchange rate even when it shows no income" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(true)
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [], total: BigDecimal(0), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income", text: /#{Regexp.escape(I18n.t("portfolios.income.rate_missing_title"))}/
    assert_select "#portfolio-income", text: /#{Regexp.escape(I18n.t("portfolios.income.no_income", period: Period.last_30_days.label))}/
  end

  test "the income section carries no exchange rate warning when no rate is missing" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [ { month: Date.new(2026, 3, 1), amount: BigDecimal("42.5") } ],
      total: BigDecimal("42.5"), fees: BigDecimal(0), average_value: BigDecimal("2000"), fee_ratio: nil
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income", text: /#{Regexp.escape(I18n.t("portfolios.income.rate_missing_title"))}/, count: 0
  end

  test "the income section says so when nothing was paid, and omits the fee line" do
    Portfolio::Performance.any_instance.stubs(:income).returns(
      buckets: [], total: BigDecimal(0), fees: BigDecimal(0),
      average_value: BigDecimal("2000"), fee_ratio: BigDecimal(0)
    )

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-income" do
      assert_select "[data-controller=bar-chart]", count: 0, message: "an empty chart says nothing a sentence cannot"
      assert_select "p", text: /#{Regexp.escape(I18n.t("portfolios.income.no_income", period: Period.last_30_days.label))}/
      assert_select "p", text: /%/, count: 0, message: "no fees, so no ratio"
      assert_select "p", text: I18n.t("portfolios.income.fees", period: Period.last_30_days.label), count: 0,
        message: "fees that net to zero have no line"
    end
  end

  # The fixture family moves no value, so the drivers section hides and its
  # partial is never rendered by any other test -- the registry tests cover the
  # locals, not the template. A bad i18n key, or Money.new on a nil value_open,
  # would reach a user before it reached a test.
  test "the drivers table renders its rows, its total and its warning" do
    drivers = {
      value_open: BigDecimal(1_000), value_close: BigDecimal(1_100),
      change: BigDecimal(100), external_net: BigDecimal(50), composition: BigDecimal(0),
      income: BigDecimal(30), fees: BigDecimal(20), market: BigDecimal(40),
      revaluations: BigDecimal(0), fx_effect: BigDecimal(0), unexplained: BigDecimal(0)
    }
    Portfolio::Performance.any_instance.stubs(:drivers).returns(drivers)

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-drivers" do
      assert_select "[data-portfolio-driver=?]", "external_net"
      assert_select "[data-portfolio-driver=?]", "fees"
      # Signed against the change, so it renders as a negative even though
      # Portfolio::Drivers reports fees as a positive magnitude (R7).
      assert_select "[data-portfolio-driver=fees] td", text: /-/
    end
    assert_match I18n.t("portfolios.drivers.value_open"), response.body
    assert_match I18n.t("portfolios.drivers.value_close"), response.body
    assert_select "#portfolio-drivers", text: /#{Regexp.escape(I18n.t("portfolios.drivers.unreconciled_title"))}/, count: 0,
      message: "a reconciling table does not warn"
  end

  # A driver's colour says whether it was performance, not just which way
  # it pointed. Each case is the one the other branch would colour differently:
  # a gain the sign-only rule left uncoloured, a withdrawal it painted as a
  # loss, and a deposit a sign-for-everything rule would paint as a gain.
  test "the drivers table colours performance by direction and leaves flows neutral" do
    drivers = {
      value_open: BigDecimal(1_000), value_close: BigDecimal(1_010),
      change: BigDecimal(10), external_net: BigDecimal(-50), composition: BigDecimal(25),
      income: BigDecimal(0), fees: BigDecimal(20), market: BigDecimal(80),
      revaluations: BigDecimal(-25), fx_effect: BigDecimal(0), unexplained: BigDecimal(0)
    }
    Portfolio::Performance.any_instance.stubs(:drivers).returns(drivers)

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-drivers" do
      assert_select "[data-portfolio-driver=market] td.text-success", count: 1
      assert_select "[data-portfolio-driver=revaluations] td.text-destructive", count: 1
      assert_select "[data-portfolio-driver=fees] td.text-destructive", count: 1

      assert_select "[data-portfolio-driver=external_net] td.text-primary", count: 1
      assert_select "[data-portfolio-driver=external_net] td.text-destructive", count: 0,
        message: "a withdrawal is cash leaving, not a loss"
      assert_select "[data-portfolio-driver=composition] td.text-primary", count: 1
      assert_select "[data-portfolio-driver=composition] td.text-success", count: 0,
        message: "an account added is scope, not a gain"

      assert_select ".border-primary", count: 0, message: "rules inside the card use the lighter divider"
      assert_select ".border-secondary", count: 2
    end
  end

  test "the drivers table warns when the components do not reconcile" do
    drivers = {
      value_open: BigDecimal(1_000), value_close: BigDecimal(1_100),
      change: BigDecimal(100), external_net: BigDecimal(0), composition: BigDecimal(0),
      income: BigDecimal(0), fees: BigDecimal(0), market: BigDecimal(90),
      revaluations: BigDecimal(0), fx_effect: BigDecimal(0), unexplained: BigDecimal(10)
    }
    Portfolio::Performance.any_instance.stubs(:drivers).returns(drivers)

    get portfolio_path

    assert_response :success
    assert_match I18n.t("portfolios.drivers.unreconciled_title"), response.body
    assert_select "[data-portfolio-driver=?]", "unexplained"
    assert_select "[data-portfolio-driver=unexplained] td.text-primary", count: 1
    assert_select "[data-portfolio-driver=unexplained] td.text-success", count: 0,
      message: "a reconciliation gap is neither a gain nor a loss"
  end

  # B1 of the senior review on #121. The flatness test above grows HOLDINGS and
  # says nothing about accounts -- and the account comparison is the first
  # section whose cost depends on how many accounts a family has.
  #
  # Below D7's cap of five, adding an account adds a line and a query set, which
  # is the intended behaviour rather than a leak. Above it, the count must stop
  # moving: that is what the cap is for, and without this the ceiling above
  # would only be "true today for ten accounts".
  test "the comparison cap keeps the query count from growing with account count" do
    # One added account, so three in total with the two the fixtures carry --
    # genuinely below D7's cap of five, which `accounts: 3` would already have
    # reached.
    build_portfolio(accounts: 1, securities: 2)
    below_cap = capture_sql_queries { get portfolio_path }.size
    assert_response :success

    build_portfolio(accounts: 9, securities: 2)
    at_cap = capture_sql_queries { get portfolio_path }.size
    assert_response :success

    assert_operator below_cap, :<, at_cap,
                    "below the cap, each account genuinely adds a line and its queries"

    build_portfolio(accounts: 12, securities: 2)
    beyond_cap = capture_sql_queries { get portfolio_path }.size
    assert_response :success

    assert_equal at_cap, beyond_cap,
                 "past five accounts the comparison stops growing:\n#{(beyond_cap - at_cap)} extra queries"
  end

  # The legend is the only thing that tells the lines apart -- the chart carries
  # no tooltip on purpose -- and nothing read it. This pins the rendering: one
  # entry per series, the portfolio's own line first, and the two elements that
  # have to carry `text-primary` for the baseline to be visible at all.
  #
  # `currentColor` is not a colour on its own: it resolves against the element
  # it is used on. Painting the dot and the mount with a literal gray was what
  # made the baseline invisible in dark mode, so the token that replaced it must
  # actually be in the markup or the line has no colour to follow.
  test "the comparison legend names every line and carries the theme token for the baseline" do
    travel_to Date.current.beginning_of_month + 14.days
    # Two days of balance history in the period for each account, so each has
    # a time-weighted return to draw. The section needs the portfolio line and
    # at least two account lines; an account with no history has no line.
    build_portfolio(accounts: 2, securities: 2).each do |account|
      [ 1.day.ago.to_date, Date.current ].each_with_index do |date, i|
        account.balances.create!(date: date, balance: 2000 + i * 100, cash_balance: 50, currency: "USD")
      end
    end

    get portfolio_path
    assert_response :success

    assert_select "[data-portfolio-comparison-line]", minimum: 2

    baseline = css_select("[data-portfolio-comparison-line='0']").first
    assert baseline, "the portfolio's own line is the first legend entry"
    assert_includes baseline.text, I18n.t("portfolios.comparison.whole_portfolio"),
                    "the first line is the portfolio the others are read against"

    dot = baseline.css("span").first
    assert_includes dot["class"].split, "text-primary",
                    "the baseline dot follows the theme rather than a fixed gray"
    assert_equal "background-color: currentColor", dot["style"]

    assert_select "#portfolioComparisonChart.text-primary", 1,
                  "the mount carries the token the first series' `currentColor` resolves against"
  end

  # Created out of name order, so the order they were stored in is not the
  # order the cards must show.
  test "the accounts grid lists its cards in name order" do
    @family.accounts.create!(name: "Zz brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    @family.accounts.create!(name: "Aa brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)

    get portfolio_path

    assert_response :success
    names = css_select("#portfolio-accounts a p.font-medium.text-sm").map { |node| node.text.strip }
    assert_includes names, "Aa brokerage"
    assert_includes names, "Zz brokerage"
    assert_equal names.sort, names
  end

  # The page column narrows when the sidebars open while the screen stays
  # wide, so the grid follows the page's container width, not the viewport.
  # Both sides are asserted, so a half-migrated grid fails.
  test "the accounts grid is laid out by container width, not screen width" do
    get portfolio_path

    assert_response :success
    grid = css_select("#portfolio-accounts").first
    assert grid, "the accounts grid did not render"
    classes = grid["class"].split

    assert_includes classes, "@2xl:grid-cols-2"
    assert_includes classes, "@4xl:grid-cols-3"
    assert_empty classes.grep(/\A(sm|md|lg|xl|2xl):grid-cols-/), "the grid still uses screen breakpoints: #{grid["class"]}"
    assert grid.ancestors.any? { |node| node["class"].to_s.split.include?("@container") },
      "no @container ancestor for the container breakpoints to measure"
  end

  test "allocation donut carries the grouping's segments and switches grouping through links" do
    statement = InvestmentStatement.new(@family, user: @user)

    get portfolio_path
    assert_response :success
    mount = css_select("#portfolio-allocation [data-controller='donut-chart']").first
    segments = JSON.parse(mount["data-donut-chart-segments-value"])
    assert_equal statement.allocation_by(nil).map(&:id), segments.map { |s| s["id"] }
    assert_in_delta 100.0, segments.sum { |s| s["percentage"] }, 0.2
    assert segments.all? { |s| s["color"].match?(/\A#\h{6}\z/) }

    get portfolio_path(by: "kind", sort: "name", dir: "asc")
    assert_response :success
    assert_select "#portfolio-allocation a[aria-current='true'][href=?]", "#{portfolio_path}?by=kind&dir=asc&period=last_30_days&sort=name"
    assert_select "#portfolio-allocation a[href=?]", "#{portfolio_path}?by=currency&dir=asc&period=last_30_days&sort=name"
    assert_select "#portfolio-allocation [data-portfolio-allocation='kind'] p", text: I18n.t("portfolios.allocation.kinds.standard")
  end

  # The partial dereferences `issue.security.ticker` unconditionally, so a kind
  # carrying no security would 500 the whole page. #214's kind carries the FUND
  # -- the thing the user actually holds -- with the unresolvable tickers in
  # `detail`. Rendered through the controller precisely because that
  # dereference is where a nil would bite (#214).
  test "an ambiguous constituent is named on the data quality section" do
    Security.create!(ticker: "DUAL", name: "London line", exchange_operating_mic: "XLON", asset_class: "equity", offline: true)
    Security.create!(ticker: "DUAL", name: "New York line", exchange_operating_mic: "XNAS", asset_class: "fixed_income", offline: true)
    fund = Security.create!(ticker: "VBAL", name: "Balanced ETF", exchange_operating_mic: "XLON", asset_class: "equity", asset_sub_class: "etf", offline: true)
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    Holding.create!(account: accounts(:investment), security: fund, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_select "[data-portfolio-issue-kind='ambiguous_constituent'] li", text: /VBAL/
    assert_select "[data-portfolio-issue-kind='ambiguous_constituent'] li", text: /DUAL/
  end

  test "data quality names a position that went below zero and links to its account's holdings" do
    security = Security.create!(ticker: "SHORT", name: "Below zero")
    Holding.create!(account: accounts(:investment), security: security, date: 2.days.ago.to_date, qty: 1, price: 10, amount: 10, currency: "USD")
      .update_columns(qty: -3, amount: -30)

    get portfolio_path
    assert_response :success

    assert_select "[data-portfolio-issue-kind='negative_position'] li", text: /SHORT/
    assert_select "[data-portfolio-issue-kind='negative_position'] a[href=?]", account_path(accounts(:investment), tab: "holdings"),
                  text: I18n.t("portfolios.data_quality.below_zero", date: I18n.l(2.days.ago.to_date, format: :long))
  end

  test "data quality lists the reasons and hides itself when there is nothing to fix" do
    unpriced = Security.create!(ticker: "NOPX", name: "Unpriced")
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    holding = Holding.create!(account: accounts(:investment), security: unpriced, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: accounts(:investment), security: offline, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Security::Price.create!(security: offline, date: Date.current, price: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_select "[data-portfolio-issue-kind='missing_cost_basis'] a[href=?]", holding_path(holding), text: I18n.t("portfolios.data_quality.set_cost_basis")
    assert_select "[data-portfolio-issue-kind='stale_price'] li", text: /NOPX/
    assert_select "[data-portfolio-issue-kind='stale_price'] li", text: /#{I18n.t("portfolios.data_quality.never_priced")}/
    assert_select "[data-portfolio-issue-kind='provider'] li", text: /OFFL.*#{I18n.t("portfolios.data_quality.provider_statuses.offline")}/m

    InvestmentStatement.any_instance.stubs(:data_quality_issues).returns([])
    get portfolio_path
    assert_response :success
    assert_select "[data-section-key='data_quality']", count: 0
  end

  test "data quality offers the cost-basis drawer only where the user may write" do
    other = users(:family_member)
    shared = @family.accounts.create!(name: "Read-only broker", balance: 500, cash_balance: 0, currency: "USD", accountable: Investment.new, owner: other)
    shared.share_with!(@user, permission: "read_only", include_in_finances: true)
    unpriced = Security.create!(ticker: "NOPX", name: "Unpriced")
    read_only_holding = Holding.create!(account: shared, security: unpriced, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    own_holding = Holding.create!(account: accounts(:investment), security: unpriced, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_select "[data-portfolio-issue-kind='missing_cost_basis'] a[href=?]", holding_path(own_holding)
    assert_select "[data-portfolio-issue-kind='missing_cost_basis'] a[href=?]", holding_path(read_only_holding), count: 0,
      message: "a read-only share cannot PATCH the holding, so it must not be offered the drawer"
    assert_select "[data-portfolio-issue-kind='missing_cost_basis']", text: /#{I18n.t("portfolios.data_quality.read_only")}/
  end

  # The section hides itself on every fixture family, so nothing rendered this
  # partial and CI green said nothing about it. One measurable disposal and one
  # that cannot be measured exercise both halves: the signed total and summary,
  # and the exclusion alert that stops an unmeasurable sale being folded in as
  # a zero.
  test "the realised gains section renders its total, summary and exclusion alert" do
    account = accounts(:investment)
    sold_on = 5.days.ago.to_date
    period = Period.last_30_days

    Holding.create!(account: account, security: securities(:aapl), date: sold_on,
                    qty: 10, price: 150, amount: 1_500, currency: "USD",
                    cost_basis: 100, cost_basis_locked: true)
    sell(account: account, security: securities(:aapl), date: sold_on, qty: 2, price: 150)

    unmeasurable = Security.create!(ticker: "NOBASIS#{SecureRandom.hex(3).upcase}", name: "No basis")
    Holding.create!(account: account, security: unmeasurable, date: sold_on,
                    qty: 4, price: 50, amount: 200, currency: "USD")
    sell(account: account, security: unmeasurable, date: sold_on, qty: 1, price: 50)

    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_select "[data-section-key=?]", "realized_gains", count: 1
    assert_select "#portfolio-realized-gains" do
      # 2 shares bought at 100, sold at 150.
      assert_select "p", text: /#{Regexp.escape(ApplicationController.helpers.format_money(Money.new(100, @family.currency)))}/
    end
    assert_match I18n.t("portfolios.realized_gains.summary", count: 1, period: period.label), response.body
    assert_match I18n.t("portfolios.realized_gains.excluded_title"), response.body
    assert_match I18n.t("portfolios.realized_gains.excluded.gain_unknown", count: 1), response.body
    assert_select "[data-controller=?]", "bar-chart"
  end

  # A buy-and-hold portfolio realises nothing, so the section used to vanish
  # entirely. For a family that holds investments, "no section" is ambiguous
  # between "you disposed of nothing this period" and "this page does not do
  # that" -- the second being what a reader concludes when every other section
  # is present. The value chart already answers the same question with an empty
  # state rather than by disappearing; this follows it.
  test "the realised gains section states that nothing was realised rather than vanishing" do
    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_select "[data-section-key=?]", "realized_gains", count: 1
    assert_match I18n.t("portfolios.realized_gains.no_disposals", period: Period.last_30_days.label), response.body
    # The figure, the summary and the chart are what there is nothing to show;
    # all three stay out. Asserting only the chart would leave a regression that
    # restored the figure on an empty period green, since all three sit behind
    # the same `realized.any?` branch.
    assert_select "#portfolio-realized-gains [data-controller=?]", "bar-chart", count: 0
    assert_select "#portfolio-realized-gains p.text-3xl", count: 0
    assert_no_match I18n.t("portfolios.realized_gains.summary", count: 0, period: Period.last_30_days.label), response.body
  end

  test "the account filter narrows the page to one account and keeps it in the period and sort links" do
    investment = accounts(:investment)

    get portfolio_path(account_id: investment.id)

    assert_response :success
    assert_select "#portfolio-accounts a[href=?]", account_path(investment, tab: "holdings")
    assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:crypto), tab: "holdings"), count: 0

    period_hrefs = css_select("a[role=menuitemradio][href*='period=']").map { |a| a["href"] }
    assert period_hrefs.any?, "the period picker links are missing"
    period_hrefs.each { |href| assert_equal investment.id, Rack::Utils.parse_query(URI(href).query)["account_id"] }

    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    assert_equal investment.id, Rack::Utils.parse_query(URI(value_href).query)["account_id"]
  end

  test "the account filter lists every account and links back to all of them" do
    get portfolio_path(account_id: accounts(:investment).id)

    assert_select "a[role=menuitemradio][href=?]", portfolio_path(account_id: accounts(:crypto).id)
    assert_select "a[role=menuitemradio][href=?]", portfolio_path
  end

  # A picked account still narrows the page once it is the only one left, so
  # the picker stays to undo it.
  test "the account filter stays while an account is picked, even when it is the only one left" do
    kept = accounts(:investment)
    @family.accounts.visible.where(accountable_type: %w[Investment Crypto]).where.not(id: kept.id).find_each(&:disable!)

    get portfolio_path
    assert_select "a[role=menuitemradio][href=?]", portfolio_path, count: 0

    get portfolio_path(account_id: kept.id)
    assert_select "a[role=menuitemradio][href=?]", portfolio_path
  end

  # The filter picks among the accounts the unfiltered page shows, so an id
  # outside them is ignored rather than looked up.
  test "the account filter ignores an account the page does not show" do
    other_family_account = families(:empty).accounts.create!(name: "Elsewhere", balance: 100, currency: "USD", accountable: Investment.new)

    [ accounts(:depository).id, other_family_account.id, "not-an-id" ].each do |account_id|
      get portfolio_path(account_id: account_id)

      assert_response :success
      assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:crypto), tab: "holdings")
      assert_select "#portfolio-accounts", text: /Elsewhere/, count: 0
    end
  end


  test "the exposure section lists a fund's holdings, its remainder and the opaque funds" do
    fund = Security.create!(ticker: "EXPF", name: "Exposure Fund", exchange_operating_mic: "XNAS", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "EXPA", name: "Exposed Co", weight: 50)
    fund.constituents.create!(ticker: "AAPL", name: "Apple", exchange: "XLON", weight: 10)
    fund.update_columns(constituents_fetched_at: Time.zone.parse("2026-11-03 10:00"))
    opaque = Security.create!(ticker: "OPQF", name: "Opaque Fund", exchange_operating_mic: "XNAS", asset_sub_class: "etf")
    [ fund, opaque ].each do |security|
      accounts(:investment).holdings.create!(security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    end

    get portfolio_path

    assert_select "[data-section-key=?]", "exposure", count: 1
    assert_select "#portfolio-exposure" do
      assert_select "[data-exposure-row=EXPA]", text: /Exposed Co.*\$500\.00/m
      assert_select "[data-exposure-row='unlisted:#{fund.id}']", text: /\$400\.00/
      assert_select "[data-exposure-row='#{securities(:aapl).id}']", text: /#{I18n.t("portfolios.exposure.held.direct_funds")}/
      assert_select "[data-exposure-row='#{opaque.id}']", text: /Opaque Fund/
      assert_select "[data-exposure-row=EXPA].px-4 p.text-primary", text: "Exposed Co"
      assert_select "[data-exposure-row=EXPA] p.text-secondary", text: I18n.t("portfolios.exposure.held.funds")
      assert_select "[data-exposure-row='unlisted:#{fund.id}'].px-4 div:first-child p.text-secondary", count: 1
      assert_select "[data-exposure-row='unlisted:#{fund.id}'] p", count: 3
      assert_select "[data-exposure-row='#{opaque.id}'] p.text-secondary", text: I18n.t("portfolios.exposure.held.direct")
      assert_select "p", text: I18n.t("portfolios.exposure.opaque_funds", count: 1)
      assert_select "p", text: /#{Regexp.escape(I18n.l(Date.new(2026, 11, 3), format: :long))}/
    end
  end

  # 17 names at 5% each, so rows are left over for the "other" line as well.
  test "privacy mode blurs every figure in the exposure section" do
    fund = Security.create!(ticker: "EXPF", name: "Exposure Fund", exchange_operating_mic: "XNAS", asset_sub_class: "etf")
    17.times { |i| fund.constituents.create!(ticker: "EXP#{i}", name: "Exposed #{i}", weight: 5) }
    accounts(:investment).holdings.create!(security: fund, date: Date.current, qty: 1, price: 10_000, amount: 10_000, currency: "USD")

    get portfolio_path

    assert_select "[data-exposure-row='unlisted:#{fund.id}'] p.privacy-sensitive", text: "$1,500.00", count: 1
    assert_select "[data-exposure-row='unlisted:#{fund.id}'] p.privacy-sensitive", text: /\A\d+\.\d{2}%\z/, count: 1
    assert_select "[data-exposure-row=other] p.privacy-sensitive", text: /\A\$[\d,]+\.\d{2}\z/, count: 1
    assert_select "[data-exposure-row=other].px-4 div:first-child p.text-secondary", count: 1

    # With the blurred elements gone, neither text nor an attribute holds a figure.
    section = css_select("#portfolio-exposure").first
    section.css(".privacy-sensitive").each(&:remove)
    assert_no_match(/\$|\d%/, section.to_html)
  end

  test "the exposure section is hidden when no fund has stored holdings" do
    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "exposure", count: 0
  end

  private
    def enable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end

    def disable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => false))
    end

    def link_investment_account(index)
      account = @family.accounts.create!(name: "Linked brokerage #{index}", balance: 1_000, currency: "USD",
                                         accountable: Investment.new, owner: @user)
      provider = LunchflowAccount.create!(lunchflow_item: lunchflow_items(:one), account_id: "lf_portfolio_#{index}",
                                          name: account.name, currency: "USD")
      AccountProvider.create!(account: account, provider: provider)
    end

    # The KPI card labelled with portfolios.kpi_row.<label_key>: its first
    # paragraph is the figure, a second one the hint.
    def kpi_card(label_key)
      label = I18n.t("portfolios.kpi_row.#{label_key}")
      card = css_select("[data-section-key=kpis] span").find { |span| span.text.strip == label }&.ancestors("div")&.[](1)
      assert card, "no KPI card labelled #{label}"
      card
    end

    def kpi_card_figure(label_key)
      kpi_card(label_key).css("p")[0].text.squish
    end

    def kpi_card_hint(label_key)
      kpi_card(label_key).css("p")[1]&.text&.squish
    end

    # Every provider read, the query cache's answers included. The sidebar's
    # balance sheet and the cards each preload the providers in one batch, and
    # the cache answers the second only when both name the same ids in the
    # same order, so a count without cached reads follows the order of the
    # ids rather than the number of cards.
    def money(amount)
      ApplicationController.helpers.format_money(Money.new(amount, "USD"))
    end

    # Dividends of a new security, { days ago => amount }, on 40 shares held
    # every day since `held_since`. Returns { days ago => entry }.
    def income_history(days_ago:, ticker: "TSTINC", held_since: Date.current.prev_year(2))
      account = accounts(:investment)
      @payer = Security.create!(ticker: ticker, name: "Test Income Fund")
      Holding.insert_all!((held_since..Date.current).map { |date|
        { account_id: account.id, security_id: @payer.id, date: date, qty: 40, price: 10, amount: 400, currency: "USD" }
      })
      ((Date.current - 366)..Date.current).each do |date|
        next if account.balances.exists?(date: date)
        lay_balance account: account, date: date, opening: 1_000, closing: 1_000
      end

      days_ago.to_h { |days, amount| [ days, income_trade(account: account, date: Date.current - days, amount: amount, security: @payer) ] }
    end

    def provider_queries(&block)
      reads = 0
      callback = ->(*, payload) { reads += 1 if payload[:sql].include?(%(FROM "lunchflow_accounts")) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      reads
    end

    def statement_avg_cost(ticker)
      row = InvestmentStatement.new(@family, user: @user).holdings_table_rows.find { |r| r.ticker == ticker }
      assert_nil row.positions.sole.cost_basis, "the premise: #{ticker} stores no cost basis"
      row.positions.sole.avg_cost
    end

    def create_second_aapl_account(qty:, price:)
      account = @family.accounts.create!(owner: @user, name: "Second Brokerage", balance: qty * price, cash_balance: 0, currency: "USD", accountable: Investment.new)
      Holding.create!(account: account, security: securities(:aapl), date: Date.current, qty: qty, price: price, amount: qty * price, currency: "USD")
      account
    end

    # `accounts` investment accounts each holding `securities` securities,
    # with a previous-day snapshot per position so day change has work to do.
    # Every other security has no stored cost basis, the shape a synced
    # brokerage produces, so a view that reached for Holding#avg_cost (and
    # its per-holding trades query) would show up in the count.
    def build_portfolio(accounts:, securities:, existing_accounts: nil)
      accounts = existing_accounts || Array.new(accounts) do |i|
        @family.accounts.create!(owner: @user, name: "Bulk #{i}", balance: 1000 * securities, cash_balance: 50, currency: "USD", accountable: Investment.new)
      end
      securities = Array.new(securities) do |i|
        Security.create!(ticker: "B#{SecureRandom.hex(3).upcase}#{i}", name: "Bulk security #{i}")
      end
      accounts.each do |account|
        securities.each_with_index do |security, index|
          basis = index.even? ? { cost_basis: 90, cost_basis_locked: true } : {}
          Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 95, amount: 950, currency: "USD", **basis)
          Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD", **basis)
        end
      end
    end

    # Every investment account, its balances and its holdings in a currency
    # with no rate into the family's, so nothing on the page converts.
    def move_investments_to_currency_without_rate(currency)
      assert_nil ExchangeRate.find_by(from_currency: currency, to_currency: @family.currency), "the premise: #{currency} has no rate"
      accounts = InvestmentStatement.new(@family, user: @user).investment_accounts
      accounts.update_all(currency: currency)
      Balance.where(account: accounts).update_all(currency: currency)
      Holding.where(account: accounts).update_all(currency: currency)
    end

    # A broker in `currency` holding one position with a previous snapshot, so
    # it would count in the day change if its currency converted.
    def foreign_broker_holding(currency, ticker:, cost_basis: nil)
      broker = @family.accounts.create!(name: "#{currency} broker", balance: 1_200, cash_balance: 0, currency: currency,
                                        accountable: Investment.new, owner: @user)
      security = Security.create!(ticker: ticker, name: "#{currency} listed")
      Holding.create!(account: broker, security: security, date: 1.day.ago.to_date, qty: 1, price: 1_000, amount: 1_000, currency: currency, cost_basis: cost_basis)
      Holding.create!(account: broker, security: security, date: Date.current, qty: 1, price: 1_200, amount: 1_200, currency: currency, cost_basis: cost_basis)
      broker
    end

    # Two days of balances whose end_balance is the account's balance, as a
    # sync stores them, so the chart's last point matches the value card.
    def seed_end_balances(account)
      [ 1.day.ago.to_date, Date.current ].each do |date|
        account.balances.create!(date: date, balance: account.balance, cash_balance: account.balance,
                                 start_cash_balance: account.balance, currency: account.currency)
      end
    end

    def seed_investment_balances
      account = accounts(:investment)
      (0..10).each do |days_ago|
        date = days_ago.days.ago.to_date
        account.balances.create!(date: date, balance: 10_000 + days_ago, cash_balance: 5_000, currency: "USD")
      end
    end

    def sell(account:, security:, date:, qty:, price:)
      account.entries.create!(
        name: "Sell", date: date, amount: BigDecimal((qty * price).to_s), currency: "USD",
        entryable: Trade.new(security: security, qty: -qty.abs, price: price,
                             currency: "USD", investment_activity_label: "Sell")
      )
    end
end
