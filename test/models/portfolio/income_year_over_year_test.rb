require "test_helper"

# Each security's last twelve months of income against the twelve before, and
# the cases where there is no year to compare with.
class Portfolio::IncomeYearOverYearTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @as_of = Date.new(2026, 9, 15)
    @previous_start = Date.new(2024, 9, 16)
  end

  # The plan's fixture: three years of quarterly payments, raised once a year.
  # The first year (0.80 a payment) is in neither window, so a comparison that
  # reached into it would not read 40 against 36.
  test "three years of quarterly payments compare the last twelve months with the twelve before" do
    hold @aapl, on: @previous_start
    { 2023 => 8, 2024 => 9, 2025 => 10 }.each do |year, amount|
      [ Date.new(year, 10, 15), Date.new(year + 1, 1, 15), Date.new(year + 1, 4, 15), Date.new(year + 1, 7, 15) ].each do |date|
        income_trade account: @account, date: date, amount: amount, security: @aapl
      end
    end

    change = change_for(@aapl)

    assert_equal :compared, change.status
    assert_equal BigDecimal(40), change.current
    assert_equal BigDecimal(36), change.previous
    assert_in_delta 0.1111, change.fraction.to_f, 0.0001
  end

  test "each window owns its boundary days and nothing outside them" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: @previous_start - 1, amount: 1_000, security: @aapl
    income_trade account: @account, date: @previous_start, amount: 3, security: @aapl
    income_trade account: @account, date: Date.new(2025, 9, 15), amount: 7, security: @aapl
    income_trade account: @account, date: Date.new(2025, 9, 16), amount: 11, security: @aapl
    income_trade account: @account, date: @as_of, amount: 13, security: @aapl

    change = change_for(@aapl)

    assert_equal BigDecimal(10), change.previous
    assert_equal BigDecimal(24), change.current
  end

  test "a cut in income is a negative change" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: Date.new(2025, 3, 1), amount: 40, security: @aapl
    income_trade account: @account, date: Date.new(2026, 3, 1), amount: 30, security: @aapl

    assert_in_delta(-0.25, change_for(@aapl).fraction.to_f, 0.0000001)
  end

  # Two payments against four is a purchase date, not a raise.
  test "a security first recorded partway through the previous year is not compared" do
    hold @aapl, on: @previous_start + 1
    income_trade account: @account, date: Date.new(2025, 6, 1), amount: 10, security: @aapl
    income_trade account: @account, date: Date.new(2026, 6, 1), amount: 40, security: @aapl

    change = change_for(@aapl)

    assert_equal :partial_year, change.status
    assert_nil change.fraction
    assert_equal BigDecimal(10), change.previous, "the figure is still reported, only the ratio is withheld"
  end

  test "a security recorded on the first day of the previous year is compared" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: Date.new(2025, 6, 1), amount: 10, security: @aapl
    income_trade account: @account, date: Date.new(2026, 6, 1), amount: 40, security: @aapl

    assert_equal :compared, change_for(@aapl).status
  end

  # Forty shares sold before the window and bought back inside it: an earlier
  # record is not a position.
  test "a security sold out before the previous year and bought back in it is not compared" do
    hold @aapl, on: @previous_start - 200
    hold @aapl, on: @previous_start - 5
    hold @aapl, on: @previous_start - 1, qty: 0
    hold @aapl, on: @previous_start + 60
    pay_both_years

    assert_equal :partial_year, change_for(@aapl).status
  end

  # Holdings rows are written daily, an emptied position's included, so a gap
  # is a provider that reports on sync days. A week covers one.
  test "the latest holdings row counts up to a week before the previous year began" do
    row = hold @aapl, on: @previous_start - Portfolio::IncomePerShare::HOLDINGS_GAP_DAYS
    pay_both_years
    assert_equal :compared, change_for(@aapl).status

    row.update!(date: row.date - 1)
    assert_equal :partial_year, change_for(@aapl).status
  end

  # Holdings are unique by currency too, so one day can have two rows.
  test "a position emptied in one currency and held in another is held" do
    usd = hold @aapl, on: @previous_start, qty: 0
    eur = usd.dup.tap { |row| row.update!(currency: "EUR", qty: 10) }
    pay_both_years
    assert_equal :compared, change_for(@aapl).status

    usd.update!(qty: 10)
    eur.update!(qty: 0)
    assert_equal :compared, change_for(@aapl).status, "whichever currency is the emptied one"

    usd.update!(qty: 0)
    assert_equal :partial_year, change_for(@aapl).status, "emptied in both"
  end

  # A linked account's holdings can start at the link while its trades go back
  # further.
  test "trades say what was held when no holdings row does" do
    trade 10, on: @previous_start - 90
    pay_both_years
    assert_equal :compared, change_for(@aapl).status

    trade(-10, on: @previous_start)
    assert_equal :partial_year, change_for(@aapl).status, "sold by the first day"
  end

  test "trades after the first day, or of another security, are not a position on it" do
    trade 10, on: @previous_start + 1
    trade 10, on: @previous_start - 90, security: @msft
    pay_both_years

    assert_equal :partial_year, change_for(@aapl).status
  end

  test "a position kept in one account does not vouch for another that paid" do
    other = create_portfolio_account(family: @family)
    hold @aapl, on: @previous_start
    pay_both_years
    assert_equal :compared, change_for(@aapl, accounts: [ @account, other ]).status

    income_trade account: other, date: Date.new(2026, 7, 1), amount: 9, security: @aapl
    assert_equal :partial_year, change_for(@aapl, accounts: [ @account, other ]).status, "bought there since"

    hold @aapl, on: @previous_start, account: other
    assert_equal :compared, change_for(@aapl, accounts: [ @account, other ]).status
  end

  test "another security's position does not vouch for this one" do
    hold @msft, on: @previous_start
    pay_both_years

    assert_equal :partial_year, change_for(@aapl).status
  end

  test "a previous year that paid nothing has no base to divide by" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: Date.new(2026, 6, 1), amount: 40, security: @aapl

    change = change_for(@aapl)

    assert_equal :no_base, change.status
    assert_nil change.fraction, "not infinity, and not 100%"
  end

  # Over -20, a rise to 40 divides to -300%: a raise reported as a cut.
  test "a previous year that netted negative has no base to divide by" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: Date.new(2025, 6, 1), amount: -20, security: @aapl
    income_trade account: @account, date: Date.new(2026, 6, 1), amount: 40, security: @aapl

    change = change_for(@aapl)

    assert_equal :no_base, change.status
    assert_nil change.fraction
    assert_equal BigDecimal(-20), change.previous
  end

  test "a missing exchange rate in either year withholds every comparison" do
    hold @aapl, on: @previous_start
    income_trade account: @account, date: Date.new(2025, 6, 1), amount: 10, security: @aapl
    income_trade account: @account, date: Date.new(2026, 6, 1), amount: 15, security: @aapl
    assert_equal :compared, change_for(@aapl).status, "the control: every rate is present"

    eur = create_portfolio_account(family: @family, currency: "EUR")
    unconvertible = income_trade account: eur, date: Date.new(2025, 7, 1), amount: 3, security: @msft
    assert_equal :rate_missing, change_for(@aapl, accounts: [ @account, eur ]).status

    unconvertible.update!(date: Date.new(2026, 7, 1))
    assert_equal :rate_missing, change_for(@aapl, accounts: [ @account, eur ]).status
  end

  private
    def hold(security, on:, qty: 10, account: @account)
      holding_snapshot account: account, date: on, qty: qty, price: 50, cost_basis: 40, security: security
    end

    def pay_both_years
      income_trade account: @account, date: Date.new(2025, 6, 1), amount: 10, security: @aapl
      income_trade account: @account, date: Date.new(2026, 6, 1), amount: 15, security: @aapl
    end

    def trade(qty, on:, security: @aapl)
      @account.entries.create!(
        name: "Trade", date: on, amount: qty * 50, currency: "USD",
        entryable: Trade.new(security: security, qty: qty, price: 50, currency: "USD", investment_activity_label: qty.positive? ? "Buy" : "Sell")
      )
    end

    def change_for(security, accounts: [ @account ])
      windows = [ @as_of, @as_of.prev_year ].map do |end_date|
        Portfolio::Performance.new(
          family: @family, account_ids: accounts.map(&:id),
          period: Period.custom(start_date: end_date.prev_year + 1.day, end_date: end_date)
        )
      end

      Portfolio::IncomeYearOverYear.new(current: windows.first, previous: windows.last, securities: [ security ]).change_for(security)
    end
end
