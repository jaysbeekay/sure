require "test_helper"

# What each payment came to per share, where the holdings history says how many
# shares it was paid on.
class Portfolio::IncomePerShareTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @paid_on = Date.new(2026, 6, 15)
  end

  test "a payment on a steady position is divided by the shares held before it" do
    hold_daily @aapl, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: BigDecimal("36.4"), security: @aapl

    assert_equal BigDecimal("0.91"), per_share(entry)
  end

  # Shares the payment itself bought were not paid on.
  test "shares bought on the pay date are not counted" do
    hold_daily @aapl, qty: 40
    hold @aapl, on: @paid_on, qty: 41
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_equal BigDecimal("0.5"), per_share(entry)
  end

  # Entitlement is fixed on an ex-date nobody records, so a share count that
  # moved before the payment leaves two answers and no way to choose.
  test "a position that changed inside the entitlement window has no per-share figure" do
    hold_daily @aapl, qty: 40
    @account.holdings.where(security: @aapl, date: (@paid_on - 10)..).update_all(qty: 50)
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_nil per_share(entry)
  end

  test "a change just outside the entitlement window does not matter, and one on its first day does" do
    window = Portfolio::IncomePerShare::ENTITLEMENT_DAYS
    hold_daily @aapl, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    hold @aapl, on: @paid_on - window - 1, qty: 7
    assert_equal BigDecimal("0.5"), per_share(entry)

    @account.holdings.find_by!(security: @aapl, date: @paid_on - window).update!(qty: 7)
    assert_nil per_share(entry)
  end

  # A newly linked account has holdings from the link only. They say what is
  # held now, not what was held at the ex-date.
  test "holdings that start inside the window leave the share count unknown" do
    hold @aapl, on: @paid_on - 2, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_nil per_share(entry)
  end

  # Holdings that stop before the payment say nothing about the days between.
  test "holdings must reach to within a week of the payment" do
    hold_daily @aapl, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl
    last_day = @paid_on - 1 - Portfolio::IncomePerShare::HOLDINGS_GAP_DAYS

    @account.holdings.where("date > ?", last_day).delete_all
    assert_equal BigDecimal("0.5"), per_share(entry)

    @account.holdings.where(date: last_day).delete_all
    assert_nil per_share(entry)
  end

  # IBKR books a payment in lieu beside the dividend, each for the shares it
  # covered: 60 and 40 on 100 shares is $1.00 a share, not $0.60 and $0.40.
  test "one day's payments are added up before they are divided" do
    hold_daily @aapl, qty: 100
    dividend = income_trade account: @account, date: @paid_on, amount: 60, security: @aapl
    in_lieu = income_transaction account: @account, date: @paid_on, amount: 40, extra: { "security_id" => @aapl.id }
    tax = income_trade account: @account, date: @paid_on, amount: -15, security: @aapl
    alone = income_trade account: @account, date: @paid_on + 1, amount: 30, security: @aapl
    hold @aapl, on: @paid_on, qty: 100

    figures = per_shares

    assert_equal [ BigDecimal(1), true ], [ figures[dividend.id].amount, figures[dividend.id].joint ]
    assert_equal figures[dividend.id], figures[in_lieu.id]
    assert_nil figures[tax.id]
    assert_equal [ BigDecimal("0.3"), false ], [ figures[alone.id].amount, figures[alone.id].joint ]
  end

  test "a payment given twice is counted once" do
    hold_daily @aapl, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_equal BigDecimal("0.5"), per_shares(times: 2)[entry.id].amount
    assert_equal false, per_shares(times: 2)[entry.id].joint
  end

  test "a position emptied before the window has no per-share figure" do
    hold_daily @aapl, qty: 0
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_nil per_share(entry)
  end

  # Holdings are unique by currency too: 40 beside 40 is a position of 80, or
  # one listed twice, and the rows do not say which.
  test "a position kept in two currencies has no per-share figure" do
    hold_daily @aapl, qty: 40
    @account.holdings.where(security: @aapl).to_a.each { |holding| holding.dup.update!(currency: "EUR") }
    entry = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl

    assert_nil per_share(entry)
  end

  test "a reversal has no per-share figure" do
    hold_daily @aapl, qty: 40
    entry = income_trade account: @account, date: @paid_on, amount: -20, security: @aapl

    assert_nil per_share(entry)
  end

  # Each payment is divided by its own account's shares of its own security.
  test "another account's shares and another security's are not counted" do
    other = create_portfolio_account(family: @family)
    hold_daily @aapl, qty: 40
    hold_daily @aapl, qty: 100, account: other
    hold_daily @msft, qty: 10
    first = income_trade account: @account, date: @paid_on, amount: 20, security: @aapl
    second = income_trade account: other, date: @paid_on, amount: 20, security: @aapl
    third = income_trade account: @account, date: @paid_on, amount: 20, security: @msft

    figures = per_shares(accounts: [ @account, other ])

    assert_equal BigDecimal("0.5"), figures[first.id].amount
    assert_equal BigDecimal("0.2"), figures[second.id].amount
    assert_equal BigDecimal(2), figures[third.id].amount
  end

  private
    def hold(security, on:, qty:, account: @account)
      holding_snapshot account: account, date: on, qty: qty, price: 50, cost_basis: 40, security: security
    end

    def hold_daily(security, qty:, account: @account)
      (Portfolio::IncomePerShare::ENTITLEMENT_DAYS.downto(1)).each { |days| hold security, on: @paid_on - days, qty: qty, account: account }
    end

    def per_share(entry)
      per_shares[entry.id]&.amount
    end

    def per_shares(accounts: [ @account ], times: 1)
      performance = Portfolio::Performance.new(
        family: @family, account_ids: accounts.map(&:id),
        period: Period.custom(start_date: @paid_on - 5, end_date: @paid_on + 5)
      )
      rows = Portfolio::IncomeBySecurity.from_income(performance.income).rows

      Portfolio::IncomePerShare.new(rows * times).to_h
    end
end
