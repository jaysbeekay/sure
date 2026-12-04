require "test_helper"

class InvestmentStatementTest < ActiveSupport::TestCase
  include PortfolioFlowTestHelper

  setup do
    @family = families(:empty)
    # families(:empty) defaults to currency "USD"
    @statement = InvestmentStatement.new(@family, user: nil)
  end

  # #300 sentinel: `all_time_totals` reaches `Period.all_time`, whose anchor
  # changed from "oldest entry of any kind" to "one month before the earliest
  # Transaction or Trade". The family's only old entry here is a Valuation, so
  # the anchor must come from the Trade. Pinning the range start is what makes
  # this fail if the anchor widens back to the Valuation or drops to the 5-year
  # guard; comparing totals alone could not, since the trade sits inside all
  # three ranges.
  test "total_contributions anchors all_time one month before the earliest Trade, ignoring an older Valuation" do
    establish_family_context
    account = family_account
    account.entries.create!(
      date: Date.new(2000, 8, 7), amount: 100_000, currency: "USD",
      name: "Opening valuation", entryable: Valuation.new(kind: "opening_anchor")
    )
    trade_date = Date.new(2025, 3, 15)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: 10, price: 50, date: trade_date, label: "Buy")

    all_time = Period.all_time
    assert_equal trade_date - 1.month, all_time.date_range.begin,
      "all_time must anchor one month before the earliest Trade, ignoring the stray Valuation"
    # total_contributions is the public reader over the private all_time_totals.
    assert_equal @statement.totals(period: all_time).contributions.amount,
                 @statement.total_contributions
    assert_operator @statement.totals(period: all_time).buys.amount, :>, 0,
      "the trade must be counted, not excluded by the new anchor"
  ensure
    Current.session = nil
  end

  test "portfolio_value and cash_balance with a single-currency family" do
    create_investment_account(balance: 1000, cash_balance: 100)

    assert_equal 1000, @statement.portfolio_value
    assert_equal 100, @statement.cash_balance
    assert_equal 900, @statement.holdings_value
  end

  test "portfolio_value converts foreign-currency accounts to family currency" do
    create_investment_account(balance: 1921.92, cash_balance: -162, currency: "USD")
    create_investment_account(balance: 1000, cash_balance: 1000, currency: "EUR")

    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.1
    )

    # 1921.92 + 1000 * 1.1 = 3021.92
    assert_in_delta 3021.92, @statement.portfolio_value, 0.001
    # -162 + 1000 * 1.1 = 938
    assert_in_delta 938, @statement.cash_balance, 0.001
    # 3021.92 - 938 = 2083.92
    assert_in_delta 2083.92, @statement.holdings_value, 0.001
  end

  # At 1 the EUR account added 1,000 and portfolio_value read 2,921.92 (#3640).
  test "portfolio_value leaves out an account in a currency with no rate at all" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_investment_account(balance: 1921.92, currency: "USD")
    create_investment_account(balance: 1000, currency: "EUR")

    assert_in_delta 1921.92, @statement.portfolio_value, 0.001
  end

  test "portfolio_value uses the latest stored rate however old" do
    ExchangeRate.stubs(:provider).returns(nil)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 60.days.ago.to_date, rate: 1.1)
    create_investment_account(balance: 1921.92, currency: "USD")
    create_investment_account(balance: 1000, currency: "EUR")

    assert_in_delta 3021.92, @statement.portfolio_value, 0.001
  end

  test "current_holdings includes holdings from every investment account regardless of currency" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    assert_equal 2, @statement.current_holdings.count
  end

  test "top_holdings ranks by family-currency value across currencies" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    # 2000 EUR = 2200 USD > 2100 USD, so ASML outranks AAPL in family currency
    top = @statement.top_holdings(limit: 2)
    assert_equal %w[ASML AAPL], top.map(&:ticker)
  end

  test "top_holdings rolls up the same security across accounts" do
    ira = create_investment_account(balance: 5000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 3000, cash_balance: 0, currency: "USD")
    other = create_investment_account(balance: 2000, cash_balance: 0, currency: "USD")

    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: ira, security: aapl, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )
    Holding.create!(
      account: taxable, security: aapl, date: Date.current,
      qty: 15, price: 200, amount: 3000, currency: "USD"
    )
    Holding.create!(
      account: other, security: msft, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 5)

    assert_equal %w[AAPL MSFT], top.map(&:ticker)
    assert_equal 1, top.count { |row| row.ticker == "AAPL" }
    assert_equal Money.new(5000, "USD"), top.first.amount_money
    # Portfolio total = 5000 + 3000 + 2000 = 10000; AAPL = 50%, MSFT = 20%
    assert_in_delta 50.0, top.first.weight, 0.01
    assert_in_delta 20.0, top.second.weight, 0.01
  end

  test "top_holdings weight is percent of total portfolio including cash" do
    account = create_investment_account(balance: 10_000, cash_balance: 4000, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 30, price: 200, amount: 6000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 1)

    assert_equal 1, top.size
    # 6000 / 10000 portfolio = 60% (not 100% of holdings)
    assert_in_delta 60.0, top.first.weight, 0.01
  end

  test "top_holdings still lists positions when portfolio_value is stale zero" do
    # Cached Account#balance can lag behind Holding rows; presence must not
    # depend on portfolio_value alone.
    account = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    assert_equal 0, @statement.portfolio_value

    top = @statement.top_holdings(limit: 5)

    assert_equal 1, top.size
    assert_equal "AAPL", top.first.ticker
    assert_equal Money.new(2000, "USD"), top.first.amount_money
    # Falls back to holdings total as weight denominator when portfolio is 0
    assert_in_delta 100.0, top.first.weight, 0.01
  end

  test "top_holdings computes trends only for the selected limit" do
    large = create_investment_account(balance: 5000, cash_balance: 0)
    small = create_investment_account(balance: 1000, cash_balance: 0)

    top_security = Security.create!(ticker: "TOP1", name: "Top One")
    skipped_security = Security.create!(ticker: "SKIP", name: "Skipped")

    Holding.create!(
      account: large, security: top_security, date: Date.current,
      qty: 50, price: 100, amount: 5000, currency: "USD",
      cost_basis: 90, cost_basis_locked: true
    )
    Holding.create!(
      account: small, security: skipped_security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD",
      cost_basis: 90, cost_basis_locked: true
    )

    # Only the one holding in the selected top security should ask for a trend
    Holding.any_instance.expects(:trend).once.returns(nil)

    top = @statement.top_holdings(limit: 1)

    assert_equal %w[TOP1], top.map(&:ticker)
  end

  # allocation shares top_holdings' denominator, and the part of the portfolio
  # no holding accounts for is its own cash row, so the weights sum to 100.
  test "allocation rolls up duplicate securities and weights sum to 100%" do
    # Coherent balances: each account's balance is its holdings plus its cash,
    # so the weight residual is genuinely cash and not stale balance data.
    ira = create_investment_account(balance: 3000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 2000, cash_balance: 1500, currency: "USD")

    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: ira, security: aapl, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    Holding.create!(
      account: taxable, security: aapl, date: Date.current,
      qty: 5, price: 100, amount: 500, currency: "USD"
    )
    Holding.create!(
      account: ira, security: msft, date: Date.current,
      qty: 20, price: 100, amount: 2000, currency: "USD"
    )

    allocation = @statement.allocation

    # Portfolio 5000 (account balances) vs holdings 3500: the 1500 the
    # holdings do not explain is reported as a cash row so the weights still
    # sum to 100 and MSFT carries the same 40% here as in top_holdings.
    assert_equal 3, allocation.size
    assert_equal %w[MSFT AAPL CASH], allocation.map(&:ticker)
    assert_equal Money.new(1500, "USD"), allocation.find { |a| a.ticker == "AAPL" }.amount
    assert_in_delta 40.0, allocation.first.weight, 0.01
    assert allocation.last.cash?
    assert_equal Money.new(1500, "USD"), allocation.last.amount
    assert_in_delta 100.0, allocation.sum(&:weight), 0.01
  end

  test "a holding with a negative value cannot push another security's weight over 100" do
    # Holding validates amount >= 0, but Holding::Materializer writes through
    # upsert_all, which skips validations, so an over-sell can land a negative
    # row. Written the same way here.
    account = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    good = Security.create!(ticker: "GOOD", name: "Good")
    bad = Security.create!(ticker: "BAD", name: "Bad")
    Holding.create!(account: account, security: good, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    Holding.insert_all([ {
      account_id: account.id, security_id: bad.id, date: Date.current,
      qty: -5, price: 100, amount: -500, currency: "USD",
      created_at: Time.current, updated_at: Time.current
    } ])

    top = @statement.top_holdings(limit: 5)

    assert_equal %w[GOOD], top.map(&:ticker), "the corrupt row is left out, not listed at a negative weight"
    assert_in_delta 100.0, top.first.weight, 0.01
    assert_operator top.map(&:weight).max, :<=, 100.0
    assert_in_delta 100.0, @statement.allocation.sum(&:weight), 0.01
  end

  test "weights never exceed 100 when cash is negative" do
    # A margin balance or an unsettled buy makes cash negative, so the
    # portfolio value (960) is below the holdings total (1000). Dividing by
    # portfolio value would report the single holding at 104.17%.
    account = create_investment_account(balance: 960, cash_balance: -40, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 5)
    allocation = @statement.allocation

    assert_in_delta 100.0, top.first.weight, 0.01
    assert_equal 1, allocation.size, "negative cash must not produce a cash row"
    assert_in_delta 100.0, allocation.first.weight, 0.01
  end

  test "top_holdings and allocation report the same weight for a security" do
    account = create_investment_account(balance: 10_000, cash_balance: 4000, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 30, price: 200, amount: 6000, currency: "USD"
    )

    top_weight = @statement.top_holdings(limit: 1).first.weight
    allocation = @statement.allocation
    allocation_weight = allocation.find { |row| row.ticker == "VOO" }.weight

    assert_in_delta 60.0, top_weight, 0.01
    assert_equal top_weight, allocation_weight
    assert_equal [ "VOO", "CASH" ], allocation.map(&:ticker)
    assert_in_delta 40.0, allocation.last.weight, 0.01
    assert_equal I18n.t("models.investment_statement.cash"), allocation.last.name
    assert_nil allocation.last.security
    assert_nil allocation.last.trend
  end

  test "allocation omits the cash row when account balances are a stale zero" do
    account = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    allocation = @statement.allocation

    assert_equal %w[AAPL], allocation.map(&:ticker)
    assert_in_delta 100.0, allocation.first.weight, 0.01
  end

  test "rolls up the same security held in a foreign-currency account in family currency" do
    usd_account = create_investment_account(balance: 2000, currency: "USD")
    eur_account = create_investment_account(balance: 1000, currency: "EUR")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: usd_account, security: security, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "EUR"
    )
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    top = @statement.top_holdings(limit: 5)

    assert_equal 1, top.size
    # 2000 USD + 1000 EUR * 1.1
    assert_equal Money.new(3100, "USD"), top.first.amount_money
    assert_in_delta 100.0, top.first.weight, 0.01
  end

  test "a holding in an account shared without include_in_finances is not rolled in" do
    shared_user = users(:new_email)
    owned = create_investment_account(balance: 1000, currency: "USD")
    shared_excluded = create_investment_account(balance: 1000, currency: "USD")
    owned.update!(owner: shared_user)
    shared_excluded.share_with!(shared_user, permission: "read_only", include_in_finances: false)
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: owned, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )
    Holding.create!(
      account: shared_excluded, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )

    statement = InvestmentStatement.new(@family, user: shared_user)
    top = statement.top_holdings(limit: 5)

    assert_equal 1, top.size
    assert_equal Money.new(1000, "USD"), top.first.amount_money,
      "the excluded shared account's holding must not be summed into the user's row"
  end

  test "allocation weights sum to 100% with mixed currencies" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    allocation = @statement.allocation
    assert_equal 2, allocation.size
    assert_in_delta 100.0, allocation.sum(&:weight), 0.01
    # Every row is labeled in family currency
    assert allocation.all? { |a| a.amount.currency.iso_code == "USD" }
  end

  test "unrealized_gains sums in family currency with mixed-currency holdings" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD",
      cost_basis: 200, cost_basis_locked: true
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR",
      cost_basis: 450, cost_basis_locked: true
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    # AAPL unrealized = 2100 - (10 * 200) = 100 USD
    # ASML unrealized = 2000 - (4 * 450) = 200 EUR → 220 USD @ 1.1
    # Total = 320 USD
    assert_in_delta 320, @statement.unrealized_gains, 0.001
    assert_equal "USD", @statement.unrealized_gains_money.currency.iso_code
  end

  test "unrealized_gains_trend is denominated in family currency" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD",
      cost_basis: 200, cost_basis_locked: true
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR",
      cost_basis: 450, cost_basis_locked: true
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    trend = @statement.unrealized_gains_trend
    assert_equal "USD", trend.current.currency.iso_code
    assert_equal "USD", trend.previous.currency.iso_code
    # current = 2100 USD + (2000 EUR * 1.1) = 4300 USD
    assert_in_delta 4300, trend.current.amount, 0.001
    # previous (cost basis) = (10 * 200) USD + (4 * 450 * 1.1) EUR→USD = 2000 + 1980 = 3980 USD
    assert_in_delta 3980, trend.previous.amount, 0.001
  end

  # ------------------------------------------- R13: no conversion at parity

  # The defect this replaces. A EUR balance with no EUR->USD rate was counted
  # as though 1 EUR were 1 USD, so the KPI reported a number that was part
  # accurate and part nonsense, with nothing saying so.
  test "an account whose currency has no rate at all is left out, not converted at parity" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    usd = create_investment_account(balance: 10_500)
    eur = create_investment_account(balance: 5000, currency: "EUR")

    [ [ usd, "USD" ], [ eur, "EUR" ] ].each do |account, currency|
      account.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                               currency: currency, start_non_cash_balance: 10_000, net_market_flows: 0)
      account.balances.create!(date: period.date_range.end, balance: 10_000,
                               currency: currency, start_non_cash_balance: 10_000, net_market_flows: 500)
    end
    # No EUR->USD rate anywhere.

    trend = @statement.period_return_trend(period: period)

    assert_equal 10_000, trend.previous.amount, "the EUR start value was converted at parity"
    assert_equal 10_500, trend.current.amount, "the EUR flows were converted at parity"
    assert_equal 1, @statement.period_return_unconvertible_count(period: period)
  end

  # Why the account is dropped whole rather than leaving the SQL to return NULL
  # per row. The two legs select different rows: the flows leg takes every row
  # in the period, the start-value leg takes the last row BEFORE it. An account
  # that changed currency has an anchor that converts and in-period rows that
  # do not, so row-level NULL would count its start value and silently discard
  # the flows measured against it -- understating the return with no disclosure.
  test "an account whose rows are only partly convertible is dropped whole" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    account = create_investment_account(balance: 5000)
    # Anchor in the family currency: converts on its own.
    account.balances.create!(date: period.date_range.begin - 1.day, balance: 4000,
                             currency: "USD", start_non_cash_balance: 4000, net_market_flows: 0)
    # In-period rows after a currency change, with no rate anywhere.
    account.balances.create!(date: period.date_range.end, balance: 4000,
                             currency: "EUR", start_non_cash_balance: 4000, net_market_flows: 300)

    assert_equal 1, @statement.period_return_unconvertible_count(period: period),
                 "the account was not recognised as partly unconvertible"
    assert_nil @statement.period_return_trend(period: period),
               "its start value was counted while its flows were discarded"
  end

  test "an account whose currency has a rate is converted with it" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    eur = create_investment_account(balance: 5000, currency: "EUR")
    eur.balances.create!(date: period.date_range.begin - 1.day, balance: 1000,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 0)
    eur.balances.create!(date: period.date_range.end, balance: 1000,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 100)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.date_range.begin, rate: 2)

    trend = @statement.period_return_trend(period: period)

    assert_equal 2000, trend.previous.amount, "1000 EUR at 2.0 is 2000 USD"
    assert_equal 2200, trend.current.amount
    assert_equal 0, @statement.period_return_unconvertible_count(period: period)
  end

  # The lookup carries forward, so a weekend or a holiday with no rate row of
  # its own does not suppress an account.
  test "a rate from before the date is carried forward rather than suppressing the account" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    eur = create_investment_account(balance: 5000, currency: "EUR")
    eur.balances.create!(date: period.date_range.begin - 1.day, balance: 1000,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 0)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.date_range.begin - 30, rate: 2)

    assert_equal 0, @statement.period_return_unconvertible_count(period: period)
    assert_equal 2000, @statement.period_return_trend(period: period).previous.amount
  end

  # And backward, matching Portfolio::DailyReturns rather than inventing a
  # stricter rule: a pair whose only rate is later still resolves.
  test "a rate that exists only after the date is used rather than withheld" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    eur = create_investment_account(balance: 5000, currency: "EUR")
    eur.balances.create!(date: period.date_range.begin - 1.day, balance: 1000,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 0)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current + 5, rate: 3)

    assert_equal 0, @statement.period_return_unconvertible_count(period: period)
    assert_equal 3000, @statement.period_return_trend(period: period).previous.amount
  end

  # The SQL pattern R13 names, so it cannot come back by a different route.
  #
  # Scoped to the SQL conversions deliberately, and the scope is worth stating:
  # this model ALSO converts at parity in Ruby, at
  # `convert_to_family_currency` -> `exchange_rates[from_currency] || 1`, which
  # reads the `ExchangeRate.rates_for` batch helper -- documented as
  # "defaulting to 1 when unavailable" and shared with the balance sheet and
  # `Accountable`. That is a wider defect than this fix, tracked by #167, and
  # this test does not claim to cover it.
  # The behavioural half of the guard below. The regex catches one spelling;
  # this catches the effect however it is spelled -- `1::numeric`, a CASE with
  # an ELSE 1, different whitespace. If a parity default returns in any form,
  # the unconvertible account stops being excluded and this fails.
  test "an unconvertible account is excluded however a parity default might be spelled" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    usd = create_investment_account(balance: 10_500)
    eur = create_investment_account(balance: 5000, currency: "EUR")

    [ [ usd, "USD" ], [ eur, "EUR" ] ].each do |account, currency|
      account.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                               currency: currency, start_non_cash_balance: 10_000, net_market_flows: 0)
    end

    trend = @statement.period_return_trend(period: period)

    assert_equal 10_000, trend.previous.amount,
                 "the EUR account contributed, so something converted it without a rate"
    assert_equal 1, @statement.period_return_unconvertible_count(period: period)
  end

  # Holding.preload_avg_costs is this model's average-cost SQL, moved, so
  # the guard reads it where it now lives as well as where it was.
  test "no COALESCE parity conversion survives in this model's SQL" do
    %w[app/models/investment_statement.rb app/models/holding.rb].each do |path|
      source = File.read(Rails.root.join(path))

      assert_nil source[/COALESCE\(\s*\w+\.rate\s*,\s*1\s*\)/],
                 "a COALESCE(<alias>.rate, 1) parity conversion is back in #{path}"
    end
  end

  test "period_return_trend returns nil when no balance data in period" do
    period = Period.custom(start_date: 10.years.ago.to_date, end_date: 9.years.ago.to_date)
    assert_nil @statement.period_return_trend(period: period)
  end

  test "period_return_trend returns nil when start portfolio value is zero" do
    account = create_investment_account(balance: 5000)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    # Balance only inside the period — nothing strictly before period_start means start_value = 0
    account.balances.create!(
      date: period.date_range.begin,
      balance: 5000,
      currency: @family.currency,
      net_market_flows: 200
    )
    assert_nil @statement.period_return_trend(period: period)
  end

  test "period_return_trend returns Trend with correct absolute and percent return" do
    account = create_investment_account(balance: 10_500)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)

    # Pre-period row: start_non_cash_balance drives end_balance (virtual stored column)
    account.balances.create!(
      date: period.date_range.begin - 1.day,
      balance: 10_000,
      currency: @family.currency,
      start_non_cash_balance: 10_000,
      net_market_flows: 0
    )
    # In-period row: 500 of market gains
    account.balances.create!(
      date: period.date_range.begin,
      balance: 10_500,
      currency: @family.currency,
      start_non_cash_balance: 10_000,
      net_market_flows: 500
    )

    trend = @statement.period_return_trend(period: period)
    assert_not_nil trend
    assert_in_delta 500, trend.value.amount, 1
    assert_in_delta 5.0, trend.percent, 0.1
  end

  test "value_series sums the per-account balance series on every date of the period" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: 5.days.ago.to_date)

    usd = create_investment_account(balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 500, currency: "EUR")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(usd, date: 12.days.ago.to_date, amount: 1000)
    create_balance(usd, date: 7.days.ago.to_date, amount: 1200)
    create_balance(eur, date: 12.days.ago.to_date, amount: 500, currency: "EUR")
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 7.days.ago)

    (12.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: 1.2)
    end

    scope = @statement.historical_scope
    assert_equal 3, scope.account_ids.size

    # Expected windows are derived here, independently of HistoricalScope, so
    # this asserts the cut-off as well as the summation.
    expected_windows = { closed.id => closed.disabled_at.to_date - 1.day }

    expected = Hash.new(0)
    [ usd.id, eur.id, closed.id ].each do |account_id|
      series = Balance::ChartSeriesBuilder.new(
        account_ids: [ account_id ],
        account_active_until_dates: expected_windows.slice(account_id),
        currency: "USD",
        period: period,
        favorable_direction: "up"
      ).balance_series

      series.values.each { |v| expected[v.date] += v.value.amount }
    end

    actual = @statement.value_series(period: period)

    assert_equal expected.keys.sort, actual.values.map(&:date).sort
    actual.values.each do |value|
      assert_in_delta expected[value.date], value.value.amount, 0.001,
        "portfolio value on #{value.date} should equal the sum of the per-account series"
    end
  end

  test "a disabled account stops contributing to value_series after its cut-off date" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    open_account = create_investment_account(balance: 1000, currency: "USD")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(open_account, date: 12.days.ago.to_date, amount: 1000)
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 7.days.ago)
    cutoff = 8.days.ago.to_date

    by_date = @statement.value_series(period: period).values.index_by(&:date)

    assert_in_delta 1300, by_date[cutoff].value.amount, 0.001,
      "on the cut-off date the disabled account still counts"
    assert_in_delta 1000, by_date[cutoff + 1.day].value.amount, 0.001,
      "after the cut-off date the disabled account no longer counts"
    assert_in_delta 1000, by_date[Date.current].value.amount, 0.001
  end

  test "value_series memoizes the builder per period on the instance" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = stub(balance_series: series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.value_series(period: period)
    assert_same series, @statement.value_series(period: period)
  end

  test "holdings_value_series delegates to the builder's holdings balance series" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = mock
    builder.expects(:holdings_balance_series).once.returns(series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.holdings_value_series(period: period)
  end

  test "gains_series delegates to the builder's gains series" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = mock
    builder.expects(:gains_series).once.returns(series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.gains_series(period: period)
  end

  test "value_series is historical where portfolio_value is live, so a closed account diverges" do
    # The series is charted from the historical scope, so a disabled broker
    # keeps its balance up to its cut-off; portfolio_value only sees visible
    # accounts and drops it immediately.
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: 5.days.ago.to_date)

    open_account = create_investment_account(balance: 1000, currency: "USD")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(open_account, date: 12.days.ago.to_date, amount: 1000)
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 2.days.ago)

    assert_equal 1000, @statement.portfolio_value
    assert_in_delta 1300, @statement.value_series(period: period).values.last.value.amount, 0.001
  end

  test "value_series returns a zero series when there are no investment accounts" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = @statement.value_series(period: period)

    assert_predicate series.values, :any?
    assert series.values.all? { |v| v.value.amount.zero? }
  end

  test "totals skips cache when there are no investment accounts" do
    Rails.cache.expects(:fetch).never

    totals = @statement.totals(period: Period.current_month)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.dividends
    assert_equal Money.new(0, "USD"), totals.interest
    assert_equal 0, totals.trades_count
  end

  # A buy in a currency with no rate is not a $1-per-unit buy (#3640).
  test "totals leave out a trade in a currency with no rate at all" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_trade(account: usd_account, qty: 2, amount: 120, date: period.start_date)
    create_trade(account: krw_account, qty: 1, amount: 500_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal 2, totals.trades_count
  end

  test "totals aggregate directly from trade entries" do
    # Use the full current month: a month-to-date period collapses to a single
    # day on the 1st, which would drop the start_date + 1.day trade below.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    shared_user = users(:new_email)
    investment_account = create_investment_account(balance: 500)
    hidden_account = create_investment_account(balance: 500)
    investment_account.share_with!(shared_user, permission: "read_only", include_in_finances: true)

    create_trade(account: investment_account, qty: 2, amount: 120, date: period.start_date)
    create_trade(account: investment_account, qty: -1, amount: -40, date: period.start_date + 1.day)
    create_trade(account: investment_account, qty: 1, amount: 999, date: period.start_date - 1.day)
    create_trade(account: hidden_account, qty: 1, amount: 9999, date: period.start_date)

    statement = InvestmentStatement.new(@family, user: shared_user)
    totals = nil
    queries = capture_sql_queries { totals = statement.totals(period: period) }

    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal Money.new(40, "USD"), totals.sells
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal 2, totals.trades_count

    aggregate_queries = queries.grep(/SUM\(CASE WHEN trades\.qty > 0/)
    assert_equal 1, aggregate_queries.size
    assert_includes aggregate_queries.first, "FROM entries LEFT JOIN trades"
    assert_includes aggregate_queries.first, "entries.entryable_type = 'Trade'"
    assert_includes aggregate_queries.first, "entries.account_id IN"
    assert_includes aggregate_queries.first, "entries.excluded = false"
    assert_no_match(/FROM \(SELECT "trades"\.\*/, aggregate_queries.first)
    # account_ids is pre-scoped to the family's visible accounts, so the
    # aggregate trusts that input and no longer joins back to accounts.
    assert_no_match(/JOIN accounts/, aggregate_queries.first)
  end

  test "totals aggregate dividend and interest income from income trades" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_trade(account: account, label: "Dividend", amount: 25, date: period.start_date + 1.day)
    create_income_trade(account: account, label: "Interest", amount: 10, date: period.start_date)
    # Outside the period, must not be counted
    create_income_trade(account: account, label: "Dividend", amount: 999, date: period.start_date - 1.day)

    totals = @statement.totals(period: period)

    assert_equal Money.new(75, "USD"), totals.dividends
    assert_equal Money.new(10, "USD"), totals.interest
    assert_equal Money.new(85, "USD"), totals.total_income
  end

  test "income trades are not counted as contributions or withdrawals" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)

    totals = @statement.totals(period: period)

    # qty: 0 keeps income out of both direction branches
    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal Money.new(0, "USD"), totals.sells
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(50, "USD"), totals.dividends
  end

  test "a buy relabeled to Dividend is counted as income only, not also as a contribution" do
    # The activity-label quick editor permits changing the label on its own and
    # leaves qty untouched, so an income-labeled trade can carry qty > 0. It must
    # not land in both the direction bucket and the income bucket.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    trade_entry = create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    trade_entry.trade.update!(investment_activity_label: "Dividend")

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    # Income is signed (Portfolio::FlowClassifier): the 120 left the account,
    # so the relabeled row nets against income rather than adding to it.
    assert_equal Money.new(-120, "USD"), totals.dividends
    assert_equal Money.new(-120, "USD"), totals.total_income
  end

  test "a sell relabeled to Interest is counted as income only, not also as a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    trade_entry = create_trade(account: account, qty: -1, amount: -40, date: period.start_date)
    trade_entry.trade.update!(investment_activity_label: "Interest")

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(40, "USD"), totals.interest
  end

  test "labeled non-income trades still count by direction" do
    # Only Dividend/Interest are excluded from the direction buckets; Buy, Sell
    # and Reinvestment keep their existing buy/sell treatment.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    buy = create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    buy.trade.update!(investment_activity_label: "Buy")
    reinvest = create_trade(account: account, qty: 1, amount: 30, date: period.start_date)
    reinvest.trade.update!(investment_activity_label: "Reinvestment")

    totals = @statement.totals(period: period)

    assert_equal Money.new(150, "USD"), totals.buys
    # Neither is money added to the account.
    assert_equal Money.new(0, "USD"), totals.contributions
    # Reinvestment is deliberately not folded into dividend income.
    assert_equal Money.new(0, "USD"), totals.dividends
  end

  test "totals convert foreign-currency dividends into family currency" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")

    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: period.start_date,
      rate: 1.1
    )

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(110, "USD"), totals.dividends
  end

  # Income follows the same rule as contributions (#3640): no rate at all
  # leaves the amount out rather than counting it at 1.
  test "a dividend in a currency with no rate is left out of investment income, not counted at 1" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_income_trade(account: usd_account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_trade(account: usd_account, label: "Interest", amount: 5, date: period.start_date)
    create_income_trade(account: krw_account, label: "Dividend", amount: 100_000, date: period.start_date)
    create_income_transaction(account: krw_account, label: "Interest", amount: 20_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(50, "USD"), totals.dividends
    assert_equal Money.new(5, "USD"), totals.interest
  end

  test "a dividend with no rate on its day uses the nearest stored rate" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date - 60.days, rate: 1.2)

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.dividends
  end

  test "total_dividends and total_interest expose all-time income" do
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 40, date: 2.years.ago.to_date)
    create_income_trade(account: account, label: "Interest", amount: 5, date: Date.current)

    assert_equal 40, @statement.total_dividends
    assert_equal 5, @statement.total_interest
  end

  test "income nets by sign, so a charge or reversal labelled as income reduces it" do
    # Portfolio::FlowClassifier decides income by label, not sign, and says to
    # sum signed amounts: a margin-interest charge labelled "Interest" is money
    # out and must lower interest, not add to it.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)
    create_income_trade(account: account, label: "Interest", amount: 50, date: period.start_date)
    reversal = create_income_trade(account: account, label: "Dividend", amount: 30, date: period.start_date)
    reversal.update_columns(amount: 30)
    create_labelled_transaction(account: account, label: "Interest", amount: 10, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(70, "USD"), totals.dividends
    assert_equal Money.new(40, "USD"), totals.interest
    assert_equal Money.new(110, "USD"), totals.total_income
  end

  test "trades_count counts trades, not the income transactions read beside them" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    create_income_transaction(account: account, label: "Dividend", amount: 10, date: period.start_date)
    create_income_transaction(account: account, label: "Interest", amount: 3, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(13, "USD"), totals.total_income
    assert_equal 1, totals.trades_count
  end

  test "contributions and withdrawals count external flows, and buys and sells count trades" do
    # None of the non-trade entries below is income, so reading transactions
    # for flows must not move the income buckets, and the trades must not
    # move the flow buckets: counting the 800 deposit and the 1 000 buy it
    # funded would count that money twice.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    create_portfolio_trade(account: account, qty: 10, price: 100, fee: 0, date: period.start_date)
    create_portfolio_trade(account: account, qty: -2, price: 100, fee: 0, date: period.start_date)
    create_labelled_transaction(account: account, label: "Contribution", amount: -300, date: period.start_date)
    create_labelled_transaction(account: account, label: "Withdrawal", amount: 50, date: period.start_date)
    create_labelled_transaction(account: account, label: nil, kind: "investment_contribution", amount: -200, date: period.start_date)
    create_linked_transfer(family: @family, from: checking, to: account, amount: 800, date: period.start_date)
    # Pending and excluded flows wait, as pending income does
    create_labelled_transaction(account: account, label: "Contribution", amount: -70, date: period.start_date, extra: { "plaid" => { "pending" => true } })
    create_labelled_transaction(account: account, label: "Contribution", amount: -90, date: period.start_date, excluded: true)
    # Outside the period
    create_labelled_transaction(account: account, label: "Contribution", amount: -999, date: period.start_date - 1.day)

    totals = @statement.totals(period: period)

    assert_equal Money.new(1300, "USD"), totals.contributions
    assert_equal Money.new(50, "USD"), totals.withdrawals
    assert_equal Money.new(1000, "USD"), totals.buys, "only the buy is a buy"
    assert_equal Money.new(200, "USD"), totals.sells, "only the sale is a sell"
    assert_equal Money.new(0, "USD"), totals.total_income
    assert_equal 2, totals.trades_count
  end

  test "contributions convert foreign-currency flows into family currency" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date, rate: 1.1)

    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)

    assert_equal Money.new(110, "USD"), @statement.totals(period: period).contributions
  end

  # A deposit follows the same rule as a trade (#3640): no rate at all leaves
  # it out rather than counting it at 1.
  test "a contribution in a currency with no rate at all is left out, not counted at 1" do
    ExchangeRate.stubs(:provider).returns(nil)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_labelled_transaction(account: usd_account, label: "Contribution", amount: -100, date: period.start_date)
    create_labelled_transaction(account: krw_account, label: "Contribution", amount: -500_000, date: period.start_date)
    create_labelled_transaction(account: krw_account, label: "Withdrawal", amount: 200_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(100, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  test "a contribution with no rate on its day uses the nearest stored rate" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date - 60.days, rate: 1.2)

    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)
    create_labelled_transaction(account: account, label: "Withdrawal", amount: 50, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.contributions
    assert_equal Money.new(60, "USD"), totals.withdrawals
  end

  test "a deposit and the buy it funds count once, as a contribution" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    # The deposit is the money added; the buy only turns part of it into shares.
    create_labelled_transaction(account: account, label: "Contribution", amount: -1000, date: period.start_date)
    create_portfolio_trade(account: account, qty: 8, price: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(1000, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(800, "USD"), totals.buys
  end

  test "a buy paid for with cash already in the account is not a contribution" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000, cash_balance: 1000)

    create_portfolio_trade(account: account, qty: 5, price: 100, date: period.start_date)
    # A rebalance: selling one position to buy another moves no money in or out.
    create_portfolio_trade(account: account, qty: -2, price: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(500, "USD"), totals.buys
    assert_equal Money.new(200, "USD"), totals.sells
    assert_equal 2, totals.trades_count
  end

  test "a withdrawal counts, whether labelled or a transfer to an account outside the card" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    create_labelled_transaction(account: account, label: "Withdrawal", amount: 150, date: period.start_date)
    create_linked_transfer(family: @family, from: account, to: checking, amount: 250, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(400, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "a transfer between two investment accounts on the card is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)

    create_linked_transfer(family: @family, from: from, to: to, amount: 600, date: period.start_date)
    # The same move booked by the broker on both sides, with each leg labelled
    # as if the money came from outside, then linked and confirmed: the link
    # wins.
    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable).confirm!

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # Auto-matching creates pending transfers, and Transfer#confirm! promises an
  # unconfirmed suggestion never moves reports. Until it is confirmed, each
  # leg is what its label says.
  test "an unconfirmed transfer suggestion does not change contributions or withdrawals" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)

    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    transfer = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable)
    assert transfer.pending?

    totals = @statement.totals(period: period)

    assert_equal Money.new(40, "USD"), totals.contributions
    assert_equal Money.new(40, "USD"), totals.withdrawals
  end

  # The totals depend on transfers, and linking or unlinking two existing
  # transactions does not always write to their entries.
  test "creating, confirming and removing a transfer each refresh the cached totals" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    contributions = -> { InvestmentStatement.new(@family.reload, user: nil).totals(period: period).contributions }

    assert_equal Money.new(40, "USD"), contributions.call

    transfer = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")
    assert_equal Money.new(0, "USD"), contributions.call, "after a confirmed link"

    transfer.destroy!
    assert_equal Money.new(40, "USD"), contributions.call, "after the link is removed"

    suggestion = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable)
    assert_equal Money.new(40, "USD"), contributions.call, "a suggestion changes nothing"

    suggestion.confirm!
    assert_equal Money.new(0, "USD"), contributions.call, "after the suggestion is confirmed"
  end

  # PlaidAccount maps Plaid's investment type "cash", the type of its
  # dividend and interest rows, to the "Other" label.
  test "an Other cash row is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    create_labelled_transaction(account: account, label: "Other", amount: -25, date: period.start_date)
    create_labelled_transaction(account: account, label: "Other", amount: 10, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # SimpleFIN writes every investment-account activity, buys and sales
  # included, as an unlabelled standard Transaction.
  test "an unlabelled cash row is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    create_labelled_transaction(account: account, label: nil, amount: 500, date: period.start_date)
    create_labelled_transaction(account: account, label: nil, amount: -300, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # A link written without Transfer::Creator or #confirm! (an import, an
  # older row) can leave both legs standard and unlabelled. Between two
  # accounts on the card such a pair counts on neither side; from a bank
  # account outside it, the investment leg is still a contribution.
  test "a confirmed transfer with unlabelled standard legs counts only when its other leg is off the card" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    link = lambda do |out_account, in_account, label, amount|
      out_leg = create_labelled_transaction(account: out_account, label: label, amount: amount, date: period.start_date)
      in_leg = create_labelled_transaction(account: in_account, label: label, amount: -amount, date: period.start_date)
      Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")
      assert_equal "standard", in_leg.entryable.reload.kind, "precondition: the link did not change the leg's kind"
    end

    link.call(from, to, nil, 40)
    link.call(from, to, "Other", 41)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals

    link.call(checking, to, nil, 300)

    totals = InvestmentStatement.new(@family).totals(period: period)

    assert_equal Money.new(300, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # A security moved in from another account is internal to a scope holding
  # both legs. Two opposite legs in two other accounts still make one
  # counterpart: the lookup is grouped, so the moved-in leg is read once and
  # neither the buys nor the trade count grow.
  #
  # Withdrawals is not asserted: it reads 0 here although ten shares left the
  # scope net. The classifier asks whether an opposite leg exists, not how
  # many legs pair up, so the second source leg is internal too. That is a
  # known limit of the classifier, not the intended answer.
  test "a security transfer with two opposite legs in scope is read once" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    target = create_investment_account(balance: 1000)
    source_a = create_investment_account(balance: 1000)
    source_b = create_investment_account(balance: 1000)
    security = create_portfolio_security
    date = period.start_date

    create_portfolio_trade(account: target, security: security, qty: 10, price: 50, label: "Transfer", date: date)
    create_portfolio_trade(account: source_a, security: security, qty: -10, price: 50, label: "Transfer", date: date)
    create_portfolio_trade(account: source_b, security: security, qty: -10, price: 50, label: "Transfer", date: date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(500, "USD"), totals.buys
    assert_equal Money.new(1000, "USD"), totals.sells
    assert_equal 3, totals.trades_count
  end

  # With its Cash account linked, Trade Republic books each trade's cash on
  # that account and links it to the Portfolio account as a confirmed
  # transfer. The Cash account is part of the broker, so these are trade
  # settlements, not money added or taken out.
  test "Trade Republic buys and sales settled on its Cash account are neither contributions nor withdrawals" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [
      trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -1024.92, date: "2026-07-15"),
      trade_republic_order(id: "evt_sell", quantity: "-1.0", signed_amount: 529.0, date: "2026-07-20")
    ])
    sync_trade_republic(cash, [])
    assert_equal 2, Transfer.confirmed.count, "precondition: both settlements are linked to the portfolio"

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(0, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
    assert_equal 2, totals.trades_count
    assert_equal Money.new(1024.92, "EUR"), totals.buys
  end

  # The Cash account is often the user's current account, so a fee booked
  # there (a bank charge, or a transfer's fee leg to their bank) is not an
  # investment fee. Fees are read from the investment accounts only.
  test "fees on the Trade Republic Cash account are not investment fees" do
    portfolio, cash = create_split_trade_republic_connection
    bank = @family.accounts.create!(name: "Bank", balance: 5000, currency: "EUR", accountable: Depository.new)
    sync_trade_republic(portfolio, [ trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -800, date: "2026-07-15") ])
    sync_trade_republic(cash, [])
    create_labelled_transaction(account: cash.current_account, label: "Fee", amount: 3, date: Date.new(2026, 7, 16))
    create_linked_transfer(family: @family, from: cash.current_account, to: bank, amount: 100, date: Date.new(2026, 7, 17), source_fee_amount: 2)
    create_labelled_transaction(account: portfolio.current_account, label: "Fee", amount: 1.5, date: Date.new(2026, 7, 16))

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(1.5, "EUR"), totals.fees
  end

  # The money enters the broker once, when it reaches the Cash account from
  # the user's bank. The buy it then funds moves it within the broker. Income
  # Trade Republic books on the Cash account is the portfolio's income, and
  # spending from it is not read as a withdrawal, as on any other cash row.
  test "a bank deposit into Trade Republic Cash counts once, not again when it buys shares" do
    portfolio, cash = create_split_trade_republic_connection
    bank = @family.accounts.create!(name: "Bank", balance: 5000, currency: "EUR", accountable: Depository.new)
    bank_leg = create_labelled_transaction(account: bank, label: nil, amount: 2000, date: Date.new(2026, 7, 10))

    sync_trade_republic(portfolio, [ trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -800, date: "2026-07-15") ])
    sync_trade_republic(cash, [
      { id: "evt_deposit", timestamp: "2026-07-10T10:00:00Z", category: "PAYMENT_RECEIVED", detail: { amount: "2000.00", currency: "EUR" } },
      { id: "evt_dividend", timestamp: "2026-07-18T10:00:00Z", category: "DIVIDEND", detail: { amount: "12.50", currency: "EUR" } },
      { id: "evt_card", timestamp: "2026-07-19T10:00:00Z", category: "POC_CREATED", eventType: "CARD_TRANSACTION", title: "Bakery", detail: { amount: "4.20", currency: "EUR" } }
    ])
    cash_account = cash.current_account
    deposit = cash_account.entries.find_by!(external_id: "trade_republic_event_evt_deposit")
    # As auto-matching suggests it and the user then confirms it.
    Transfer.create!(inflow_transaction: deposit.entryable, outflow_transaction: bank_leg.entryable).confirm!

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(2000, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
    assert_equal Money.new(800, "EUR"), totals.buys
    assert_equal Money.new(12.5, "EUR"), totals.dividends
  end

  # Only a broker that settles trades on a cash account of its own is read
  # with it. A bank connection holding both a checking and a brokerage
  # account keeps them apart, so a deposit from that checking account is
  # still a contribution.
  test "a checking account on the same connection as a brokerage account stays off the card" do
    item = PlaidItem.create!(family: @family, plaid_id: "item_#{SecureRandom.hex(4)}", access_token: "token", name: "Bank")
    brokerage = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)
    { brokerage => "investment", checking => "depository" }.each do |account, type|
      plaid_account = item.plaid_accounts.create!(name: account.name, plaid_id: SecureRandom.hex(4), plaid_type: type, currency: "USD", current_balance: account.balance)
      AccountProvider.create!(account: account, provider: plaid_account)
    end
    create_linked_transfer(family: @family, from: checking, to: brokerage, amount: 500, date: Date.current)

    totals = @statement.totals(period: Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month))

    assert_equal Money.new(500, "USD"), totals.contributions
  end

  # Transfer checks the signs of its legs only when it is saved, so a leg
  # whose amount later changes sign (a provider re-sync writes it again) can
  # become another transfer's leg on the other side. The leg is still one
  # withdrawal.
  test "a transaction that became another transfer's leg after a sign change counts once" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)
    savings = @family.accounts.create!(name: "Savings", balance: 5000, currency: "USD", accountable: Depository.new)

    leg = create_linked_transfer(family: @family, from: checking, to: account, amount: 100, date: period.start_date).inflow_transaction.entry
    leg.update!(amount: 100)
    savings_leg = create_labelled_transaction(account: savings, label: nil, amount: -100, kind: "funds_movement", date: period.start_date)
    Transfer.create!(outflow_transaction: leg.entryable, inflow_transaction: savings_leg.entryable, status: "confirmed")

    totals = @statement.totals(period: period)

    assert_equal Money.new(100, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  # A leg whose sign flips with no second transfer to take its place keeps
  # its link: the sign only chooses between transfers, it never drops one.
  test "a transfer between two investment accounts stays internal when a leg changes sign" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    transfer = create_linked_transfer(family: @family, from: from, to: to, amount: 200, date: period.start_date)

    transfer.inflow_transaction.entry.update!(amount: 200)
    totals = @statement.totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals, "one leg flipped"

    # A provider whose sign convention inverts both legs.
    transfer.outflow_transaction.entry.update!(amount: -200)
    totals = @statement.totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions, "both legs flipped"
    assert_equal Money.new(0, "USD"), totals.withdrawals, "both legs flipped"
  end

  # A re-sync that inverts a settlement's sign writes the Cash leg and its
  # Portfolio counterpart (always the Cash leg's negation) together, and
  # #link_settlement_counterpart! leaves an existing link as it is.
  test "a Trade Republic settlement whose amounts were negated together is still internal" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [ trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -500, date: "2026-07-15") ])
    sync_trade_republic(cash, [])
    transfer = Transfer.confirmed.sole
    [ transfer.inflow_transaction.entry, transfer.outflow_transaction.entry ].each { |entry| entry.update!(amount: -entry.amount) }

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(0, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
  end

  # Trade Republic Cash has an IBAN and a card, and many users run it as
  # their current account. A card bill or a loan instalment paid from it is
  # spending, as the card purchases on it are; a transfer to the user's bank
  # still takes money out of the broker.
  test "credit card and loan payments from Trade Republic Cash are not withdrawals" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [])
    sync_trade_republic(cash, [])
    cash_account = cash.current_account
    card = @family.accounts.create!(name: "Card", balance: 1000, currency: "EUR", accountable: CreditCard.new)
    loan = @family.accounts.create!(name: "Loan", balance: 10000, currency: "EUR", accountable: Loan.new)
    bank = @family.accounts.create!(name: "Bank", balance: 1000, currency: "EUR", accountable: Depository.new)
    date = Date.new(2026, 7, 20)
    create_linked_transfer(family: @family, from: cash_account, to: card, amount: 800, date: date)
    create_linked_transfer(family: @family, from: cash_account, to: loan, amount: 400, date: date)
    create_linked_transfer(family: @family, from: cash_account, to: bank, amount: 300, date: date)
    assert_equal %w[cc_payment funds_movement loan_payment],
      cash_account.entries.where(entryable_type: "Transaction").map { |entry| entry.entryable.kind }.sort, "precondition: the kinds Transfer::Creator gives"

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(300, "EUR"), totals.withdrawals
    assert_equal Money.new(0, "EUR"), totals.contributions

    # A label the user sets still decides.
    cash_account.entries.joins("JOIN transactions ON transactions.id = entries.entryable_id")
      .find_by!(transactions: { kind: "cc_payment" }).entryable.update!(investment_activity_label: "Withdrawal")
    assert_equal Money.new(1100, "EUR"), InvestmentStatement.new(@family.reload).totals(period: july_2026).withdrawals
  end

  # Only the settlement account is read as a current account. A credit card
  # paid from a brokerage account still takes money out of it.
  test "a credit card payment from an investment account is a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    card = @family.accounts.create!(name: "Card", balance: 1000, currency: "USD", accountable: CreditCard.new)
    create_linked_transfer(family: @family, from: account, to: card, amount: 250, date: period.start_date)

    assert_equal Money.new(250, "USD"), @statement.totals(period: period).withdrawals
  end

  # Totals used to turn JIT off with SET LOCAL inside a savepoint. RELEASE
  # does not undo SET LOCAL, so a caller already in a transaction ran the
  # rest of it with JIT off.
  test "totals leave the jit setting of the caller's transaction as it was" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)
    connection = ActiveRecord::Base.connection

    ActiveRecord::Base.transaction do
      before = connection.select_value("SHOW jit")
      assert_equal Money.new(100, "USD"), @statement.totals(period: period).contributions
      assert_equal before, connection.select_value("SHOW jit")
    end
  end

  # The classifier's security-transfer check used to be a correlated EXISTS
  # the planner priced per row against every other row, so its estimate grew
  # with the square of the entries: these 4,500 trades put it near 300,000,
  # past jit_above_cost, and JIT compilation then took longer than the
  # query. The grouped join keeps it in the low thousands.
  test "the totals query is planned below jit_above_cost" do
    accounts = Array.new(3) { create_investment_account(balance: 1000) }
    security = create_portfolio_security
    now = Time.current
    trades = Array.new(4500) do |n|
      { id: SecureRandom.uuid, security_id: security.id, qty: n.even? ? 2 : -1, price: 10, currency: "USD",
        investment_activity_label: n % 3 == 0 ? "Transfer" : "Buy", created_at: now, updated_at: now }
    end
    Trade.insert_all!(trades)
    Entry.insert_all!(trades.each_with_index.map do |trade, n|
      { account_id: accounts[n % 3].id, entryable_type: "Trade", entryable_id: trade[:id], amount: trade[:qty] * 10,
        currency: "USD", date: Date.current - (n / 3) % 360, name: "Trade", created_at: now, updated_at: now }
    end)
    connection = ActiveRecord::Base.connection
    connection.execute("ANALYZE entries, trades, transactions, transfers")

    sql = InvestmentStatement::Totals.new(@family, account_ids: accounts.map(&:id), date_range: 1.year.ago.to_date..Date.current).send(:query_sql)
    cost = JSON.parse(connection.select_value("EXPLAIN (FORMAT JSON) #{sql}")).first.dig("Plan", "Total Cost")

    assert_operator cost, :<, connection.select_value("SHOW jit_above_cost").to_f
  end

  test "current_holdings memoizes so repeated dashboard-style calls issue a single query" do
    account = create_investment_account(balance: 2100, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )

    queries = capture_sql_queries do
      @statement.current_holdings
      @statement.top_holdings(limit: 5)
      @statement.allocation
      @statement.day_change
    end

    holdings_queries = queries.grep(/MAX\(provider_holdings\.updated_at::date\)/)
    assert_equal 1, holdings_queries.size,
      "current_holdings should only run its holdings query once per instance, not once per caller"
  end

  test "current_holdings memoizes the empty (no investment accounts) case too" do
    queries = capture_sql_queries do
      @statement.current_holdings
      @statement.current_holdings
    end

    account_queries = queries.grep(/FROM "accounts"/)
    assert_equal 1, account_queries.size,
      "the investment_accounts lookup backing current_holdings should only run once, even for the empty case"
  end

  # A family whose month starts on the 15th: on 20 March its month runs from
  # 15 March, not 1 March. The two portfolio entry points must default to that
  # month, as the period picker does.
  test "performance and return_scopes default to the family's custom month" do
    @family.update!(month_start_day: 15)
    account = create_investment_account(balance: 1000)

    travel_to Date.new(2026, 3, 20) do
      expected = Period.current_month_for(@family)
      assert_equal Date.new(2026, 3, 15), expected.start_date, "the fixture must use a custom month, or this proves nothing"

      assert_equal expected.start_date, @statement.performance.period.start_date
      assert_equal expected.start_date, @statement.return_scopes.fetch(account.id).period.start_date
    end
  end

  # Documented as keyed by account id; callers look scopes up by id.
  test "return_scopes is keyed by account id" do
    account = create_investment_account(balance: 1000)

    scopes = @statement.return_scopes(period: Period.last_30_days)

    assert_equal [ account.id ], scopes.keys
    assert_instance_of Portfolio::ReturnScope, scopes.fetch(account.id)
  end

  # The per-account scopes must be resolved over the same days as the
  # aggregate, which stops reading a disabled account at its cut-off. Without
  # the cut-off the scope would count the rows after it too.
  test "return_scopes counts a disabled account's balance days only up to its cut-off" do
    account = create_investment_account(balance: 1000)
    (1..6).each { |days_ago| create_balance(account, date: days_ago.days.ago.to_date, amount: 1000) }
    account.update!(status: "disabled", disabled_at: 3.days.ago)
    period = Period.last_30_days
    cutoff = 4.days.ago.to_date

    uncut = Portfolio::ReturnScope.new(account: account, period: period).balance_days
    scope = @statement.return_scopes(period: period).fetch(account.id)

    assert_equal 6, uncut, "the fixture must hold rows on both sides of the cut-off"
    assert_equal account.balances.where(date: period.start_date..cutoff).count, scope.balance_days
    assert_operator scope.balance_days, :<, uncut
  end

  test "buys and sells are the cash the trade entry records" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    # Trade::CreateForm shape: amount = qty * price + fee = 1005, the cash out.
    create_portfolio_trade(account: account, qty: 10, price: 100, fee: 5, date: period.start_date)
    # Kraken / Binance-spot shape: amount = qty * price = 1000, fee reported
    # separately, so the cash out was 1005 and the entry records 1000.
    create_portfolio_trade(account: account, qty: 10, price: 100, fee: 5, date: period.start_date, fee_in_amount: false)

    totals = @statement.totals(period: period)

    assert_equal Money.new(2005, "USD"), totals.buys
    assert_equal Money.new(10, "USD"), totals.fees
  end

  test "a stale, zero or foreign-currency price cannot move buys or sells" do
    # Each of these shapes broke an earlier version of this aggregation that
    # measured the cash against qty * price: a price far above the amount
    # doubled a contribution, a price that rounds to zero erased a sale, and a
    # sell whose quantity is already net of its fee (Binance P2P) had the fee
    # charged twice. The cash on the entry is the only figure reported now.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    # A buy whose stored price is stale (or quoted in another currency).
    create_portfolio_trade(account: account, qty: 10, price: 200, fee: 0, date: period.start_date, fee_in_amount: false)
      .update!(amount: 1000)
    # A sale of a sub-1e-10 crypto: trades.price is numeric(19,10), so the
    # price stores as 0 while the cash is real.
    create_portfolio_trade(account: account, qty: -100_000_000_000, price: 0, fee: 0, date: period.start_date, fee_in_amount: false)
      .update!(amount: -1000)
    # Binance P2P sell: amount is the gross fiat, qty is already net of the
    # crypto fee, so qty * price is the amount less the fee.
    create_portfolio_trade(account: account, qty: -99, price: 10, fee: 10, date: period.start_date, fee_in_amount: false)
      .update!(amount: -1000)

    totals = @statement.totals(period: period)

    assert_equal Money.new(1000, "USD"), totals.buys, "a stale price must not inflate the buy"
    assert_equal Money.new(2000, "USD"), totals.sells, "neither sale may shrink or vanish"
    assert_equal Money.new(10, "USD"), totals.fees
  end

  test "fees sum Fee-labelled entries and transfer fee legs alongside trades.fee" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    create_portfolio_trade(account: account, qty: 1, price: 100, fee: 2, date: period.start_date)
    # IBKR / Questrade commission: a Fee-labelled Transaction
    create_labelled_transaction(account: account, label: "Fee", amount: 1.5, date: period.start_date)
    # A Fee-labelled trade counts its amount, not its (zero) fee column
    create_portfolio_trade(account: account, qty: 0, price: 0, label: "Fee", date: period.start_date).update!(amount: 9.95)
    # The fee leg of a transfer into the account, which lands in the source account (not counted here)
    create_linked_transfer(family: @family, from: checking, to: account, amount: 300, date: period.start_date, source_fee_amount: 4)
    # An unrelated deposit and buy-labelled cash movement contribute nothing to fees
    create_labelled_transaction(account: account, label: "Contribution", amount: -300, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(13.45, "USD"), totals.fees
    # The buy's amount is 100 + 2 fee, the cash that left; the fee is inside
    # the buy and in `fees`, which is what P21 says of a writer that folds its
    # fee in. The transfer in and the labelled deposit are the contributions.
    assert_equal Money.new(102, "USD"), totals.buys
    assert_equal Money.new(600, "USD"), totals.contributions
    assert_equal 2, totals.trades_count
    assert_equal 13.45, @statement.total_fees
  end

  test "dividends and interest count the transaction shapes providers write" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_transaction(account: account, label: "Dividend", amount: 12.5, date: period.start_date, extra_shape: :flat)
    create_income_transaction(account: account, label: "Interest", amount: 4, date: period.start_date, extra_shape: :none)
    # PlaidAccount::Investments::TransactionsProcessor writes a dividend as
    # a qty-0 trade with amount 0 * price, so its cash is not recoverable
    # here (its `price` is a per-share figure, not the payment). It is
    # income with amount 0 until jaysbeekay/sure#123 fixes the processor; the 62.5 below
    # deliberately excludes it.
    create_plaid_dividend_trade(account: account, date: period.start_date)
    # Pending income is not counted until it posts
    create_labelled_transaction(account: account, label: "Dividend", amount: -99, date: period.start_date, extra: { "plaid" => { "pending" => true } })
    # A labelled transaction outside the period is not counted
    create_income_transaction(account: account, label: "Dividend", amount: 999, date: period.start_date - 1.day, extra_shape: :flat)

    totals = @statement.totals(period: period)

    assert_equal Money.new(62.5, "USD"), totals.dividends
    assert_equal Money.new(4, "USD"), totals.interest
    assert_equal Money.new(66.5, "USD"), totals.total_income
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  # The classifier reads a pending flag without casting it: `::boolean` raises
  # on a value PostgreSQL cannot parse ("maybe") and disagrees with ActiveModel
  # on one it can ("no"). Totals used the cast, so a single such flag aborted
  # the family's whole aggregation -- and every page that reads it -- while the
  # classifier answered the same entry without complaint.
  test "totals read a non-boolean pending flag the way the flow classifier does" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    entries = { "maybe" => -11, "no" => -13, "false" => -17, "0" => -19 }.map do |flag, amount|
      create_labelled_transaction(account: account, label: "Dividend", amount: amount, date: period.start_date,
                                  extra: { "plaid" => { "pending" => flag } })
    end

    totals = @statement.totals(period: period)

    classifier = Portfolio::FlowClassifier.new(scope_account_ids: [ account.id ])
    posted = entries.select { |entry| classifier.classify(entry.reload) == :income }
    assert_equal Money.new(36, "USD"), totals.dividends, "\"false\" and \"0\" have posted; \"maybe\" and \"no\" are pending"
    assert_equal posted.sum { |entry| entry.amount.abs }, totals.dividends.amount
  end

  # "Never also its fee column" guards a double count. When the amount is zero
  # the column is the only record of the fee, and reading the amount alone
  # dropped it from the total.
  test "a Fee-labelled trade with no amount counts its fee column, and never both" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_portfolio_trade(account: account, qty: 0, price: 0, label: "Fee", fee: 7, fee_in_amount: false, date: period.start_date)
    create_portfolio_trade(account: account, qty: 0, price: 0, label: "Fee", fee: 5, fee_in_amount: true, date: period.start_date)

    assert_equal Money.new(12, "USD"), @statement.totals(period: period).fees
  end

  test "totals read their income and fee labels from the flow classifier" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    create_portfolio_trade(account: account, qty: 2, price: 60, label: "Other", date: period.start_date)

    assert_equal Money.new(120, "USD"), @statement.totals(period: period).buys

    # Widen the classifier's income set and the same trade leaves the
    # buy bucket without Totals being edited.
    Portfolio::FlowClassifier.stubs(:labels_for).with(:income).returns([ "Dividend", "Interest", "Other" ])
    Portfolio::FlowClassifier.stubs(:labels_for).with(:fee).returns([ "Fee" ])

    assert_equal Money.new(0, "USD"), InvestmentStatement.new(@family, user: nil).totals(period: period).buys
  end

  test "the income buckets cover every income label the classifier knows" do
    assert_equal %w[Dividend Interest], Portfolio::FlowClassifier.labels_for(:income),
      "Totals splits income into dividends and interest by literal label; a new income label needs its own bucket there"
  end

  test "totals cache key carries the v6 aggregation version" do
    create_investment_account(balance: 500)
    seen_keys = []
    Rails.cache.stubs(:fetch).with { |*args| seen_keys << Array(args.first); true }.returns(
      { contributions: 0, withdrawals: 0, buys: 0, sells: 0, dividends: 0, interest: 0, fees: 0, trades_count: 0 }
    )

    @statement.totals(period: Period.current_month)

    assert_equal 1, seen_keys.size
    assert_includes seen_keys.first, "totals_query/v6"
  end

  test "series cache key changes when a share is revoked" do
    shared_user = users(:new_email)
    account = create_investment_account(balance: 1000)
    share = account.share_with!(shared_user, permission: "read_only", include_in_finances: true)
    period = Period.last_30_days

    before = InvestmentStatement.new(@family, user: shared_user).send(:series_cache_key, :value, period)
    share.destroy!
    after = InvestmentStatement.new(@family, user: shared_user).send(:series_cache_key, :value, period)

    assert_not_equal before, after, "a revoked share must not keep serving the series it was part of"
  end

  test "average costs are preloaded in one query and agree with Holding#calculate_avg_cost" do
    account = create_investment_account(balance: 10_000, currency: "USD")
    plain = create_portfolio_security
    fx = create_portfolio_security
    transferred = create_portfolio_security
    unlabelled = create_portfolio_security
    tradeless = create_portfolio_security
    future_only = create_portfolio_security
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 10.days.ago.to_date, rate: 1.2)

    create_portfolio_trade(account: account, security: plain, qty: 10, price: 100, date: 10.days.ago.to_date)
    create_portfolio_trade(account: account, security: plain, qty: 10, price: 120, date: 5.days.ago.to_date)
    create_portfolio_trade(account: account, security: plain, qty: -5, price: 130, date: 3.days.ago.to_date)
    # A EUR trade in a USD account: converted at the trade date's rate.
    account.entries.create!(name: "EUR buy", date: 10.days.ago.to_date, amount: 500, currency: "EUR", entryable: Trade.new(qty: 5, price: 100, fee: 0, currency: "EUR", security: fx, investment_activity_label: "Buy"))
    create_portfolio_trade(account: account, security: transferred, qty: 4, price: 50, date: 8.days.ago.to_date)
    create_portfolio_trade(account: account, security: transferred, qty: 4, price: 60, date: 6.days.ago.to_date, label: "Transfer")
    create_portfolio_trade(account: account, security: unlabelled, qty: 2, price: 30, date: 9.days.ago.to_date).entryable.update!(investment_activity_label: nil)
    create_portfolio_trade(account: account, security: future_only, qty: 1, price: 999, date: Date.current)

    [ plain, fx, transferred, unlabelled, tradeless, future_only ].each do |security|
      Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    end

    holdings = nil
    queries = capture_sql_queries { holdings = @statement.holdings_with_avg_costs }
    assert_equal 1, queries.grep(/FROM "trades"|JOIN trades/).size, "the fallback must be one query for every holding"

    holdings.each do |holding|
      expected = Holding.find(holding.id).send(:calculate_avg_cost)
      actual = holding.avg_cost
      if expected.nil?
        assert_nil actual, holding.security.ticker
      else
        assert_in_delta expected.amount, actual.amount, 0.0001, holding.security.ticker
        assert_equal expected.currency, actual.currency
      end
    end

    by_ticker = holdings.index_by { |h| h.security.ticker }
    assert_in_delta 110, by_ticker[plain.ticker].avg_cost.amount, 0.0001
    assert_in_delta 120, by_ticker[fx.ticker].avg_cost.amount, 0.0001
    assert_nil by_ticker[transferred.ticker].avg_cost, "a transfer makes the position's cost unknown"
    assert_in_delta 30, by_ticker[unlabelled.ticker].avg_cost.amount, 0.0001
    assert_nil by_ticker[tradeless.ticker].avg_cost
    assert_nil by_ticker[future_only.ticker].avg_cost, "a trade after the holding date does not count"

    # The KPI readers use the preloaded answers: no trades query of their own.
    kpi_queries = capture_sql_queries { @statement.unrealized_gains; @statement.unrealized_gains_trend; @statement.top_holdings(limit: 5) }
    assert_empty kpi_queries.grep(/FROM "trades"|JOIN trades/)
  end

  test "totals cache invalidates when an exchange rate is stored" do
    create_investment_account(balance: 500)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    dummy_result = { contributions: 0, withdrawals: 0, buys: 0, sells: 0, dividends: 0, interest: 0, fees: 0, trades_count: 0 }
    InvestmentStatement::Totals.expects(:new).twice.returns(stub(call: dummy_result))

    InvestmentStatement.new(@family).totals(period: period)

    ExchangeRate.create!(from_currency: "KRW", to_currency: "USD", date: Date.current, rate: 0.00075)
    InvestmentStatement.new(@family.reload).totals(period: period)
  end

  # ---------------------------------------------- allocation by classification

  test "allocation groups by asset class, and cash counts as liquidity" do
    account = create_investment_account(balance: 3000, cash_balance: 1000)
    equity = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    bond = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
    Holding.create!(account: account, security: equity, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")

    segments = @statement.allocation_by("asset_class").index_by(&:id)

    assert_equal %w[equity fixed_income liquidity], segments.keys.sort
    assert_equal 1200, segments["equity"].amount.amount
    assert_equal 800, segments["fixed_income"].amount.amount
    assert_equal 1000, segments["liquidity"].amount.amount, "the account's cash is liquidity"
  end

  # The case every family is in until the provider and default slices land, and
  # the reason the bucket has to be a real segment. `Portfolio::SectionRegistry`
  # hides the allocation section when a grouping returns nothing, so without it
  # an unclassified portfolio loses the section rather than being told it has
  # nothing classified yet.
  test "an entirely unclassified portfolio gets one Unclassified segment, not an empty list" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    security = create_classified_security(asset_class: nil, asset_sub_class: nil)
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class")

    assert_equal 1, segments.length
    assert_equal InvestmentStatement::UNCLASSIFIED, segments.first.id
    assert_equal 1000, segments.first.amount.amount
    assert_in_delta 100, segments.first.weight, 0.01
  end

  # The placement that the obvious implementation gets wrong. A cash balance is
  # liquidity, and it is cash as a sub-class -- but it has no sector and no
  # region, and putting it in one would invent an exposure the family does not
  # have.
  test "cash lands in liquidity by asset class and in Unclassified by sector" do
    account = create_investment_account(balance: 1000, cash_balance: 1000)

    by_class = @statement.allocation_by("asset_class").index_by(&:id)
    by_sector = @statement.allocation_by("sector").index_by(&:id)
    by_sub_class = @statement.allocation_by("asset_sub_class").index_by(&:id)
    by_region = @statement.allocation_by("region").index_by(&:id)

    assert_equal 1000, by_class["liquidity"].amount.amount
    assert_equal 1000, by_sub_class["cash"].amount.amount
    assert_equal 1000, by_sector[InvestmentStatement::UNCLASSIFIED].amount.amount,
                 "cash was given a sector it does not have"
    assert_equal 1000, by_region[InvestmentStatement::UNCLASSIFIED].amount.amount,
                 "cash was given a region it does not have"
  end

  # A non-primary-currency cash POSITION is a real holding -- Security.cash_for
  # creates one per currency -- and reading its classification column alone
  # filed the family's euros under Unclassified while the account's own euro
  # cash balance sat under Liquidity: two answers for the same money on one
  # chart.
  #
  # The columns are emptied deliberately. When this test was written nothing
  # populated them; `Security#apply_default_asset_class` now fills a cash
  # security with liquidity/cash on create, so leaving them as created would
  # exercise the DEFAULTS rather than the `cash?` fallback this test is for --
  # and the original precondition (`assert_nil` on a fresh row) fails outright.
  # `update_columns` bypasses the callback that would put them straight back.
  test "a cash holding is liquidity, whatever its classification columns say" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    cash_security = Security.create!(ticker: "CASH-EUR-#{SecureRandom.hex(3)}", kind: "cash", offline: true)
    cash_security.update_columns(asset_class: nil, asset_sub_class: nil, classification_source: nil)
    assert_nil cash_security.reload.asset_class, "precondition: the taxonomy is empty here"
    Holding.create!(account: account, security: cash_security, date: Date.current,
                    qty: 1, price: 2000, amount: 2000, currency: "USD")

    by_class = @statement.allocation_by("asset_class").index_by(&:id)
    by_sub = @statement.allocation_by("asset_sub_class").index_by(&:id)

    assert_equal 2000, by_class["liquidity"]&.amount&.amount,
                 "a cash holding was filed as Unclassified"
    assert_equal 2000, by_sub["cash"]&.amount&.amount

    # And the drill-down agrees, or the parent row and its children disagree.
    children = @statement.allocation_children("asset_class", "liquidity").index_by(&:id)
    assert_equal 2000, children["cash"]&.amount&.amount
  end

  test "allocation groups by sector and region from the security's own columns" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    tech = create_classified_security(sector: "Technology", region: "north_america")
    bank = create_classified_security(sector: "Financials", region: "europe")
    Holding.create!(account: account, security: tech, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: account, security: bank, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    by_sector = @statement.allocation_by("sector").index_by(&:id)
    by_region = @statement.allocation_by("region").index_by(&:id)

    assert_equal 1500, by_sector["Technology"].amount.amount
    assert_equal 500, by_sector["Financials"].amount.amount
    assert_equal 1500, by_region["north_america"].amount.amount
    assert_equal 500, by_region["europe"].amount.amount
  end

  test "a partly classified portfolio reports both the classified and the rest" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    known = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    unknown = create_classified_security(asset_class: nil)
    Holding.create!(account: account, security: known, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: account, security: unknown, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    segments = @statement.allocation_by("asset_class").index_by(&:id)

    assert_equal 1500, segments["equity"].amount.amount
    assert_equal 500, segments[InvestmentStatement::UNCLASSIFIED].amount.amount
    assert_in_delta 100, segments.values.sum(&:weight), 0.02, "weights must still sum to 100"
  end

  # The drill-down: asset class -> sub-class -> holdings.
  test "an asset class expands to its sub-classes, and a sub-class to its holdings" do
    account = create_investment_account(balance: 3000, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    etf = create_classified_security(asset_class: "equity", asset_sub_class: "etf")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    sub_classes = @statement.allocation_children("asset_class", "equity").index_by(&:id)

    assert_equal %w[etf stock], sub_classes.keys.sort
    assert_equal 2000, sub_classes["stock"].amount.amount
    assert_equal 1000, sub_classes["etf"].amount.amount

    holdings = @statement.allocation_children("asset_sub_class", "stock")

    assert_equal 1, holdings.length
    assert_equal 2000, holdings.first.amount.amount
  end

  # Expanding Liquidity has to show the cash, or the children contradict the
  # parent row's amount.
  test "Liquidity expands to the account cash it is made of" do
    create_investment_account(balance: 1000, cash_balance: 1000)

    children = @statement.allocation_children("asset_class", "liquidity").index_by(&:id)

    assert_equal 1000, children["cash"].amount.amount
  end

  # The bottom level under Cash lists the account cash its parent counts, as ONE
  # position: two accounts' cash is one exposure, not two rows at half weight.
  # Asked with and without a parent, because Cash is reached both from
  # Liquidity (asset class first) and directly (sub-class first).
  test "two accounts' cash is one position under Cash" do
    create_investment_account(balance: 1000, cash_balance: 1000)
    create_investment_account(balance: 500, cash_balance: 500)

    [ false, true ].each do |look_through|
      [ nil, "liquidity" ].each do |parent|
        rows = @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: parent)

        assert_equal [ "cash" ], rows.map(&:id),
                     "look_through=#{look_through} parent=#{parent.inspect}: account cash was not one position"
        assert_equal 1500, rows.first.amount.amount,
                     "look_through=#{look_through} parent=#{parent.inspect}: the position was not both accounts' cash"
        assert_equal I18n.t("models.investment_statement.cash"), rows.first.name
      end
    end
  end

  # Cash held in another currency converts into the family currency at every
  # level that counts it: 1,000 EUR at 1.1 is 1,100 USD in Liquidity and in the
  # Cash position below it, not 1,000.
  test "account cash in another currency converts at every level" do
    create_investment_account(balance: 1000, cash_balance: 1000, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    [ false, true ].each do |look_through|
      liquidity = @statement.allocation_by("asset_class", look_through: look_through).find { |s| s.id == "liquidity" }
      cash_sub = @statement.allocation_children("asset_class", "liquidity", look_through: look_through).find { |s| s.id == "cash" }
      position = @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: "liquidity").sole

      [ liquidity, cash_sub, position ].each_with_index do |segment, level|
        assert_equal 1100, segment.amount.amount, "look_through=#{look_through} level #{level}: EUR cash was not converted"
      end
    end
  end

  # The parent counts each account's cash only where it is positive, so the
  # child does too: +1,000 and -500 is 1,000 at both levels, not a netted 500.
  # The second account's balance is 500 below the position it holds, which is
  # what makes its cash negative.
  test "negative account cash is left out below as above" do
    create_investment_account(balance: 1000, cash_balance: 1000)
    margin = create_investment_account(balance: 0, cash_balance: -500)
    Holding.create!(account: margin, security: create_classified_security(asset_class: "equity", asset_sub_class: "stock"),
                    date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    [ false, true ].each do |look_through|
      parent = @statement.allocation_children("asset_class", "liquidity", look_through: look_through).find { |r| r.id == "cash" }
      rows = @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: "liquidity")

      assert_equal 1000, parent.amount.amount, "look_through=#{look_through}: precondition, the parent counts positive cash only"
      assert_equal [ 1000 ], rows.map { |r| r.amount.amount },
                   "look_through=#{look_through}: the child cash row disagreed with its parent"
    end
  end

  # Account cash sits on Liquidity/Cash only. Opening another asset class's
  # sub-class that happens to share no name with it must not pick it up.
  test "account cash is not listed under a cash sub-class reached from another asset class" do
    create_investment_account(balance: 1000, cash_balance: 1000)

    [ false, true ].each do |look_through|
      assert_empty @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: "equity"),
                   "look_through=#{look_through}: account cash was filed under equity"
      assert_empty @statement.allocation_children("asset_sub_class", "stock", look_through: look_through, parent: "liquidity"),
                   "look_through=#{look_through}: account cash was listed outside the cash sub-class"
    end
  end

  # One security held in a USD and a EUR account is one position of its whole
  # family-currency value, as `allocation` and `top_holdings` already report it.
  test "a security held in two accounts and two currencies is one row of the summed value" do
    usd = create_investment_account(balance: 1000, cash_balance: 0, currency: "USD")
    eur = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    etf = create_classified_security(asset_class: "equity", asset_sub_class: "etf")
    Holding.create!(account: usd, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "EUR")

    [ false, true ].each do |look_through|
      rows = @statement.allocation_children("asset_sub_class", "etf", look_through: look_through, parent: "equity")

      assert_equal [ etf.id ], rows.map(&:id), "look_through=#{look_through}: the security was listed once per account"
      assert_in_delta 2100, rows.first.amount.amount, 0.0001,
                      "look_through=#{look_through}: 1,000 USD plus 1,000 EUR at 1.1 is 2,100"
      assert_in_delta 100, rows.first.weight, 0.01
    end
  end

  # At every level, each bucket's children add up to the bucket. Asserted from
  # both entry points of the ladder, on a portfolio with every kind of row the
  # bottom level can hold: account cash in several accounts (one negative), a
  # cash security, and one security across two accounts.
  test "every allocation level sums to the bucket above it" do
    first = create_investment_account(balance: 3000, cash_balance: 700)
    second = create_investment_account(balance: 1000, cash_balance: 300)
    create_investment_account(balance: 0, cash_balance: -200)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    bond = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
    cash_security = Security.create!(ticker: "CASH-EUR-#{SecureRandom.hex(3)}", kind: "cash", offline: true)
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: second, security: stock, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")
    Holding.create!(account: first, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")
    Holding.create!(account: first, security: cash_security, date: Date.current, qty: 1, price: 300, amount: 300, currency: "USD")

    [ false, true ].each do |look_through|
      @statement.allocation_by("asset_class", look_through: look_through).each do |klass|
        subs = @statement.allocation_children("asset_class", klass.id, look_through: look_through)
        assert_in_delta klass.amount.amount, subs.sum { |s| s.amount.amount }, 0.0001,
                        "look_through=#{look_through}: #{klass.id}'s sub-classes did not sum to it"

        subs.each do |sub|
          positions = @statement.allocation_children("asset_sub_class", sub.id, look_through: look_through, parent: klass.id)
          assert_in_delta sub.amount.amount, positions.sum { |p| p.amount.amount }, 0.0001,
                          "look_through=#{look_through}: #{klass.id}/#{sub.id}'s positions did not sum to it"
          assert_equal positions.map(&:id).uniq, positions.map(&:id),
                       "look_through=#{look_through}: #{klass.id}/#{sub.id} listed a position twice"
        end
      end

      @statement.allocation_by("asset_sub_class", look_through: look_through).each do |sub|
        positions = @statement.allocation_children("asset_sub_class", sub.id, look_through: look_through)
        assert_in_delta sub.amount.amount, positions.sum { |p| p.amount.amount }, 0.0001,
                        "look_through=#{look_through}: #{sub.id}'s positions did not sum to it from the sub-class grouping"
      end
    end
  end

  # Negative control: with no account cash and each security in one account,
  # the bottom level is the holdings as they are, row for row.
  test "a portfolio with no account cash and one holding per security lists its holdings unchanged" do
    account = create_investment_account(balance: 3000, cash_balance: 0)
    big = create_classified_security(name: "Big", asset_class: "equity", asset_sub_class: "stock")
    small = create_classified_security(name: "Small", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: big, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: small, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    [ false, true ].each do |look_through|
      rows = @statement.allocation_children("asset_sub_class", "stock", look_through: look_through, parent: "equity")

      assert_equal [ [ big.id, "Big", 2000, BigDecimal("66.67") ], [ small.id, "Small", 1000, BigDecimal("33.33") ] ],
                   rows.map { |r| [ r.id, r.name, r.amount.amount, r.weight ] },
                   "look_through=#{look_through}"
      assert_empty @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: "liquidity"),
                   "look_through=#{look_through}: a cash position appeared with no cash to show"
    end
  end

  # A sector has no sub-sector here, and inventing one would be a different
  # chart. These render flat.
  test "the groupings that do not nest return no children" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    security = create_classified_security(sector: "Technology", region: "north_america")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    %w[sector region currency account security].each do |grouping|
      assert_empty @statement.allocation_children(grouping, "Technology"), "#{grouping} invented a child level"
    end
  end

  # #201 shipped this level FLAT, because the parents came from the constituents
  # while the children read the fund's own columns and the two contradicted each
  # other. #217 settled the product question -- show the constituents -- so both
  # levels now slice `look_through_rows` and the ladder opens again.
  #
  # This test asserted `assert_empty` until #217. It was right for the interim
  # state and is wrong for the decided one, so it is rewritten rather than
  # deleted: the guarantee it protects is not "no children" but "the children
  # belong to the parent above them".
  test "a looked-through asset class opens onto its constituents' sub-classes" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "SHR9", asset_class: "equity", asset_sub_class: "stock")
    create_classified_security(ticker: "BND9", asset_class: "fixed_income", asset_sub_class: "bond")
    fund = create_classified_security(ticker: "MIX9", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "SHR9", name: "A share", weight: 60)
    fund.constituents.create!(ticker: "BND9", name: "A bond", weight: 40)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    equity = @statement.allocation_children("asset_class", "equity", look_through: true).index_by(&:id)
    fixed = @statement.allocation_children("asset_class", "fixed_income", look_through: true).index_by(&:id)

    assert_equal [ "stock" ], equity.keys, "the equity portion opened onto the fund's own sub-class"
    assert_equal 600, equity["stock"].amount.amount.to_i
    assert_equal [ "bond" ], fixed.keys, "the bond portion had no children of its own"
    assert_equal 400, fixed["bond"].amount.amount.to_i
  end

  # The bottom of the ladder, which is the level look-through exists for: the
  # sub-class opens onto the CONSTITUENTS, named from the constituent row.
  test "a looked-through sub-class opens onto the constituents themselves" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    share = create_classified_security(ticker: "SHR8", asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "MIX8", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "SHR8", name: "A share", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    rows = @statement.allocation_children("asset_sub_class", "stock", look_through: true)

    # Keyed on the security the constituent RESOLVED to, not on its ticker, so
    # it can merge with the same security held directly. The label still comes
    # from the constituent row.
    assert_equal [ share.id ], rows.map(&:id), "the bottom row was the fund, not what it holds"
    assert_equal "A share", rows.first.name, "the row was not named from the constituent"
    assert_equal 1000, rows.first.amount.amount.to_i
  end

  # One exposure is one row however it is reached. Holding a share directly AND
  # inside a fund used to render it twice -- the direct row keyed on
  # `security_id`, the constituent row on its ticker -- which is the one case
  # none of the tests above covered, and it made the bottom level overstate the
  # number of positions while each row understated the exposure.
  test "a security held directly and through a fund is one row, not two" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    share = create_classified_security(ticker: "SHR9", asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "MIX9", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "SHR9", name: "A share", weight: 100)
    Holding.create!(account: account, security: share, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 600, amount: 600, currency: "USD")

    rows = @statement.allocation_children("asset_sub_class", "stock", look_through: true)

    assert_equal [ share.id ], rows.map(&:id), "the same exposure rendered as two rows"
    assert_equal 1000, rows.first.amount.amount.to_i,
                 "400 held directly plus 600 through the fund is one 1,000 exposure"
    assert_equal share.name.presence || share.ticker, rows.first.name,
                 "a position held directly is named by its own security, not by a fund's label for it"
  end

  # A directly held position must not vanish when the toggle goes on.
  test "a non-fund holding still appears in the looked-through ladder" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    direct = create_classified_security(ticker: "DIR1", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: direct, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    rows = @statement.allocation_children("asset_sub_class", "stock", look_through: true)

    assert_equal [ direct.id ], rows.map(&:id), "a directly held position was dropped by look-through"
    assert_equal 1000, rows.first.amount.amount.to_i
  end

  # A fund whose constituent weights sum to zero has no usable split, so
  # `constituent_weights_for` returns nothing and the fund falls back to ONE row
  # for itself, from its own columns -- at the bottom level as well as above it.
  # The rows are present, so this is not the "no constituents" path the non-fund
  # test above already covers.
  test "a fund whose constituent weights sum to zero is its own bottom row" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "ZSH1", asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "ZFND1", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "ZSH1", name: "A share", weight: 0)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    stock = @statement.allocation_children("asset_sub_class", "stock", look_through: true, parent: "equity")
    etf = @statement.allocation_children("asset_sub_class", "etf", look_through: true, parent: "equity")

    assert_empty stock, "a zero-weight constituent was given a share of the fund"
    assert_equal [ fund.id ], etf.map(&:id), "the fund did not fall back to a row for itself"
    assert_equal 1000, etf.first.amount.amount.to_i
  end

  # A "top holdings" feed can stop at 80. The unlisted 20 is not the listed
  # names' to carry: spreading it pro rata showed each of them at 1.25 times its
  # real share (#269). It is the fund's unlisted remainder, so it is filed as
  # unclassified at every level, and each level still adds up to the fund.
  test "a fund listing 80% of its holdings shows the other 20% as unclassified at every level" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    first = create_classified_security(ticker: "PSH1", asset_class: "equity", asset_sub_class: "stock")
    second = create_classified_security(ticker: "PSH2", asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "PFND1", name: "Partial Fund", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "PSH1", name: "First share", weight: 50)
    fund.constituents.create!(ticker: "PSH2", name: "Second share", weight: 30)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    classes = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)
    assert_equal 800, classes["equity"].amount.amount.to_i, "the listed 80% is 800 of the fund, not all of it"
    assert_equal 200, classes[InvestmentStatement::UNCLASSIFIED].amount.amount.to_i,
                 "the unlisted 20% was spread over the listed names instead of shown"

    equity_subs = @statement.allocation_children("asset_class", "equity", look_through: true).index_by(&:id)
    unclassified_subs = @statement.allocation_children("asset_class", InvestmentStatement::UNCLASSIFIED, look_through: true).index_by(&:id)
    assert_equal 800, equity_subs["stock"].amount.amount.to_i
    assert_equal 200, unclassified_subs[InvestmentStatement::UNCLASSIFIED].amount.amount.to_i

    stock = @statement.allocation_children("asset_sub_class", "stock", look_through: true, parent: "equity").index_by(&:id)
    assert_equal 500, stock[first.id].amount.amount.to_i, "50 of the fund is 500, not 50/80 of it"
    assert_equal 300, stock[second.id].amount.amount.to_i, "30 of the fund is 300, not 30/80 of it"

    remainder = @statement.allocation_children(
      "asset_sub_class", InvestmentStatement::UNCLASSIFIED, look_through: true, parent: InvestmentStatement::UNCLASSIFIED
    )
    assert_equal 1, remainder.size, "the remainder is one row for the fund"
    assert_equal 200, remainder.first.amount.amount.to_i
    assert_equal I18n.t("models.investment_statement.unlisted_constituents", fund: "Partial Fund"), remainder.first.name

    assert_equal 1000, classes.values.sum { |s| s.amount.amount }.to_i, "the levels no longer add up to the fund"
  end

  # Where "short of 100" starts. Rounding drift is not a remainder: a list at
  # 99.00 or above is the whole fund and is normalised against its own sum, as
  # before. Below it, the shortfall is shown.
  test "a list summing to 99.00 is the whole fund, with no remainder" do
    classes = asset_classes_for_listed_weights(60, BigDecimal("39.00"))

    assert_nil classes[InvestmentStatement::UNCLASSIFIED], "rounding drift at 99.00 was shown as a remainder"
    assert_equal 1000, classes["equity"].amount.amount.to_i
  end

  test "a list summing to 98.99 leaves 1.01% of the fund unlisted" do
    classes = asset_classes_for_listed_weights(60, BigDecimal("38.99"))

    assert_equal BigDecimal("10.10"), classes[InvestmentStatement::UNCLASSIFIED].amount.amount
    assert_equal BigDecimal("989.90"), classes["equity"].amount.amount
  end

  # Out of scope for #269, and pinned so it stays that way: a list over 100
  # (overlapping share classes, leverage) is still divided by its own sum, so
  # the listed names are scaled down and nothing is left over.
  test "a list over 100 is still divided by its own sum" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    first = create_classified_security(ticker: "OVR1", asset_class: "equity", asset_sub_class: "stock")
    second = create_classified_security(ticker: "OVR2", asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "OVRF", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "OVR1", name: "First", weight: 60)
    fund.constituents.create!(ticker: "OVR2", name: "Second", weight: 60)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    stock = @statement.allocation_children("asset_sub_class", "stock", look_through: true, parent: "equity").index_by(&:id)
    classes = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 500, stock[first.id].amount.amount.to_i
    assert_equal 500, stock[second.id].amount.amount.to_i
    assert_nil classes[InvestmentStatement::UNCLASSIFIED], "an over-100 list left a remainder"
  end

  # A sub-class NAME is not unique across asset classes -- `unclassified` is
  # reachable from every one of them -- so the bottom level has to be told which
  # branch it hangs from. Without it, opening equity's `unclassified` also lists
  # fixed income's, and the level reports more money than the child above it.
  test "an unclassified sub-class opens onto its own asset class only" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    # asset_class set, asset_sub_class left blank -> UNCLASSIFIED in both classes.
    share = create_classified_security(ticker: "UEQ1", asset_class: "equity")
    bond = create_classified_security(ticker: "UFI1", asset_class: "fixed_income")
    Holding.create!(account: account, security: share, date: Date.current, qty: 1, price: 600, amount: 600, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")

    [ false, true ].each do |look_through|
      rows = @statement.allocation_children(
        "asset_sub_class", InvestmentStatement::UNCLASSIFIED,
        look_through: look_through, parent: "equity"
      )

      assert_equal [ share.id ], rows.map(&:id),
                   "look_through=#{look_through}: fixed income's unclassified position leaked into equity's"
      assert_equal 600, rows.sum { |r| r.amount.amount }.to_i,
                   "look_through=#{look_through}: the bottom level reported more than its parent holds"
    end
  end

  # `build_segments` drops a non-positive ROW, which is right for a row but
  # makes the levels disagree: a sub-class holding +1,000 and -500 nets to 500
  # one level up, while the bottom level -- where they are two rows -- drops the
  # negative and reports 1,000. A negative amount is corrupt data (upsert_all
  # bypasses Holding's validations), so it is excluded before anything sums.
  test "a corrupt negative holding is excluded at every level, not just the bottom" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    good = create_classified_security(ticker: "POS1", asset_class: "equity", asset_sub_class: "stock")
    bad = create_classified_security(ticker: "NEG1", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: good, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    corrupt = Holding.create!(account: account, security: bad, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    # Holding validates a non-negative amount, so reproduce the only way one
    # lands in production: a write that skips validation.
    corrupt.update_columns(amount: -500)

    [ false, true ].each do |look_through|
      # The TOP level too, not just the two below it. The first pass at this
      # routed the child paths through the positive filter and left the segment
      # builders on the unfiltered holdings, so the ladder still disagreed with
      # itself -- one level up from where the test was looking (CodeRabbit).
      top = @statement.allocation_by("asset_class", look_through: look_through)
      equity = top.find { |r| r.id == "equity" }
      parent = @statement.allocation_children("asset_class", "equity", look_through: look_through)
      stock = parent.find { |r| r.id == "stock" }
      bottom = @statement.allocation_children(
        "asset_sub_class", "stock", look_through: look_through, parent: "equity"
      )

      assert_equal 1000, equity.amount.amount.to_i,
                   "look_through=#{look_through}: the top-level segment netted the corrupt row in"
      assert_equal 1000, stock.amount.amount.to_i,
                   "look_through=#{look_through}: the negative row netted against the good one a level up"
      assert_equal 1000, bottom.sum { |r| r.amount.amount }.to_i,
                   "look_through=#{look_through}: the bottom level disagreed with its parent"
      assert_equal [ good.id ], bottom.map(&:id),
                   "look_through=#{look_through}: the corrupt position was still listed"
    end
  end

  # The property #201's defect actually broke: a level accounts for all of the
  # level above it.
  test "looked-through children sum to their parent" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "SHR7", asset_class: "equity", asset_sub_class: "stock")
    create_classified_security(ticker: "ETF7", asset_class: "equity", asset_sub_class: "etf")
    fund = create_classified_security(ticker: "MIX7", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "SHR7", name: "A share", weight: 70)
    fund.constituents.create!(ticker: "ETF7", name: "A nested fund", weight: 30)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    parent = @statement.allocation_by("asset_class", look_through: true).find { |s| s.id == "equity" }
    children = @statement.allocation_children("asset_class", "equity", look_through: true)

    assert_equal parent.amount.amount, children.sum { |c| c.amount.amount },
                 "the sub-class level did not account for all of its parent"
  end

  # An ambiguous constituent (#214) has no resolved Security, so it is
  # UNCLASSIFIED at both levels -- but it is still NAMED, because the label comes
  # from the constituent row rather than from the listing we could not choose.
  test "an ambiguous constituent is unclassified at both levels and still named" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL7", exchange_operating_mic: "XLON", asset_class: "equity")
    create_classified_security(ticker: "DUAL7", exchange_operating_mic: "XNAS", asset_class: "fixed_income")
    fund = create_classified_security(ticker: "AMB7", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL7", name: "Dual listing", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    children = @statement.allocation_children("asset_class", InvestmentStatement::UNCLASSIFIED, look_through: true)
    rows = @statement.allocation_children("asset_sub_class", InvestmentStatement::UNCLASSIFIED, look_through: true)

    assert_equal [ InvestmentStatement::UNCLASSIFIED ], children.map(&:id)
    assert_equal 1000, children.first.amount.amount.to_i, "an ambiguous constituent lost its value"
    assert_equal "Dual listing", rows.first.name,
                 "the row fell back to the ticker instead of the constituent's own name"
  end

  # The design claim of #217 is that no ladder level costs a query: every level
  # slices one memoised row set, built from reads the parent segments already
  # paid for. Measured as ONE fund against THREE so the comparison isolates fund
  # count rather than a dozen unrelated first-call costs.
  test "opening the looked-through ladder does not add a query per fund" do
    account = create_investment_account(balance: 5000, cash_balance: 0)
    add_laddered_fund(account, 0)

    one = capture_sql_queries { drill_whole_ladder(InvestmentStatement.new(@family)) }.size

    add_laddered_fund(account, 1)
    add_laddered_fund(account, 2)

    statement = InvestmentStatement.new(@family)
    three = capture_sql_queries { drill_whole_ladder(statement) }.size

    assert_not_empty statement.allocation_children("asset_class", "equity", look_through: true),
                     "the ladder returned nothing, so the query count means nothing"
    assert_equal one, three,
                 "tripling the funds changed the query count, so a level is deriving per fund"
  end

  # ---------------------------------------- #214 ambiguous constituent tickers

  # `securities` allows one ticker on several exchanges, and the resolver used
  # `index_by`, which keeps whichever row Postgres returned last. The surviving
  # row supplied the asset class the fund's slice was filed under, so the same
  # portfolio could classify the same money differently on two runs while the
  # total stayed right.
  #
  # The household's own position is the best evidence of which listing is meant.
  test "a colliding ticker resolves to the listing the family holds" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    held = create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON",
                                      asset_class: "fixed_income", asset_sub_class: "bond")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS",
                               asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "FUND1", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)

    Holding.create!(account: account, security: held, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 2000, segments["fixed_income"].amount.amount.to_i,
                 "the fund's slice was not filed under the listing the family holds"
    assert_nil segments["equity"], "the fund's own class survived a look-through"
  end

  # No held position to decide it, so the honest answer is no answer. Asserts
  # UNCLASSIFIED rather than "not equity", so the test does not depend on which
  # row Postgres happens to return.
  test "a colliding ticker the family does not hold is left unclassified" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON",
                               asset_class: "fixed_income", asset_sub_class: "bond")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS",
                               asset_class: "equity", asset_sub_class: "stock")
    fund = create_classified_security(ticker: "FUND2", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 1000, segments[InvestmentStatement::UNCLASSIFIED].amount.amount.to_i,
                 "an ambiguous constituent was filed under one of the candidates"
    assert_nil segments["fixed_income"]
    assert_nil segments["equity"]
  end

  # The guard against reading "exclude" as "drop". Excluding the value would
  # shrink the portfolio by the weight of every colliding ticker.
  test "an ambiguous constituent still counts toward the total" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON", asset_class: "fixed_income")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS", asset_class: "equity")
    fund = create_classified_security(ticker: "FUND3", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    with_lt = @statement.allocation_by("asset_class", look_through: true).sum { |seg| seg.amount.amount }
    without = @statement.allocation_by("asset_class").sum { |seg| seg.amount.amount }

    assert_equal without, with_lt, "look-through changed the portfolio total"
    assert_equal 1000, with_lt.to_i
  end

  # Holding BOTH candidates is still ambiguous: owning the London and the New
  # York line says nothing about which one the fund reported.
  test "holding both candidates does not resolve the ambiguity" do
    account = create_investment_account(balance: 3000, cash_balance: 0)
    a = create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON", asset_class: "fixed_income")
    b = create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS", asset_class: "equity")
    fund = create_classified_security(ticker: "FUND4", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    [ a, b ].each { |sec| Holding.create!(account: account, security: sec, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD") }
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 1000, segments[InvestmentStatement::UNCLASSIFIED].amount.amount.to_i,
                 "the fund's slice was resolved although both listings are held"
  end

  # A single match is untouched, so the fix is not "never resolve".
  test "a constituent with one listing still resolves" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "SOLO", exchange_operating_mic: "XNAS", asset_class: "fixed_income")
    fund = create_classified_security(ticker: "FUND5", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "SOLO", name: "Only listing", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 1000, segments["fixed_income"].amount.amount.to_i
  end

  # The two cases stay distinct: a ticker we have never heard of is not the same
  # as one we have heard of twice, and only the second is worth telling the user.
  test "a constituent with no security row is unclassified and raises no issue" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    fund = create_classified_security(ticker: "FUND6", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "NOSUCH", name: "Unknown", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class", look_through: true).index_by(&:id)

    assert_equal 1000, segments[InvestmentStatement::UNCLASSIFIED].amount.amount.to_i
    assert_empty @statement.data_quality_issues.select { |i| i.kind == :ambiguous_constituent },
                 "an unknown ticker was reported as an ambiguity"
  end

  test "an ambiguous constituent is named in data quality" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON", asset_class: "fixed_income")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS", asset_class: "equity")
    fund = create_classified_security(ticker: "FUND7", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    issue = @statement.data_quality_issues.find { |i| i.kind == :ambiguous_constituent }

    assert_not_nil issue, "an ambiguous constituent was resolved silently"
    assert_equal fund, issue.security, "the row does not name the fund the user actually holds"
    assert_equal [ "DUAL" ], issue.detail
  end

  # `current_holdings` returns a row per (account, security), so a fund held in
  # two accounts produced two identical rows naming the same fund and the same
  # tickers. The ambiguity belongs to the fund's constituents -- resolved once
  # for the whole portfolio -- not to the position (CodeRabbit, #220).
  #
  # Asserts the DELTA: the same fund in ONE account already yields one row, so
  # the count is only meaningful measured against the two-account case.
  test "a fund held in two accounts is reported once, not once per position" do
    first = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON", asset_class: "fixed_income")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS", asset_class: "equity")
    fund = create_classified_security(ticker: "TWICE", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "DUAL", name: "Dual listing", weight: 100)
    Holding.create!(account: first, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    one_account = InvestmentStatement.new(@family).data_quality_issues.count { |i| i.kind == :ambiguous_constituent }
    assert_equal 1, one_account, "the single-account case is not one row, so the assertion below means nothing"

    second = create_investment_account(balance: 1000, cash_balance: 0)
    Holding.create!(account: second, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    issues = InvestmentStatement.new(@family).data_quality_issues.select { |i| i.kind == :ambiguous_constituent }

    assert_equal 1, issues.size, "the same fund was reported once per account position"
    assert_equal fund, issues.first.security
    assert_nil issues.first.holding,
               "an ambiguity is a property of the fund, so it should name no single position"
  end

  # A fund reporting the same ticker in two cases is one ambiguous ticker.
  test "a constituent ticker differing only in case is reported once" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XLON", asset_class: "fixed_income")
    create_classified_security(ticker: "DUAL", exchange_operating_mic: "XNAS", asset_class: "equity")
    fund = create_classified_security(ticker: "CASED", asset_class: "equity", asset_sub_class: "etf")
    fund.constituents.create!(ticker: "dual", name: "Lower case", weight: 50)
    fund.constituents.create!(ticker: "DUAL", name: "Upper case", weight: 50)
    Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    issue = InvestmentStatement.new(@family).data_quality_issues.find { |i| i.kind == :ambiguous_constituent }

    assert_equal [ "DUAL" ], issue.detail, "the same ticker was listed twice because of its case"
  end

  test "account cash is the residual, converted per account" do
    account = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: "EUR"))
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 550, amount: 550, currency: "USD",
                    account_provider: provider)

    liquidity = @statement.allocation_by("asset_class").find { |s| s.id == "liquidity" }
    cash_sub = @statement.allocation_children("asset_class", "liquidity").find { |s| s.id == "cash" }
    position = @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity").find { |s| s.id == "cash" }

    [ liquidity, cash_sub, position ].each_with_index do |segment, level|
      assert_in_delta 550, segment&.amount&.amount.to_f, 0.0001, "level #{level}"
    end

    assert_in_delta 1100, @statement.allocation_by("account").sole.amount.amount, 0.0001
  end

  # The security grouping's Cash row, the kind grouping's cash and the Cash
  # sub-class are one figure. The third account sits below its holdings, so a
  # global residual (1,300) would disagree with the per-account rule (1,500).
  test "the security grouping's cash row is the same cash every grouping files" do
    first = create_investment_account(balance: 3000, cash_balance: 1000)
    create_investment_account(balance: 500, cash_balance: 500)
    margin = create_investment_account(balance: 800, cash_balance: -200)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: margin, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    security_cash = @statement.allocation_by("security").find { |s| s.id == "cash" }
    kind_cash = @statement.allocation_by("kind").find { |s| s.id == "cash" }
    sub_class_cash = @statement.allocation_by("asset_sub_class").find { |s| s.id == "cash" }

    assert_equal 1500, @statement.send(:account_cash_total)
    [ security_cash, kind_cash, sub_class_cash ].each_with_index do |segment, index|
      assert_equal 1500, segment&.amount&.amount, "segment #{index} did not file the account cash"
    end
  end

  test "every classification grouping is reachable through allocation_by" do
    %w[asset_class asset_sub_class sector region].each do |grouping|
      assert_includes InvestmentStatement::ALLOCATION_GROUPINGS, grouping
      assert_nothing_raised { @statement.allocation_by(grouping) }
    end
  end

  test "totals cache invalidates when family currency changes" do
    create_investment_account(balance: 500)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    dummy_result = { contributions: 0, withdrawals: 0, buys: 0, sells: 0, dividends: 0, interest: 0, fees: 0, trades_count: 0 }
    InvestmentStatement::Totals.expects(:new).twice.returns(stub(call: dummy_result))

    statement = InvestmentStatement.new(@family)
    statement.totals(period: period)

    @family.update!(currency: "EUR")
    InvestmentStatement.new(@family.reload).totals(period: period)
  end

  # Two parcels of one security, materialised the way a sync does: 60 bought on
  # 2024-01-10 at $12 and 40 on 2024-03-05 at $20 (blended $15.20), then 40 sold
  # on 2024-06-01 at $25 and priced at $30 the day after. Average cost relieves
  # the sale at the blend, so every figure below follows from $15.20, not from
  # either parcel's own price.
  test "investment statement figures on the two-parcel fixture" do
    travel_to Time.zone.local(2024, 6, 2, 12) do
      account, security, sale = materialize_two_parcel_example(first_parcel_label: "Buy")

      assert_equal 12, cost_basis_on(account, security, Date.new(2024, 3, 4)), "the first parcel alone"
      assert_equal BigDecimal("15.2"), cost_basis_on(account, security, Date.new(2024, 5, 31)), "both parcels, before the sale"
      assert_equal BigDecimal("15.2"), cost_basis_on(account, security, Date.new(2024, 6, 1)), "the sale relieves at the blend"

      row = @statement.holdings_table_rows.first
      assert_equal 60, row.qty
      assert_equal Money.new(BigDecimal("15.2"), "USD"), row.avg_cost
      assert_not row.missing_cost_basis
      # 60 x $30 = $1,800 against 60 x $15.20 = $912.
      assert_equal Money.new(1800, "USD"), row.unrealized.current
      assert_equal Money.new(912, "USD"), row.unrealized.previous
      assert_equal 888, @statement.unrealized_gains

      # 40 x $25 = $1,000 against 40 x $15.20 = $608.
      gain = sale.realized_gain_loss
      assert_equal Money.new(1000, "USD"), gain.current
      assert_equal Money.new(608, "USD"), gain.previous
      assert_equal Money.new(392, "USD"), gain.value

      realized = @statement.realized_gains(period: Period.custom(start_date: Date.new(2024, 6, 1), end_date: Date.new(2024, 6, 30)))
      assert_equal 1, realized.trade_count
      assert_equal 392, realized.net
      assert_equal({}, realized.excluded_trades)
    end
  end

  # The same fixture with the first parcel transferred in rather than bought.
  # Its cost is unknown, and today that makes the whole position unknown on
  # every date it is held: the $20 parcel's own price is not applied to the
  # transferred units, and the sale is excluded rather than measured.
  test "investment statement figures on the two-parcel fixture with the first parcel transferred in" do
    travel_to Time.zone.local(2024, 6, 2, 12) do
      account, security, sale = materialize_two_parcel_example(first_parcel_label: Trade::TRANSFER_LABEL)

      assert_nil cost_basis_on(account, security, Date.new(2024, 3, 4))
      assert_nil cost_basis_on(account, security, Date.new(2024, 5, 31)), "not the $20 parcel's price"
      assert_nil cost_basis_on(account, security, Date.new(2024, 6, 2))

      row = @statement.holdings_table_rows.first
      assert_equal 60, row.qty
      assert_nil row.avg_cost
      assert_nil row.unrealized
      assert row.missing_cost_basis
      assert_equal 0, @statement.unrealized_gains

      assert_nil sale.realized_gain_loss
      assert_equal :missing_cost_basis, sale.realized_gain_loss_unavailable_reason

      realized = @statement.realized_gains(period: Period.custom(start_date: Date.new(2024, 6, 1), end_date: Date.new(2024, 6, 30)))
      assert_equal 0, realized.trade_count
      assert_equal({ missing_cost_basis: 1 }, realized.excluded_trades)
    end
  end

  # A margin balance or an unsettled buy puts portfolio value (960) below the
  # holdings (1000): the residual is negative, so there is no cash row.
  test "allocation shows no cash row when cash is negative" do
    account = create_investment_account(balance: 960, cash_balance: -40, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")
    Holding.create!(account: account, security: security, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")

    allocation = @statement.allocation

    assert_equal %w[VOO], allocation.map(&:ticker), "negative cash must not produce a cash row"
    assert_in_delta 100.0, allocation.first.weight, 0.01
  end

  # A portfolio of cash alone is all cash, as every other grouping reports it,
  # rather than an empty allocation.
  test "allocation of a portfolio holding only cash is one cash row" do
    create_investment_account(balance: 2000, cash_balance: 2000, currency: "USD")

    allocation = @statement.allocation

    assert_equal [ [ "CASH", Money.new(2000, "USD"), BigDecimal("100") ] ], allocation.map { |row| [ row.ticker, row.amount, row.weight ] }
    assert_equal @statement.allocation_by("asset_class").map(&:amount), allocation.map(&:amount)
  end

  # Characterisation: every field the dashboard's investment summary, the
  # Reports investment section and the printed report read from a top_holdings
  # row, on a portfolio with account cash and one security in two accounts and
  # two currencies. Allocation's own cash row must leave all of it unchanged.
  test "top_holdings reports the same rows to its callers whatever allocation adds" do
    usd = create_investment_account(balance: 3000, cash_balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")
    nameless = Security.create!(ticker: "NONAME")
    Holding.create!(account: usd, security: voo, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: voo, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "EUR")
    Holding.create!(account: usd, security: nameless, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")

    top = @statement.top_holdings(limit: 5)

    # Portfolio 3000 + 1100 = 4100. VOO 1000 + 1100 = 2100 (51.22%); NONAME 1000 (24.39%).
    assert_equal [ [ voo, "VOO", "Vanguard S&P 500", Money.new(2100, "USD"), BigDecimal("51.22") ],
                   [ nameless, "NONAME", "NONAME", Money.new(1000, "USD"), BigDecimal("24.39") ] ],
                 top.map { |row| [ row.security, row.ticker, row.name, row.amount_money, row.weight ] }
    assert_equal top.map(&:weight), @statement.allocation.first(2).map(&:weight),
                 "allocation's security rows carry the weights top_holdings reports"
  end

  # The position groupings cut one portfolio three ways, so each must add up to
  # the same money as the classification groupings. The shape they could
  # disagree on: one security in two accounts and two currencies, account cash
  # in both currencies, a negative cash account, a cash security and a coin.
  # Cash goes where each grouping files it: inside its account, under its
  # account's currency, and under the cash kind.
  test "account, currency and kind each sum to the portfolio, with cash where each files it" do
    usd = create_investment_account(balance: 2500, cash_balance: 500, currency: "USD")
    eur = create_investment_account(balance: 1200, cash_balance: 200, currency: "EUR")
    create_investment_account(balance: 0, cash_balance: -100, currency: "USD")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    coin = Security.create!(ticker: "BTCUSD", name: "Bitcoin", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    euro_cash = Security.cash_for(eur)
    Holding.create!(account: usd, security: stock, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: usd, security: coin, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    Holding.create!(account: eur, security: stock, date: Date.current, qty: 1, price: 800, amount: 800, currency: "EUR")
    Holding.create!(account: eur, security: euro_cash, date: Date.current, qty: 200, price: 1, amount: 200, currency: "EUR")

    assert_equal %w[security asset_class asset_sub_class sector region tag account currency kind], InvestmentStatement::ALLOCATION_GROUPINGS

    figures = ->(by) { @statement.allocation_by(by).map { |s| [ s.id, s.amount.amount.to_f.round(2) ] } }

    # Each account at its balance: USD 1500 + 500 + 500 cash; EUR (800 + 200 + 200) * 1.1.
    assert_equal [ [ usd.id.to_s, 2500.0 ], [ eur.id.to_s, 1320.0 ] ], figures.call("account")
    # The two-account stock splits by the currency each position is priced in;
    # each account's cash joins its own currency, and the negative one is left out.
    assert_equal [ [ "USD", 2500.0 ], [ "EUR", 1320.0 ] ], figures.call("currency")
    # The two-account stock is one standard figure (1500 + 880); cash is the euro
    # cash security (220) plus both accounts' positive cash (500 + 220).
    assert_equal [ [ "standard", 2380.0 ], [ "cash", 940.0 ], [ "crypto", 500.0 ] ], figures.call("kind")

    portfolio = @statement.allocation_by("asset_class").sum { |s| s.amount.amount }
    assert_in_delta 3820, portfolio, 0.001, "precondition: the classification grouping measures the whole portfolio"
    assert_in_delta @statement.portfolio_value, portfolio, 0.001

    %w[security account currency kind].each do |by|
      segments = @statement.allocation_by(by)
      assert_in_delta portfolio, segments.sum { |s| s.amount.amount }, 0.001, "#{by} did not add up to the portfolio"
      assert_in_delta 100.0, segments.sum(&:weight), 0.01, "#{by} weights must sum to 100"
      assert_empty @statement.allocation_children(by, segments.first.id), "#{by} invented a child level"
    end
  end

  # The currency grouping is the currency a position is priced in, not the
  # currency of the account holding it; account cash is the account's currency.
  # Only a provider's import keeps a row priced in another currency current, so
  # the account is provider-linked.
  test "a position priced in another currency than its account groups under its own currency" do
    account = create_investment_account(balance: 1600, cash_balance: 500, currency: "USD")
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    asml = create_classified_security(ticker: "ASML1")
    Holding.create!(account: account, security: asml, date: Date.current, qty: 2, price: 500, amount: 1000, currency: "EUR",
                    account_provider: provider)

    assert_equal [ [ "EUR", 1100.0 ], [ "USD", 500.0 ] ],
                 @statement.allocation_by("currency").map { |s| [ s.id, s.amount.amount.to_f.round(2) ] }
  end

  # Same per-row rule as the classification ladder: a negative amount is corrupt
  # data (upsert_all skips Holding's validations) and must not net against a good
  # row before the grouping sums.
  test "a corrupt negative holding nets into neither the currency nor the kind grouping" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    good = create_classified_security(ticker: "POS2")
    bad = create_classified_security(ticker: "NEG2")
    Holding.create!(account: account, security: good, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    corrupt = Holding.create!(account: account, security: bad, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    corrupt.update_columns(amount: -500)

    assert_equal [ [ "USD", 1000 ] ], @statement.allocation_by("currency").map { |s| [ s.id, s.amount.amount.to_i ] }
    assert_equal [ [ "standard", 1000 ] ], @statement.allocation_by("kind").map { |s| [ s.id, s.amount.amount.to_i ] }
  end

  # The security grouping is #allocation as segments: one per security, keyed
  # by its id, and the cash row keyed `cash`.
  test "allocation_by security is the allocation roll-up, cash row included" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(name: "Held", asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("security")

    assert_equal [ [ security.id, "Held", 1000, BigDecimal("66.67") ], [ "cash", I18n.t("models.investment_statement.cash"), 500, BigDecimal("33.33") ] ],
                 segments.map { |s| [ s.id, s.name, s.amount.amount.to_i, s.weight ] }
  end

  # Segments are sorted largest first in every grouping, so cash larger than a
  # holding ranks above it here as it does under kind or account. #allocation
  # itself still lists cash last.
  test "the security grouping ranks the cash row by size" do
    account = create_investment_account(balance: 4000, cash_balance: 3000)
    security = create_classified_security(name: "Held", asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_equal [ security.id, "cash" ], @statement.allocation.map { |row| row.cash? ? "cash" : row.security.id }, "precondition: allocation lists cash last"
    assert_equal [ [ "cash", 3000 ], [ security.id, 1000 ] ],
                 @statement.allocation_by("security").map { |s| [ s.id, s.amount.amount.to_i ] }
  end

  # A segment carries no trend, so building one must not pay for the cost-basis
  # lookups behind it.
  test "the security grouping computes no trends" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    Holding.any_instance.expects(:trend).never

    assert_equal [ security.id, "cash" ], @statement.allocation_by("security").map(&:id)
  end

  # A grouping name comes from a query string, and a request without one shows
  # the default, so anything that is not a grouping is the security roll-up
  # rather than an error.
  test "an unknown or missing grouping is the security roll-up" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    by_security = @statement.allocation_by("security")
    assert_not_equal by_security.map(&:id), @statement.allocation_by("asset_class").map(&:id), "precondition: the groupings differ"

    [ "nonsense", nil, "" ].each do |by|
      assert_equal by_security, @statement.allocation_by(by), "#{by.inspect} did not fall back to the security roll-up"
    end
    assert_equal "cash", by_security.last.id
  end

  # Positions with no stored basis take their cost from the trade history,
  # which the table reads for every holding in one query rather than two per
  # row (Holding.preload_avg_costs).
  test "holdings_table_rows reads the trade-history cost of every holding in one query" do
    account = create_investment_account(balance: 10_000)
    3.times do |i|
      security = Security.create!(ticker: "T#{i}", name: "Traded #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
      create_trade_for(account: account, security: security, qty: 10, price: 60 + i * 10, date: 1.day.ago.to_date)
    end
    @statement.current_holdings.to_a

    rows = nil
    queries = Holding.uncached { capture_sql_queries { rows = @statement.holdings_table_rows } }

    assert_equal 1, queries.grep(/FROM "trades"|JOIN trades/).size, "one batched cost query, not two per holding"
    assert_equal({ "T0" => 60, "T1" => 70, "T2" => 80 }, rows.to_h { |row| [ row.ticker, row.avg_cost.amount.to_i ] })
    assert rows.none?(&:missing_cost_basis)
  end

  # The dashboard and the report read unrealized_gains_trend before
  # top_holdings on one statement, so the gains read the trade-history cost
  # the same batched way, and top_holdings reuses it.
  test "unrealized gains read the trade-history cost of every holding in one query" do
    account = create_investment_account(balance: 10_000)
    3.times do |i|
      security = Security.create!(ticker: "G#{i}", name: "Gain #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
      create_trade_for(account: account, security: security, qty: 10, price: 60 + i * 10, date: 1.day.ago.to_date)
    end
    cost_queries = ->(statement, &read) do
      statement.current_holdings.to_a
      Holding.uncached { capture_sql_queries { read.call(statement) } }.grep(/FROM "trades"|JOIN trades/).size
    end

    counts = %i[unrealized_gains unrealized_gains_trend].to_h do |method|
      [ method, cost_queries.call(InvestmentStatement.new(@family, user: nil)) { |s| s.public_send(method) } ]
    end
    assert_equal({ unrealized_gains: 1, unrealized_gains_trend: 1 }, counts)

    trend = nil
    statement = InvestmentStatement.new(@family, user: nil)
    dashboard = cost_queries.call(statement) { |s| trend = s.unrealized_gains_trend; s.top_holdings(limit: 5) }
    assert_equal 1, dashboard, "top_holdings must reuse the cost the gains read"

    # 3000 held at a cost of 600 + 700 + 800
    assert_equal Money.new(3000), trend.current
    assert_equal Money.new(2100), trend.previous
    assert_in_delta 900, statement.unrealized_gains, 0.001
  end

  # The Value column sums every position, so a Day change built from only the
  # positions with a previous snapshot says so, with how many it covers.
  test "holdings_table_rows marks a day change that covers only some positions" do
    security = Security.create!(ticker: "HALF", name: "Half covered")
    with_snapshot = create_investment_account(balance: 1_000)
    without_snapshot = create_investment_account(balance: 1_000)
    Holding.create!(account: with_snapshot, security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: with_snapshot, security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: without_snapshot, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    row = @statement.holdings_table_rows.find { |r| r.ticker == "HALF" }

    assert_equal Money.new(20, "USD"), row.day_change.value
    assert_equal [ 1, 2 ], [ row.day_change_positions, row.positions.size ]
    assert row.day_change_partial?

    Holding.create!(account: without_snapshot, security: security, date: 1.day.ago.to_date, qty: 9, price: 100, amount: 900, currency: "USD")
    full = InvestmentStatement.new(@family, user: nil).holdings_table_rows.find { |r| r.ticker == "HALF" }
    assert_not full.day_change_partial?, "every position has a snapshot"
  end
  test "holdings table rows with the same figure keep a fixed order in both directions" do
    account = create_investment_account(balance: 10_000)
    %w[Beta Alpha Gamma].each_with_index do |name, i|
      security = Security.create!(ticker: "TIE#{i}", name: name)
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    end

    asc = @statement.holdings_table_rows(sort: "value", dir: "asc").map(&:name)
    desc = @statement.holdings_table_rows(sort: "value", dir: "desc").map(&:name)

    assert_equal %w[Alpha Beta Gamma], asc
    assert_equal %w[Alpha Beta Gamma], desc, "ties break by name in both directions"
  end

  # Pins top_holdings and allocation on a portfolio that exercises every path
  # the shared roll-up takes: a stored basis, the trade-history fallback, a
  # position with no basis, an internal movement, a security held in two
  # accounts and a corrupt negative row.
  test "top_holdings and allocation keep their figures on a mixed portfolio" do
    ira = create_investment_account(balance: 6000, cash_balance: 500)
    taxable = create_investment_account(balance: 3000)
    stored = Security.create!(ticker: "STO", name: "Stored")
    traded = Security.create!(ticker: "TRD", name: "Traded")
    moved = Security.create!(ticker: "MOV", name: "Moved")
    corrupt = Security.create!(ticker: "BAD", name: "Corrupt")

    Holding.create!(account: ira, security: stored, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD", cost_basis: 50, cost_basis_locked: true)
    Holding.create!(account: taxable, security: stored, date: Date.current, qty: 5, price: 100, amount: 500, currency: "USD")
    Holding.create!(account: ira, security: traded, date: Date.current, qty: 10, price: 120, amount: 1200, currency: "USD")
    create_trade_for(account: ira, security: traded, qty: 10, price: 80, date: 1.day.ago.to_date)
    Holding.create!(account: taxable, security: moved, date: Date.current, qty: 20, price: 100, amount: 2000, currency: "USD")
    create_trade_for(account: taxable, security: moved, qty: 20, price: 90, date: 1.day.ago.to_date)
      .entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
    Holding.create!(account: taxable, security: corrupt, date: Date.current, qty: 1, price: 300, amount: 300, currency: "USD")
      .update_columns(amount: -300)

    figures = ->(rows) { rows.map { |r| [ r.ticker, r.amount.amount.to_i, r.weight.to_f, r.trend&.current&.amount&.to_i, r.trend&.previous&.amount&.to_i ] } }

    # Denominator: 4700 of holdings plus 4300 of account cash (IRA 6000 - 2200,
    # taxable 3000 - 2500, the corrupt row excluded) = 9000.
    expected = [
      [ "MOV", 2000, 22.22, nil, nil ],
      [ "STO", 1500, 16.67, 1000, 500 ],
      [ "TRD", 1200, 13.33, 1200, 800 ]
    ]
    assert_equal expected, figures.call(InvestmentStatement.new(@family, user: nil).top_holdings)
    assert_equal expected.first(2), figures.call(InvestmentStatement.new(@family, user: nil).top_holdings(limit: 2))
    assert_equal expected + [ [ "CASH", 4300, 47.78, nil, nil ] ], figures.call(InvestmentStatement.new(@family, user: nil).allocation)
  end


  test "gains series cache key changes when a holding's cost basis is edited by hand" do
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "AAPL", name: "Apple")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days

    gains_before = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    # HoldingsController#update writes the holding alone: no sync completes
    # and the account row is untouched, so the family key does not move.
    travel 1.second do
      holding.set_manual_cost_basis!(90)
    end

    gains_after = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    # The value series used to keep its key here, because it reads balances.
    # It no longer does: every series is trimmed by provider holdings (P30),
    # so every key carries the holdings version, and a manual cost-basis
    # edit, rare and made by hand, costs the value charts one cache miss.
    assert_not_equal gains_before, gains_after, "a cost-basis edit must not keep serving the gains built before it"
  end

  test "every series cache key changes with the history trim, and the series is trimmed by it" do
    create_investment_account(balance: 1000)
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    earliest = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    common_statement = InvestmentStatement.new(@family)
    common_statement.stubs(:series_history_start).returns(:common)
    common = kinds.index_with { |kind| common_statement.send(:series_cache_key, kind, period) }

    kinds.each { |kind| assert_not_equal earliest[kind], common[kind], "#{kind} key must carry the trim" }

    Balance::LinkedInvestmentSeriesNormalizer.expects(:trim_to_supported_history)
      .with(anything, has_entries(history_start: :common)).returns(:trimmed)
    Rails.cache.stubs(:fetch).yields
    common_statement.send(:fetch_series, :value, period) { |builder| builder.balance_series }
  end

  test "every series cache key changes when a provider is unlinked" do
    account = create_investment_account(balance: 1000)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    Holding.create!(account: account, account_provider: provider, security: Security.create!(ticker: "LNK", name: "Linked"),
                    date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    travel 1.second do
      Holding.where(account_provider_id: provider.id).update_all(account_provider_id: nil)
      account.account_providers.reload.destroy_all
      account.update!(plaid_account_id: nil, simplefin_account_id: nil)
    end
    after = kinds.index_with { |kind| InvestmentStatement.new(@family.reload).send(:series_cache_key, kind, period) }

    kinds.each { |kind| assert_not_equal before[kind], after[kind], "#{kind} key must move on unlink" }
  end

  test "gains series cache key changes when a holding is deleted" do
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "AAPL", name: "Apple")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days

    before = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)
    holding.destroy!
    after = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    assert_not_equal before, after
  end

  test "every series cache key changes when a holding is deleted" do
    # Every series is trimmed to the supported-history start, which provider
    # holdings decide (P30), so the value and holdings-value charts depend on
    # holding rows too, not only the gains series.
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "MSFT", name: "Microsoft")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    holding.destroy!
    after = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }

    kinds.each do |kind|
      assert_not_equal before[kind], after[kind], "the #{kind} series must not keep its pre-deletion start date"
    end
  end

  test "a security whose holdings carry no value is omitted from top_holdings and allocation" do
    account = create_investment_account(balance: 1000, cash_balance: 0, currency: "USD")
    priced = Security.create!(ticker: "AAPL", name: "Apple")
    unpriced = Security.create!(ticker: "NOPX", name: "Not Yet Priced")

    Holding.create!(
      account: account, security: priced, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    # A position with no price yet: qty is real, amount is 0.
    Holding.create!(
      account: account, security: unpriced, date: Date.current,
      qty: 10, price: 0, amount: 0, currency: "USD"
    )

    assert_equal %w[AAPL], @statement.top_holdings(limit: 5).map(&:ticker)
    assert_equal %w[AAPL], @statement.allocation.map(&:ticker)
    assert_in_delta 100.0, @statement.allocation.sum(&:weight), 0.01
  end

  test "a negative row does not net against the same security held in another account" do
    # current_holdings is DISTINCT ON (account_id, security_id), so one security
    # held in two accounts yields two rows. A corrupt negative row in one must
    # not net against the good row in the other before the value is taken.
    ira = create_investment_account(balance: 1000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: ira, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )
    Holding.insert_all([ {
      account_id: taxable.id, security_id: security.id, date: Date.current,
      qty: -2, price: 250, amount: -500, currency: "USD",
      created_at: Time.current, updated_at: Time.current
    } ])

    # Trades give both rows a cost basis. Without them Holding#trend is nil,
    # and the trend half of the filtering would go unexercised.
    create_trade_for(account: ira, security: security, qty: 5, price: 200)
    create_trade_for(account: taxable, security: security, qty: 2, price: 250)

    top = @statement.top_holdings(limit: 5)

    assert_equal %w[AAPL], top.map(&:ticker)
    assert_equal Money.new(1000, "USD"), top.first.amount_money
    assert_in_delta 100.0, top.first.weight, 0.01
    # Netting the bad row in would give current 500 against previous 1500.
    assert_equal Money.new(1000, "USD"), top.first.trend.current
    assert_equal Money.new(1000, "USD"), top.first.trend.previous
    assert_equal Money.new(1000, "USD"), @statement.allocation.first.amount
  end

  test "a rolled-up return is measured over the holdings whose cost basis is known" do
    ira = create_investment_account(balance: 1000, currency: "USD")
    taxable = create_investment_account(balance: 2000, currency: "USD")
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: ira, security: aapl, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD",
      cost_basis: 80, cost_basis_locked: true
    )
    # Same security, no stored cost basis and no trades: avg_cost is nil.
    Holding.create!(
      account: taxable, security: aapl, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    Holding.create!(
      account: taxable, security: msft, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )

    aapl_row, msft_row = @statement.top_holdings(limit: 2)

    assert_equal "AAPL", aapl_row.ticker
    assert_equal Money.new(2000, "USD"), aapl_row.amount_money, "the amount counts every holding"
    assert_equal Money.new(1000, "USD"), aapl_row.trend.current, "the return covers only the holding with a known cost"
    assert_equal Money.new(800, "USD"), aapl_row.trend.previous
    assert_in_delta 25.0, aapl_row.trend.percent, 0.01

    assert_equal "MSFT", msft_row.ticker
    assert_nil msft_row.trend, "no known cost basis, no return"
  end

  test "allocation issues no per-holding trade queries when cost basis is stored" do
    account = create_investment_account(balance: 3000, currency: "USD")
    3.times do |i|
      Holding.create!(
        account: account, security: Security.create!(ticker: "STK#{i}", name: "Stock #{i}"),
        date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD",
        cost_basis: 90, cost_basis_locked: true
      )
    end

    queries = capture_sql_queries { @statement.allocation }

    assert_equal 3, @statement.allocation.size
    assert_empty queries.grep(/FROM "trades"/), "Holding#trend must read the stored cost basis, not fall back to trades"
  end

  test "previous_holdings loads the prior snapshot of every holding in one query" do
    ira = create_investment_account(balance: 5000)
    taxable = create_investment_account(balance: 3000)
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    [ [ ira, aapl, 10 ], [ ira, msft, 5 ], [ taxable, aapl, 4 ] ].each do |account, security, qty|
      Holding.create!(account: account, security: security, date: 2.days.ago.to_date, qty: qty, price: 100, amount: qty * 100, currency: "USD")
      Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: qty, price: 110, amount: qty * 110, currency: "USD")
      Holding.create!(account: account, security: security, date: Date.current, qty: qty, price: 120, amount: qty * 120, currency: "USD")
    end
    # A holding with no prior snapshot has no day change.
    only_today = Security.create!(ticker: "NEW", name: "New")
    Holding.create!(account: taxable, security: only_today, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    @statement.current_holdings.to_a
    queries = capture_sql_queries { @statement.previous_holdings; @statement.day_change }
    holdings_queries = queries.grep(/FROM "?holdings"?\b/)

    assert_equal 1, holdings_queries.size, "previous snapshots must come from one query, not one per holding"

    previous = @statement.previous_holdings
    current = @statement.current_holdings.index_by { |holding| [ holding.account_id, holding.security_id ] }
    assert_equal 3, previous.size
    assert_equal 1.day.ago.to_date, previous[current[[ ira.id, aapl.id ]].id].date
    assert_nil previous[current[[ taxable.id, only_today.id ]].id]

    # Same answer as the per-holding lookup, summed in family currency:
    # today 19 * 120 = 2280 vs yesterday 19 * 110 = 2090.
    day_change = @statement.day_change
    assert_equal Money.new(2280, "USD"), day_change.current
    assert_equal Money.new(2090, "USD"), day_change.previous
    per_holding = @statement.current_holdings.filter_map { |h| h.day_change }
    assert_equal per_holding.sum { |t| t.current.amount }, day_change.current.amount
  end

  test "value_series does not chart leading zeros before a linked account's first supported history" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    account = create_investment_account(balance: 1000)
    first_synced = 4.days.ago.to_date

    # Balance rows exist for every day (zeros before the connection), and the
    # first provider-sourced entry dates the real history.
    (0..10).each { |offset| create_balance(account, date: 10.days.ago.to_date + offset, amount: offset >= 6 ? 1000 : 0) }
    account.entries.create!(date: first_synced, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)

    assert_equal first_synced, series.values.first.date
    assert series.values.none? { |v| v.date < first_synced }
    assert_equal 1000, series.values.first.value.amount
  end

  test "a closed broker keeps its history before a newer broker's first activity" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older_start = 8.days.ago.to_date
    newer_start = 2.days.ago.to_date

    older = create_investment_account(balance: 500)
    newer = create_investment_account(balance: 1000)
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(older, date: date, amount: date >= older_start ? 500 : 0)
      create_balance(newer, date: date, amount: date >= newer_start ? 1000 : 0)
    end
    older.entries.create!(date: older_start, name: "Deposit", amount: -500, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: newer_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    # Closed before the newer broker's first activity: its cut-off is 4 days ago.
    older.update!(status: "disabled", disabled_at: 3.days.ago)

    [ :value_series, :holdings_value_series ].each do |kind|
      series = InvestmentStatement.new(@family).public_send(kind, period: period)
      by_date = series.values.index_by(&:date)

      assert_equal older_start, series.values.first.date, "#{kind} starts at the closed broker's first history"
      (older_start..4.days.ago.to_date).each do |date|
        assert_in_delta 500, by_date.fetch(date).value.amount, 0.001, "#{kind} on #{date} keeps the closed broker"
      end
      assert_in_delta 0, by_date.fetch(3.days.ago.to_date).value.amount, 0.001, "#{kind} after the cut-off"
      assert_in_delta 1000, by_date.fetch(Date.current).value.amount, 0.001
      # Dates before any broker's history are still trimmed.
      assert series.values.none? { |v| v.date < older_start }, "#{kind} charts no leading zeros"
    end
  end

  test "an open older broker keeps its history when a newer broker links" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older_start = 6.days.ago.to_date
    newer_start = 2.days.ago.to_date

    older = create_investment_account(balance: 500)
    newer = create_investment_account(balance: 1000)
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(older, date: date, amount: date >= older_start ? 500 : 0)
      create_balance(newer, date: date, amount: date >= newer_start ? 1000 : 0)
    end
    older.entries.create!(date: older_start, name: "Deposit", amount: -500, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: newer_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)
    by_date = series.values.index_by(&:date)

    assert_equal older_start, series.values.first.date
    assert_in_delta 500, by_date.fetch(3.days.ago.to_date).value.amount, 0.001, "before the newer broker linked"
    assert_in_delta 1500, by_date.fetch(Date.current).value.amount, 0.001
    assert series.values.none? { |v| v.date < older_start }
  end

  test "value, holdings value and gains series all trim at the earliest supported start" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older = create_investment_account(balance: 0)
    newer = create_investment_account(balance: 0)
    older.entries.create!(date: 6.days.ago.to_date, name: "Deposit", amount: -1, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: 2.days.ago.to_date, name: "Deposit", amount: -1, currency: "USD", source: "plaid", entryable: Transaction.new)

    values = (0..10).map do |offset|
      date = 10.days.ago.to_date + offset
      Series::Value.new(date: date, date_formatted: date.to_s, value: Money.new(offset, "USD"),
        trend: Trend.new(current: Money.new(offset, "USD"), previous: Money.new(offset, "USD"), favorable_direction: "up"))
    end
    built = Series.new(start_date: values.first.date, end_date: values.last.date, interval: "1 day", values: values, favorable_direction: "up")
    Balance::ChartSeriesBuilder.stubs(:new).returns(stub(balance_series: built, holdings_balance_series: built, gains_series: built))

    [ :value_series, :holdings_value_series, :gains_series ].each do |kind|
      series = InvestmentStatement.new(@family).public_send(kind, period: period)

      assert_equal 6.days.ago.to_date, series.start_date, kind
      assert_equal (6.days.ago.to_date..Date.current).to_a, series.values.map(&:date), kind
    end
  end

  test "holdings_table_rows measures a row's return over the positions whose cost basis is known" do
    ira = create_investment_account(balance: 5000, cash_balance: 500)
    taxable = create_investment_account(balance: 3000)
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(account: ira, security: aapl, date: 1.day.ago.to_date, qty: 10, price: 190, amount: 1900, currency: "USD", cost_basis: 150, cost_basis_locked: true)
    Holding.create!(account: ira, security: aapl, date: Date.current, qty: 10, price: 200, amount: 2000, currency: "USD", cost_basis: 150, cost_basis_locked: true)
    # No stored basis and no trades in the second account, so Holding#avg_cost
    # is nil there and that position is outside the row's return.
    Holding.create!(account: taxable, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: ira, security: msft, date: Date.current, qty: 4, price: 500, amount: 2000, currency: "USD", cost_basis: 400, cost_basis_locked: true)

    rows = @statement.holdings_table_rows

    assert_equal %w[AAPL MSFT], rows.map(&:ticker)
    aapl_row, msft_row = rows

    assert_equal 2, aapl_row.accounts_count
    assert_equal 15, aapl_row.qty
    assert_equal Money.new(3000, "USD"), aapl_row.amount_money
    assert aapl_row.missing_cost_basis, "one position has no known basis, so the row still warns"
    # Partial credit, the rule the unrealised-gains KPI and combined_holding_trend
    # already use (P28): cost and return cover the 10 shares whose basis is
    # known (2000 now against 1500 cost), not the 5 that have none.
    assert_equal Money.new(150, "USD"), aapl_row.avg_cost
    assert_equal Money.new(2000, "USD"), aapl_row.unrealized.current
    assert_equal Money.new(1500, "USD"), aapl_row.unrealized.previous
    assert_equal Money.new(500, "USD"), aapl_row.unrealized.value
    # Day change from the one position with a prior snapshot: 2000 vs 1900.
    assert_equal Money.new(100, "USD"), aapl_row.day_change.value

    assert_not msft_row.missing_cost_basis
    assert_equal Money.new(400, "USD"), msft_row.avg_cost
    assert_equal Money.new(400, "USD"), msft_row.unrealized.value
    assert_nil msft_row.day_change
    # Weights use the same denominator as top_holdings: max(8000, 5000).
    assert_in_delta 37.5, aapl_row.weight, 0.01
    assert_in_delta 25.0, msft_row.weight, 0.01
  end

  test "holdings_table_rows sorts by a whitelisted key and puts rows without the figure last" do
    account = create_investment_account(balance: 6000)
    with_basis = Security.create!(ticker: "BBB", name: "Beta")
    without_basis = Security.create!(ticker: "AAA", name: "Alpha")
    big = Security.create!(ticker: "CCC", name: "Gamma")

    Holding.create!(account: account, security: with_basis, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD", cost_basis: 800, cost_basis_locked: true)
    Holding.create!(account: account, security: without_basis, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: big, date: Date.current, qty: 1, price: 3000, amount: 3000, currency: "USD", cost_basis: 3500, cost_basis_locked: true)

    assert_equal %w[CCC AAA BBB], @statement.holdings_table_rows.map(&:ticker), "default is value desc"
    assert_equal %w[BBB AAA CCC], @statement.holdings_table_rows(sort: "value", dir: "asc").map(&:ticker)
    assert_equal %w[AAA BBB CCC], @statement.holdings_table_rows(sort: "name", dir: "asc").map(&:ticker)
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "name", dir: "desc").map(&:ticker)
    # Return: BBB +200, CCC -500, AAA unknown and therefore last both ways.
    assert_equal %w[BBB CCC AAA], @statement.holdings_table_rows(sort: "return", dir: "desc").map(&:ticker)
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "return", dir: "asc").map(&:ticker)
    assert_equal %w[CCC AAA BBB], @statement.holdings_table_rows(sort: "drop table", dir: "sideways").map(&:ticker), "unknown keys fall back to the default"
    assert_equal %w[BBB AAA CCC], @statement.holdings_table_rows(sort: "drop table", dir: "asc").map(&:ticker), "an unknown sort keeps a valid dir"
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "name", dir: "sideways").map(&:ticker), "an unknown dir keeps a valid sort"
  end

  test "holdings_table_rows issues no query per holding" do
    account = create_investment_account(balance: 10_000)
    5.times do |i|
      security = Security.create!(ticker: "S#{i}", name: "Security #{i}")
      Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: 1, price: 90, amount: 90, currency: "USD")
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD", cost_basis: 80)
    end
    @statement.current_holdings.to_a

    queries = capture_sql_queries { @statement.holdings_table_rows(sort: "day_change", dir: "desc") }

    assert_equal 1, queries.grep(/FROM "?holdings"?\b/).size, "only the previous-snapshot query may run"
    assert_empty queries.grep(/FROM "trades"|FROM "security_prices"/), "no cost-basis fallback or price lookups per row"
  end

  test "a security held in two currencies in one account keeps a day change per currency" do
    account = create_investment_account(balance: 10_000)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    security = Security.create!(ticker: "DUAL", name: "Dual listed")
    ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: Date.current, rate: 0.5)
    # The USD snapshot is older than the CAD one, so a lookup that ignored
    # currency would hand the USD row the newer CAD snapshot.
    { "USD" => [ 100, 130, 2 ], "CAD" => [ 200, 210, 1 ] }.each do |currency, (before, now, days_ago)|
      Holding.create!(account: account, account_provider: provider, security: security, date: days_ago.days.ago.to_date, qty: 1, price: before, amount: before, currency: currency)
        .update_columns(updated_at: days_ago.days.ago) # imported that day, not today
      Holding.create!(account: account, account_provider: provider, security: security, date: Date.current, qty: 1, price: now, amount: now, currency: currency)
    end

    current = @statement.current_holdings.sort_by(&:currency)
    assert_equal %w[CAD USD], current.map(&:currency), "both currencies' rows are current"

    changes = current.to_h { |holding| [ holding.currency, @statement.holding_day_change(holding) ] }

    assert_equal Money.new(100, "USD"), changes["USD"].previous
    assert_equal Money.new(30, "USD"), changes["USD"].value
    assert_equal Money.new(200, "CAD"), changes["CAD"].previous
    assert_equal Money.new(10, "CAD"), changes["CAD"].value
    current.each do |holding|
      assert_equal holding.day_change.value, @statement.holding_day_change(holding).value, "#{holding.currency} must match Holding#day_change"
    end

    # 130 + 210 CAD at 0.5 against 100 + 200 CAD at 0.5
    assert_equal Money.new(235), @statement.day_change.current
    assert_equal Money.new(200), @statement.day_change.previous
  end

  test "allocation_by groups the portfolio by account, currency and kind with weights summing to 100" do
    usd = create_investment_account(balance: 3000, cash_balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 2000, cash_balance: -50, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    stock = Security.create!(ticker: "AAPL", name: "Apple")
    coin = Security.create!(ticker: "BTCUSD", name: "Bitcoin", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    cash_security = Security.cash_for(eur)

    Holding.create!(account: usd, security: stock, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    Holding.create!(account: usd, security: coin, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: stock, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "EUR")
    Holding.create!(account: eur, security: cash_security, date: Date.current, qty: 500, price: 1, amount: 500, currency: "EUR")

    by_account = @statement.allocation_by(:account)
    assert_equal [ usd.id, eur.id ].map(&:to_s), by_account.map(&:id)
    assert_equal Money.new(3000, "USD"), by_account.first.amount
    assert_in_delta 100.0, by_account.sum(&:weight), 0.01

    by_currency = @statement.allocation_by("currency")
    # Account cash is balance less holdings, not cash_balance: the EUR account's
    # 2,000 balance less its 1,500 of holdings is 500 EUR of cash, whatever its
    # cash_balance of -50 says. USD: 1000 + 1000 holdings + 1000 cash = 3000;
    # EUR: (1000 + 500 + 500) * 1.1 = 2200.
    assert_equal %w[USD EUR], by_currency.map(&:id)
    assert_equal Money.new(3000, "USD"), by_currency.first.amount
    assert_in_delta 2200, by_currency.last.amount.amount, 0.001
    assert_in_delta 100.0, by_currency.sum(&:weight), 0.01

    by_kind = @statement.allocation_by(:kind).index_by(&:id)
    # standard: 1000 + 1100; cash: 1000 USD account cash + 550 EUR cash
    # security + 550 EUR account cash; crypto: 1000
    assert_equal %w[cash crypto standard], by_kind.keys.sort
    assert_in_delta 2100, by_kind["standard"].amount.amount, 0.001
    assert_in_delta 2100, by_kind["cash"].amount.amount, 0.001
    assert_in_delta 1000, by_kind["crypto"].amount.amount, 0.001
    assert_in_delta 100.0, by_kind.values.sum(&:weight), 0.01

    by_security = @statement.allocation_by("nonsense")
    assert_includes by_security.map(&:id), "cash", "an unknown grouping is the security roll-up, cash row included"
    assert_in_delta 100.0, by_security.sum(&:weight), 0.01
  end

  test "every allocation grouping measures the same portfolio" do
    # One account holding securities plus cash, one all-cash: the shape the
    # groupings could disagree on, since account grouping reads balances and
    # currency and kind read holdings plus each account's cash.
    mixed = create_investment_account(balance: 10_000, cash_balance: 2_000)
    create_investment_account(balance: 3_000, cash_balance: 3_000)
    security = create_portfolio_security
    Holding.create!(account: mixed, security: security, date: Date.current, qty: 80, price: 100, amount: 8_000, currency: "USD")

    totals = InvestmentStatement::ALLOCATION_GROUPINGS.to_h do |by|
      segments = @statement.allocation_by(by)
      assert_in_delta 100.0, segments.sum(&:weight), 0.01, "#{by} weights must sum to 100"
      [ by, segments.sum { |segment| segment.amount.amount } ]
    end

    assert_equal [ @statement.portfolio_value ], totals.values.uniq,
      "every grouping must add up to the portfolio value: #{totals.inspect}"
  end

  test "every grouping sums to the same total when an account has a balance and no holdings" do
    coherent = create_investment_account(balance: 3000, cash_balance: 1000)
    create_crypto_account(balance: 10_000, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: coherent, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")

    assert_every_grouping_and_level_sums_to 13_000
  end

  test "a cash_balance that is the whole balance is not counted twice" do
    account = create_investment_account(balance: 1500, cash_balance: 0)
    account.update_columns(cash_balance: 1500)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_every_grouping_and_level_sums_to 1500
  end

  test "account cash is the residual, converted per account, in both views and the account grouping" do
    account = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: "EUR"))
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 550, amount: 550, currency: "USD",
                    account_provider: provider)

    [ false, true ].each do |look_through|
      liquidity = @statement.allocation_by("asset_class", look_through: look_through).find { |s| s.id == "liquidity" }
      cash_sub = @statement.allocation_children("asset_class", "liquidity", look_through: look_through).find { |s| s.id == "cash" }
      position = @statement.allocation_children("asset_sub_class", "cash", look_through: look_through, parent: "liquidity").find { |s| s.id == "cash" }

      [ liquidity, cash_sub, position ].each_with_index do |segment, level|
        assert_in_delta 550, segment&.amount&.amount.to_f, 0.0001, "look_through=#{look_through} level #{level}"
      end
    end

    assert_in_delta 1100, @statement.allocation_by("account").sole.amount.amount, 0.0001
  end

  test "an account below its holdings contributes no cash and offsets no other account's cash" do
    margin_case_accounts

    assert_equal 500, @statement.allocation_by("security").find { |s| s.id == "cash" }&.amount&.amount
    assert_every_grouping_and_level_sums_to 2500

    InvestmentStatement::ALLOCATION_GROUPINGS.each do |by|
      assert @statement.allocation_by(by).all? { |s| s.amount.amount.positive? }, "#{by} has a non-positive segment"
    end
  end

  test "a corrupt negative holding does not inflate the account's cash" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    good = create_classified_security(ticker: "POS646", asset_class: "equity", asset_sub_class: "stock")
    bad = create_classified_security(ticker: "NEG646", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: good, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    corrupt = Holding.create!(account: account, security: bad, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    corrupt.update_columns(amount: -500)

    assert_equal 1000, @statement.send(:account_cash_total)
    assert_equal 1000, @statement.allocation_by("security").find { |s| s.id == "cash" }&.amount&.amount
    assert_equal 2000, @statement.allocation_by("currency").sum { |s| s.amount.amount }
    assert_equal 2000, @statement.allocation_by("account").sole.amount.amount
    assert_every_grouping_and_level_sums_to 2000
  end

  test "a coherent portfolio is unchanged" do
    first = create_investment_account(balance: 3000, cash_balance: 1000)
    second = create_investment_account(balance: 500, cash_balance: 500)
    stock = create_classified_security(ticker: "STK646", name: "Stock", asset_class: "equity", asset_sub_class: "stock", sector: "Technology", region: "north_america")
    bond = create_classified_security(ticker: "BND646", name: "Bond", asset_class: "fixed_income", asset_sub_class: "bond")
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: first, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")

    figures = ->(by) { @statement.allocation_by(by).map { |s| [ s.id, s.amount.amount.to_i, s.weight.to_f ] } }

    # The security grouping sorts its Cash row by value with the securities.
    assert_equal [ [ "cash", 1500, 42.86 ], [ stock.id, 1200, 34.29 ], [ bond.id, 800, 22.86 ] ], figures.("security")
    assert_equal [ [ "liquidity", 1500, 42.86 ], [ "equity", 1200, 34.29 ], [ "fixed_income", 800, 22.86 ] ], figures.("asset_class")
    assert_equal [ [ "unclassified", 2300, 65.71 ], [ "Technology", 1200, 34.29 ] ], figures.("sector")
    assert_equal [ [ first.id, 3000, 85.71 ], [ second.id, 500, 14.29 ] ], figures.("account")
    assert_equal [ [ "standard", 2000, 57.14 ], [ "cash", 1500, 42.86 ] ], figures.("kind")
    assert_equal [ [ "USD", 3500, 100.0 ] ], figures.("currency")
    assert_equal [ [ "STK646", 34.29 ], [ "BND646", 22.86 ] ], @statement.top_holdings.map { |h| [ h.ticker, h.weight.to_f ] }
    assert_every_grouping_and_level_sums_to 3500
  end

  test "a stale zero balance keeps the account in the account grouping" do
    account = create_investment_account(balance: 0, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_equal [ [ account.id.to_s, 1000 ] ], @statement.allocation_by("account").map { |s| [ s.id, s.amount.amount ] }
    assert_nil @statement.allocation_by("security").find { |s| s.id == "cash" }
    assert_every_grouping_and_level_sums_to 1000
  end

  test "top_holdings and allocation share the denominator in the mixed case" do
    first, = margin_case_accounts

    top = @statement.top_holdings.find { |h| h.ticker == first.ticker }
    allocated = @statement.allocation_by("security").find { |s| s.id == first.id }

    assert_in_delta 40.0, top.weight, 0.001
    assert_equal top.weight, allocated.weight
  end

  test "constituent resolution does not add a query per fund" do
    account = create_investment_account(balance: 5000)
    add_colliding_fund(account, 0)

    one_fund = capture_sql_queries { InvestmentStatement.new(@family).data_quality_issues(as_of: Date.current) }.size

    add_colliding_fund(account, 1)
    add_colliding_fund(account, 2)

    statement = InvestmentStatement.new(@family)
    three_funds = capture_sql_queries { statement.data_quality_issues(as_of: Date.current) }.size

    assert_equal 3, statement.data_quality_issues.count { |i| i.kind == :ambiguous_constituent },
                 "the three colliding funds were not all reported, so the query count means nothing"
    assert_equal one_fund, three_funds,
                 "tripling the funds changed the query count, so resolution is still per fund"
  end

  test "data_quality_issues flags missing cost basis, stale prices and unhealthy providers" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    fresh = Security.create!(ticker: "FRESH", name: "Fresh")
    stale = Security.create!(ticker: "STALE", name: "Stale")
    unpriced = Security.create!(ticker: "NOPX", name: "Unpriced")
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    cash = Security.cash_for(account)

    Security::Price.create!(security: fresh, date: as_of - 2.days, price: 10, currency: "USD")
    Security::Price.create!(security: stale, date: as_of - 6.days, price: 10, currency: "USD")
    Security::Price.create!(security: offline, date: as_of, price: 10, currency: "USD")

    # fresh: stored basis. stale: no stored basis but a buy trade computes one.
    # unpriced: nothing. moved: a buy plus a Transfer, which makes the cost
    # unknown by Holding#calculate_avg_cost's rule.
    moved = Security.create!(ticker: "MOVED", name: "Moved in")
    Security::Price.create!(security: moved, date: as_of, price: 10, currency: "USD")
    Holding.create!(account: account, security: fresh, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: account, security: stale, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")
    create_portfolio_trade(account: account, security: stale, qty: 1, price: 9, date: as_of - 10.days)
    Holding.create!(account: account, security: unpriced, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: account, security: moved, date: as_of, qty: 2, price: 10, amount: 20, currency: "USD")
    create_portfolio_trade(account: account, security: moved, qty: 1, price: 9, date: as_of - 10.days)
    create_portfolio_trade(account: account, security: moved, qty: 1, price: 9, date: as_of - 9.days, label: "Transfer")
    Holding.create!(account: account, security: offline, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: account, security: cash, date: as_of, qty: 100, price: 1, amount: 100, currency: "USD")

    issues = @statement.data_quality_issues(as_of: as_of)
    by_kind = issues.group_by(&:kind).transform_values { |list| list.map { |i| i.security.ticker } }

    assert_equal %w[MOVED NOPX], by_kind[:missing_cost_basis],
      "a buy trade means the basis is computable (STALE is not flagged); a Transfer makes it unknown (MOVED is)"
    assert_equal %w[NOPX STALE], by_kind[:stale_price]
    assert_includes by_kind[:provider], "OFFL"
    assert_not_includes issues.map { |i| i.security.ticker }, cash.ticker
    assert_equal as_of - 6.days, issues.find { |i| i.kind == :stale_price && i.security == stale }.detail
    assert_equal :offline, issues.find { |i| i.kind == :provider && i.security == offline }.detail
  end

  test "data_quality_issues flags a position that went below zero, with its account" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 3.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings

    issue = @statement.data_quality_issues.find { |i| i.kind == :negative_position }

    assert_equal [ security, account ], [ issue&.security, issue&.account ]
    assert_equal(-3, issue.detail.lowest_qty)
    assert_equal 3.days.ago.to_date, issue.detail.first_date
  end

  test "data_quality_issues still flags a negative position that later recovered" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 5.days.ago.to_date)
    create_portfolio_trade(account: account, security: security, qty: 5, price: 10, date: 2.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    assert_equal [ 2 ], @statement.current_holdings.where(security: security).pluck(:qty)

    issues = @statement.data_quality_issues.select { |i| i.kind == :negative_position }

    assert_equal [ [ security, -3 ] ], issues.map { |i| [ i.security, i.detail.lowest_qty ] }
  end

  test "data_quality_issues flags a negative position with no holding left today" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 5.days.ago.to_date)
    create_portfolio_trade(account: account, security: security, qty: 3, price: 10, date: 2.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    assert_empty @statement.current_holdings

    assert_equal [ [ :negative_position, security ] ], @statement.data_quality_issues.map { |i| [ i.kind, i.security ] }
  end

  # The batch reads every investment account at once; it must answer as
  # Account#negative_positions does for each, a linked account included.
  test "data_quality_issues reads negative positions as each account does, skipping linked accounts" do
    manual = create_investment_account(balance: 5000)
    other = create_investment_account(balance: 5000)
    linked = create_investment_account(balance: 5000)
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    AccountProvider.create!(account: linked, provider: item.coinstats_accounts.create!(name: "Linked", currency: "USD"))
    security = create_portfolio_security
    [ manual, other, linked ].each_with_index do |account, i|
      Holding.create!(account: account, security: security, date: (3 + i).days.ago.to_date, qty: 1, price: 10, amount: 10, currency: "USD")
        .update_columns(qty: -(i + 1), amount: -10 * (i + 1))
    end

    issues = InvestmentStatement.new(@family).data_quality_issues.select { |i| i.kind == :negative_position }

    expected = [ manual, other, linked ].flat_map { |account| account.negative_positions.map { |position| [ account, position ] } }
    assert_equal 2, expected.size, "the linked account reports none of its own"
    assert_equal expected.sort_by { |account, _| account.id }, issues.map { |i| [ i.account, i.detail ] }.sort_by { |account, _| account.id }
  end

  test "data_quality_issues issues a bounded number of queries" do
    account = create_investment_account(balance: 5000)
    6.times do |i|
      security = Security.create!(ticker: "Q#{i}", name: "Q #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    @statement.current_holdings.to_a

    queries = capture_sql_queries { @statement.data_quality_issues(as_of: Date.current) }
    # Four: the cost-basis preload, the read of which accounts use FIFO (these
    # holdings have no buy on record, so Holding.preload_avg_costs asks), the
    # latest prices, and one settings read for the enabled securities
    # providers, which is cached after the first. Then three for negative
    # positions: the investment accounts, and for this one account whether
    # it is linked and its holdings below zero.
    assert_operator queries.size, :<=, 7, "expected the cost-basis preload, FIFO accounts, latest prices, settings and negative-position queries only, got:\n#{queries.join("\n")}"
  end

  # With a securities provider configured, a healthy link is not flagged, so
  # the provider kind lists exactly the unhealthy ones. A price exactly
  # STALE_PRICE_AFTER_DAYS old is still fresh; one day older is stale.
  test "data_quality_issues flags only unhealthy providers, from the staleness boundary, in kind order" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    edge = Security.create!(ticker: "EDGE", name: "Edge")
    older = Security.create!(ticker: "OLDER", name: "Older")
    failing = Security.create!(ticker: "FAIL", name: "Failing", failed_fetch_count: 2)
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    unbased = Security.create!(ticker: "UNB", name: "Unbased")

    Security::Price.create!(security: edge, date: as_of - InvestmentStatement::STALE_PRICE_AFTER_DAYS.days, price: 10, currency: "USD")
    Security::Price.create!(security: older, date: as_of - (InvestmentStatement::STALE_PRICE_AFTER_DAYS + 1).days, price: 10, currency: "USD")
    [ failing, offline, unbased ].each do |security|
      Security::Price.create!(security: security, date: as_of, price: 10, currency: "USD")
    end
    [ edge, older, failing, offline ].each do |security|
      Holding.create!(account: account, security: security, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end
    Holding.create!(account: account, security: unbased, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")

    issues = @statement.data_quality_issues(as_of: as_of)

    assert_equal [
      [ :missing_cost_basis, "UNB", nil ],
      [ :stale_price, "OLDER", as_of - (InvestmentStatement::STALE_PRICE_AFTER_DAYS + 1).days ],
      [ :provider, "FAIL", :stale ],
      [ :provider, "OFFL", :offline ]
    ], issues.map { |i| [ i.kind, i.security.ticker, i.detail ] }
  end

  # Staleness is measured against as_of, so a price dated after as_of must not
  # make a past check look fresh. The same statement asked about today does
  # see the newer price, so the latest dates are not shared across as_of.
  test "data_quality_issues ignores prices dated after as_of" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current - 20.days
    masked = Security.create!(ticker: "MASK", name: "Masked")
    recent = Security.create!(ticker: "RCNT", name: "Recent")
    later_only = Security.create!(ticker: "LATE", name: "Later only")

    Security::Price.create!(security: masked, date: as_of - 6.days, price: 10, currency: "USD")
    Security::Price.create!(security: masked, date: as_of + 3.days, price: 10, currency: "USD")
    Security::Price.create!(security: recent, date: as_of - 1.day, price: 10, currency: "USD")
    Security::Price.create!(security: recent, date: as_of + 3.days, price: 10, currency: "USD")
    Security::Price.create!(security: later_only, date: Date.current, price: 10, currency: "USD")
    [ masked, recent, later_only ].each do |security|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }
    assert_equal [ [ "LATE", nil ], [ "MASK", as_of - 6.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] },
      "the price after as_of is ignored: MASK is stale from its earlier price, LATE has none on or before as_of, RCNT is fresh"

    today = @statement.data_quality_issues(as_of: Date.current).select { |i| i.kind == :stale_price }
    assert_equal [ [ "MASK", as_of + 3.days ], [ "RCNT", as_of + 3.days ] ], today.map { |i| [ i.security.ticker, i.detail ] },
      "asked about today, the same statement reads the newer prices"
  end

  # A provider that syncs holdings writes the position's price on the
  # holding itself (SimpleFIN, Plaid), often for a security with no price
  # rows of its own. That holding's date is a real quote date.
  test "data_quality_issues counts a provider-priced position's own date as a price" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider_account = item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = account.account_providers.create!(provider: provider_account)
    synced = Security.create!(ticker: "SYNC", name: "Synced by the provider")
    manual = Security.create!(ticker: "MANU", name: "No price at all")
    Holding.create!(account: account, security: synced, date: as_of, qty: 1, price: 123.45, amount: 123.45, currency: "USD",
                    cost_basis: 8, cost_basis_locked: true, account_provider: account_provider)
    Holding.create!(account: create_investment_account(balance: 5000), security: manual, date: as_of, qty: 1, price: 10,
                    amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }.map { |i| i.security.ticker }

    assert_equal %w[MANU], stale, "a holding the calculator priced is not a quote; the provider's is"
  end

  # A security with no healthy provider is flagged as such; with no prices
  # because of it, a second stale issue only repeats the same cause.
  test "data_quality_issues does not also flag a price as stale when the provider is the cause" do
    account = create_investment_account(balance: 5000)
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    Holding.create!(account: account, security: offline, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    issues = @statement.data_quality_issues(as_of: Date.current).map { |i| [ i.kind, i.security.ticker ] }

    assert_equal [ [ :provider, "OFFL" ] ], issues
  end

  test "data_quality_issues reads an as_of given as a time as its date" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    fresh = Security.create!(ticker: "FRESH", name: "Fresh")
    Security::Price.create!(security: fresh, date: Date.current, price: 10, currency: "USD")
    Holding.create!(account: account, security: fresh, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    assert_empty @statement.data_quality_issues(as_of: Time.current.end_of_day).select { |i| i.kind == :stale_price }
  end

  # A zero price is a placeholder, not a quote; the price importer skips it
  # when it picks a price, and so does freshness.
  test "data_quality_issues ignores zero price rows" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    placeholder = Security.create!(ticker: "ZERO", name: "Zero placeholder")
    Security::Price.create!(security: placeholder, date: as_of - 10.days, price: 10, currency: "USD")
    Security::Price.create!(security: placeholder, date: as_of, price: 0, currency: "USD")
    Holding.create!(account: account, security: placeholder, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "ZERO", as_of - 10.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # The price importer carries the last quote forward through recent days and
  # marks those rows provisional. Freshness is the last real quote, so a run
  # of carried-forward rows does not hide an old one.
  test "data_quality_issues measures freshness from real quotes, not carried-forward ones" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    carried = Security.create!(ticker: "CARRY", name: "Carried forward")
    Security::Price.create!(security: carried, date: as_of - 10.days, price: 10, currency: "USD")
    (0..2).each do |days_ago|
      Security::Price.create!(security: carried, date: as_of - days_ago.days, price: 10, currency: "USD", provisional: true, carried_forward: true)
    end
    Holding.create!(account: account, security: carried, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "CARRY", as_of - 10.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # Carried-forward rows older than the provisional lookback are stored
  # non-provisional, so they need their own mark to stay out of freshness.
  test "data_quality_issues does not count old carried-forward prices as quotes" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current - 8.days
    last_quote = Date.current - 15.days
    security = Security.create!(ticker: "GAPPED", name: "Gap filled")
    provider = mock
    provider.stubs(:fetch_security_prices).returns(Provider::Response.new(success?: true, error: nil, data: [
      OpenStruct.new(security: security, date: last_quote, price: 10, currency: "USD")
    ]))
    Security::Price::Importer.new(security: security, security_provider: provider, start_date: last_quote, end_date: Date.current).import_provider_prices
    Holding.create!(account: account, security: security, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    assert_not Security::Price.find_by!(security: security, date: as_of).provisional, "the precondition: the filled row at as_of is not provisional"
    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "GAPPED", last_quote ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # One account can hold the same security in two currencies. Without a cost
  # basis both are flagged, tied on everything but the holding, so the
  # holding id settles their order whatever order they arrive in.
  test "data_quality_issues orders one account's two holdings of a security by holding id" do
    account = create_investment_account(balance: 5000)
    security = Security.create!(ticker: "TWOCCY", name: "Two currencies")
    Security::Price.create!(security: security, date: Date.current, price: 10, currency: "USD")
    holdings = %w[USD CAD].map do |currency|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: currency)
    end
    expected = holdings.map(&:id).sort_by(&:to_s)
    # Only a provider import keeps both currencies as current holdings, so
    # the statement is handed both directly, in each order.
    Holding.preload_avg_costs(holdings)

    [ holdings, holdings.reverse ].each do |order|
      statement = InvestmentStatement.new(@family, user: nil)
      statement.stubs(:holdings_with_avg_costs).returns(order)
      ids = statement.data_quality_issues.select { |i| i.kind == :missing_cost_basis && i.security == security }.map { |i| i.holding.id }
      assert_equal expected, ids
    end
  end

  # Issues tied on kind and ticker still come out in one order whatever order
  # the holdings arrive in: by security id, then by the holding's account id.
  test "data_quality_issues orders ties by security id, then account id" do
    first_account = create_investment_account(balance: 5000)
    second_account = create_investment_account(balance: 5000)
    shared = Security.create!(ticker: "TIE", name: "Tied")
    dup_a = Security.create!(ticker: "DUP", name: "Dup A", exchange_operating_mic: "XNAS")
    dup_b = Security.create!(ticker: "DUP", name: "Dup B", exchange_operating_mic: "XNYS")
    Security::Price.create!(security: shared, date: Date.current, price: 10, currency: "USD")
    [ first_account, second_account ].each do |account|
      Holding.create!(account: account, security: shared, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    [ dup_a, dup_b ].each do |security|
      Holding.create!(account: first_account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end

    accounts_in_order = [ first_account, second_account ].map(&:id).sort_by(&:to_s)
    dups_in_order = [ dup_a, dup_b ].map(&:id).sort_by(&:to_s)
    key = ->(issues) do
      [
        issues.select { |i| i.kind == :missing_cost_basis }.map { |i| i.holding.account_id },
        issues.select { |i| i.kind == :stale_price }.map { |i| i.security.id }
      ]
    end

    holdings = @statement.holdings_with_avg_costs
    forward = key.call(@statement.data_quality_issues)

    reversed_statement = InvestmentStatement.new(@family, user: nil)
    reversed_statement.stubs(:holdings_with_avg_costs).returns(holdings.reverse)
    backward = key.call(reversed_statement.data_quality_issues)

    assert_equal [ accounts_in_order, dups_in_order ], forward
    assert_equal [ accounts_in_order, dups_in_order ], backward
  end

  private
    def materialize_two_parcel_example(first_parcel_label:)
      account = create_investment_account(balance: 1800)
      security = create_portfolio_security
      Security::Price.create!(security: security, date: Date.new(2024, 6, 2), price: 30, currency: "USD")

      create_portfolio_trade(account: account, security: security, qty: 60, price: 12, date: Date.new(2024, 1, 10), label: first_parcel_label)
      create_portfolio_trade(account: account, security: security, qty: 40, price: 20, date: Date.new(2024, 3, 5), label: "Buy")
      sale = create_portfolio_trade(account: account, security: security, qty: -40, price: 25, date: Date.new(2024, 6, 1), label: "Sell")

      Holding::Materializer.new(account, strategy: :forward).materialize_holdings

      [ account, security, sale.entryable ]
    end

    def cost_basis_on(account, security, date)
      account.holdings.find_by!(security: security, date: date).cost_basis
    end

    def establish_family_context
      Current.session = Session.create!(user: users(:empty))
    end

    def family_account
      create_portfolio_account(@family)
    end

    # A fund whose single constituent's ticker is listed on two exchanges, so
    # it cannot be resolved and is reported (#214).
    def add_colliding_fund(account, index)
      create_classified_security(ticker: "COLL#{index}", exchange_operating_mic: "XLON", asset_class: "equity")
      create_classified_security(ticker: "COLL#{index}", exchange_operating_mic: "XNAS", asset_class: "fixed_income")
      fund = create_classified_security(ticker: "MULTI#{index}", asset_class: "equity", asset_sub_class: "etf")
      fund.constituents.create!(ticker: "COLL#{index}", name: "Collision #{index}", weight: 100)
      Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
      fund
    end

    # A fund whose constituent sits in a different sub-class from the wrapper, so
    # the ladder has something to open onto.
    def add_laddered_fund(account, index)
      create_classified_security(ticker: "LSHR#{index}", asset_class: "equity", asset_sub_class: "stock")
      fund = create_classified_security(ticker: "LFND#{index}", asset_class: "equity", asset_sub_class: "etf")
      fund.constituents.create!(ticker: "LSHR#{index}", name: "Share #{index}", weight: 100)
      Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
      fund
    end

    # Walks every level the partial walks, so the measurement covers the whole
    # ladder rather than one call into it.
    def drill_whole_ladder(statement)
      statement.allocation_by("asset_class", look_through: true).each do |segment|
        children = statement.allocation_children("asset_class", segment.id, look_through: true)
        children.each { |child| statement.allocation_children("asset_sub_class", child.id, look_through: true) }
      end
    end

    # A 1,000 holding in one fund whose two listed constituents are both
    # classified equity, so anything outside `equity` is the unlisted remainder.
    def asset_classes_for_listed_weights(first_weight, second_weight)
      account = create_investment_account(balance: 1000, cash_balance: 0)
      first = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
      second = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
      fund = create_classified_security(asset_class: "equity", asset_sub_class: "etf")
      fund.constituents.create!(ticker: first.ticker, name: "First", weight: first_weight)
      fund.constituents.create!(ticker: second.ticker, name: "Second", weight: second_weight)
      Holding.create!(account: account, security: fund, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

      @statement.allocation_by("asset_class", look_through: true).index_by(&:id)
    end

    def create_classified_security(**attrs)
      Security.create!(
        { ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true }.merge(attrs)
      )
    end

    def create_investment_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Investment #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Investment.new
      )
    end

    def create_crypto_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Crypto #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Crypto.new
      )
    end

    # Account A holds 1,000 against a balance of 800 (margin); account B holds
    # 1,000 against 1,500. Returns the two securities.
    def margin_case_accounts
      margin = create_investment_account(balance: 800, cash_balance: -200)
      funded = create_investment_account(balance: 1500, cash_balance: 500)
      first = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
      second = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
      Holding.create!(account: margin, security: first, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
      Holding.create!(account: funded, security: second, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
      [ first, second ]
    end

    # Every grouping sums to `expected`, and so does every level of the
    # asset-class drill-down: each segment's children sum to the segment and each
    # child's positions sum to the child, with look-through off and on.
    def assert_every_grouping_and_level_sums_to(expected)
      sum = ->(segments) { segments.sum { |s| s.amount.amount } }

      InvestmentStatement::ALLOCATION_GROUPINGS.each do |by|
        assert_in_delta expected, sum.(@statement.allocation_by(by)), 0.0001, "#{by} does not sum to #{expected}"
      end

      [ false, true ].each do |look_through|
        context = "look_through=#{look_through}"
        classes = @statement.allocation_by("asset_class", look_through: look_through)
        assert_in_delta expected, sum.(classes), 0.0001, "#{context}: asset_class does not sum to #{expected}"

        classes.each do |klass|
          subs = @statement.allocation_children("asset_class", klass.id, look_through: look_through)
          assert_in_delta klass.amount.amount, sum.(subs), 0.0001, "#{context}: #{klass.id}'s sub-classes"

          subs.each do |sub|
            positions = @statement.allocation_children("asset_sub_class", sub.id, look_through: look_through, parent: klass.id)
            assert_in_delta sub.amount.amount, sum.(positions), 0.0001, "#{context}: #{klass.id}/#{sub.id}'s positions"
          end
        end

        sub_classes = @statement.allocation_by("asset_sub_class", look_through: look_through)
        assert_in_delta expected, sum.(sub_classes), 0.0001, "#{context}: asset_sub_class does not sum to #{expected}"
        sub_classes.each do |sub|
          positions = @statement.allocation_children("asset_sub_class", sub.id, look_through: look_through)
          assert_in_delta sub.amount.amount, sum.(positions), 0.0001, "#{context}: #{sub.id}'s positions"
        end
      end
    end

    # end_balance is a stored virtual column; with no flows, start_non_cash_balance
    # drives it (matching the period_return_trend tests above).
    def create_balance(account, date:, amount:, currency: "USD")
      account.balances.create!(
        date: date,
        balance: amount,
        currency: currency,
        start_non_cash_balance: amount
      )
    end

    # Investment income (dividends, interest) is recorded as a Trade with
    # qty: 0 and price: 0, matching Trade::CreateForm#create_income_trade.
    # A negative amount means cash coming in.
    def create_income_trade(account:, label:, amount:, date:)
      account.entries.create!(
        name: "#{label} #{SecureRandom.hex(3)}",
        amount: -amount.to_d.abs,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: Security.create!(ticker: "T#{SecureRandom.hex(8)}", name: "Test Security"),
          qty: 0,
          price: 0,
          currency: account.currency,
          investment_activity_label: label
        )
      )
    end

    def create_portfolio_security(ticker: "T#{SecureRandom.hex(6)}")
      Security.create!(ticker: ticker, name: "Test #{ticker}")
    end

    # Manual buy/sell (Trade::CreateForm) and provider trades. The manual form
    # folds the fee into the entry amount; pass `fee_in_amount: false` for the
    # Kraken / Binance-spot shape whose amount excludes it.
    def create_portfolio_trade(account:, security: create_portfolio_security, qty:, price:, fee: 0, label: nil, date: Date.current, fee_in_amount: true, excluded: false)
      label ||= qty.negative? ? "Sell" : "Buy"
      amount = qty.to_d * price.to_d
      amount += fee.to_d if fee_in_amount

      account.entries.create!(
        name: "#{label} #{security.ticker}",
        date: date,
        amount: amount,
        currency: account.currency,
        excluded: excluded,
        entryable: Trade.new(
          qty: qty,
          price: price,
          fee: fee,
          currency: account.currency,
          security: security,
          investment_activity_label: label
        )
      )
    end

    # Trading212 / IBKR / Questrade: a Transaction with the label and the
    # security id in extra. Negative amount = cash in.
    def create_income_transaction(account:, label:, amount:, security: create_portfolio_security, date: Date.current, extra_shape: :flat)
      extra = case extra_shape
      when :flat then { "security_id" => security.id }
      when :nested then { "security" => { "id" => security.id } }
      else {}
      end

      account.entries.create!(
        name: "#{label} from #{security.ticker}",
        date: date,
        amount: -amount.to_d.abs,
        currency: account.currency,
        entryable: Transaction.new(investment_activity_label: label, extra: extra)
      )
    end

    # PlaidAccount::Investments::TransactionsProcessor routes a cash dividend
    # through the trade path with quantity 0, so the amount is 0 * price = 0.
    def create_plaid_dividend_trade(account:, security: create_portfolio_security, price: 100, date: Date.current)
      account.entries.create!(
        name: "Dividend #{security.ticker}",
        date: date,
        amount: 0,
        currency: account.currency,
        entryable: Trade.new(qty: 0, price: price, fee: 0, currency: account.currency, security: security, investment_activity_label: "Dividend")
      )
    end

    def create_labelled_transaction(account:, label:, amount:, kind: "standard", date: Date.current, extra: {}, excluded: false)
      account.entries.create!(
        name: "#{label || 'Transaction'} #{SecureRandom.hex(2)}",
        date: date,
        amount: amount,
        currency: account.currency,
        excluded: excluded,
        entryable: Transaction.new(investment_activity_label: label, kind: kind, extra: extra)
      )
    end

    # A linked Transfer exactly as Transfer::Creator writes it: the outflow leg
    # is investment_contribution when the destination is an investment account,
    # the inflow leg is funds_movement, and optional fee legs point back at the
    # transfer through transfer_id.
    def create_linked_transfer(family:, from:, to:, amount:, date: Date.current, source_fee_amount: nil)
      Transfer::Creator.new(
        family: family,
        source_account_id: from.id,
        destination_account_id: to.id,
        date: date,
        amount: amount,
        source_fee_amount: source_fee_amount
      ).create
    end

    def july_2026
      Period.custom(start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 31))
    end

    # A Trade Republic connection with its Portfolio and Cash accounts both
    # linked, as account setup creates them. Returns the provider accounts.
    def create_split_trade_republic_connection
      @family.update!(currency: "EUR")
      item = TradeRepublicItem.create!(family: @family, name: "Trade Republic", currency: "EUR", phone_number: "+4917000#{rand(10**6)}")
      %w[portfolio cash].map do |kind|
        provider_account = item.trade_republic_accounts.create!(
          name: kind, kind: kind, trade_republic_account_id: "#{kind}:DESTMT", currency: "EUR", raw_timeline_payload: []
        )
        provider_account.ensure_account_provider!(Account.create_from_trade_republic_account(provider_account))
        provider_account.reload
      end
    end

    # The Cash account also reads the Portfolio's order executions, to book
    # their settlements, so the Portfolio syncs first.
    def sync_trade_republic(provider_account, events)
      provider_account.update!(raw_timeline_payload: events)
      TradeRepublicAccount::ActivitiesProcessor.new(provider_account.reload).process
    end

    def trade_republic_order(id:, quantity:, signed_amount:, date:)
      {
        id: id,
        timestamp: "#{date}T09:30:00Z",
        category: "orderExecution",
        title: "Core S&P 500 USD (Acc)",
        detail: {
          isin: "IE00B5BMR087", name: "Core S&P 500 USD (Acc)", quantity: quantity,
          amount: signed_amount.abs.to_s, signed_amount: signed_amount, currency: "EUR"
        }
      }
    end

    def create_trade(account:, qty:, amount:, date:)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: amount,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: Security.create!(ticker: "T#{SecureRandom.hex(8)}", name: "Test Security"),
          qty: qty,
          price: amount.to_d.abs / qty.to_d.abs,
          currency: account.currency
        )
      )
    end

    def create_trade_for(account:, security:, qty:, price:, date: Date.current)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: qty * price,
        date: date,
        currency: account.currency,
        entryable: Trade.new(security: security, qty: qty, price: price, currency: account.currency)
      )
    end
end
