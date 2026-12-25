require "test_helper"

class ContributionLimit::UsageTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    ExchangeRate.stubs(:provider).returns(nil)
    @family = families(:dylan_family)
    # The limit's currency differs from the family's (USD), so a figure left
    # in the family currency shows.
    @tfsa_a = create_account("TFSA at broker A")
    @tfsa_b = create_account("TFSA at broker B")
    @taxable = create_account("Taxable brokerage")
    @limit = @family.contribution_limits.create!(name: "TFSA", amount: 7_000, currency: "CAD", accounts: [ @tfsa_a, @tfsa_b ])
    @as_of = Date.new(2026, 6, 15)
  end

  test "adds up the deposits into every account on the limit" do
    deposit @tfsa_a, 4_000
    deposit @tfsa_b, 2_500
    deposit @taxable, 900

    assert_equal 6_500, usage.contributed
    assert_equal 500, usage.remaining
    assert_in_delta 0.9286, usage.used_ratio, 0.0001
  end

  test "one more deposit adds its amount and takes the limit past its amount" do
    deposit @tfsa_a, 6_500
    before = usage
    assert_equal 6_500, before.contributed
    deposit @tfsa_b, 600
    after = usage

    assert_equal 600, after.contributed - before.contributed
    assert_equal 500, before.remaining
    assert_equal(-100, after.remaining)
    assert_not before.exceeded?
    assert after.exceeded?
  end

  test "a confirmed transfer between two accounts on the limit is not a contribution" do
    deposit @tfsa_a, 4_000

    assert_no_difference -> { usage.contributed } do
      transfer from: @tfsa_a, to: @tfsa_b, amount: 1_000
    end
  end

  test "a transfer between two accounts on the limit whose legs fall in different tax years is not a contribution" do
    out_leg = record(@tfsa_a, 1_000, date: Date.new(2025, 12, 31), label: "Withdrawal")
    in_leg = record(@tfsa_b, -1_000, date: Date.new(2026, 1, 1), label: "Contribution")
    assert_equal 1_000, usage.contributed

    Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")

    assert_equal 0, usage.contributed
  end

  test "an unconfirmed match between unlabelled legs changes nothing" do
    out_leg = record(@tfsa_a, 1_000)
    in_leg = record(@tfsa_b, -1_000)
    match = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable)

    assert match.pending?
    assert_equal 0, usage.contributed
  end

  test "a transfer from the family's investment account outside the limit is a contribution" do
    assert_difference -> { usage.contributed }, 1_000 do
      transfer from: @taxable, to: @tfsa_a, amount: 1_000
    end
  end

  test "a security transferred in from outside the limit counts at its value" do
    assert_difference -> { usage.contributed }, 1_500 do
      trade(@tfsa_a, qty: 10, price: 150).update!(investment_activity_label: "Transfer")
    end
  end

  test "cash rows that do not record a deposit are not contributions" do
    assert_no_difference -> { usage.contributed } do
      record @tfsa_a, -25, label: "Other"
      record @tfsa_a, -300
    end
  end

  test "income, trades, fees and rows that are pending or excluded are not contributions" do
    assert_no_difference -> { usage.contributed } do
      record @tfsa_a, -40, label: "Dividend"
      record @tfsa_a, 5, label: "Fee"
      trade @tfsa_a, qty: 10, price: 150
      trade @tfsa_a, qty: -2, price: 150
      deposit(@tfsa_a, 700).entryable.update!(extra: { "plaid" => { "pending" => true } })
      deposit(@tfsa_a, 800).update!(excluded: true)
    end
  end

  test "a withdrawal does not give room back" do
    deposit @tfsa_a, 4_000

    assert_no_difference -> { usage.remaining } do
      record @tfsa_a, 1_500, label: "Withdrawal"
    end
  end

  test "counts the tax year from the limit's start day, not the calendar year" do
    @limit.update!(year_start_month: 4, year_start_day: 6)
    deposit @tfsa_a, 1, date: Date.new(2025, 4, 5)
    deposit @tfsa_a, 10, date: Date.new(2025, 4, 6)
    deposit @tfsa_a, 100, date: Date.new(2026, 4, 5)
    deposit @tfsa_a, 1_000, date: Date.new(2026, 4, 6)

    assert_equal 110, usage(as_of: Date.new(2026, 4, 5)).contributed
    assert_equal 1_000, usage(as_of: Date.new(2026, 4, 6)).contributed
  end

  test "converts a deposit into the limit's currency" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "CAD", date: @as_of, rate: 1.5)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @as_of, rate: 1.1)

    deposit @tfsa_a, 100, currency: "EUR"

    assert_equal 150, usage.contributed
    assert_empty usage.missing_currencies
  end

  test "leaves out and names a deposit whose currency has no rate into the limit's" do
    # A rate into the family currency does not convert it into the limit's.
    ExchangeRate.create!(from_currency: "SEK", to_currency: "USD", date: @as_of, rate: 0.1)
    deposit @tfsa_a, 100
    deposit @tfsa_a, 3_000, currency: "SEK"
    deposit @tfsa_b, 200, currency: "KRW"
    deposit @tfsa_b, 400, currency: "KRW"

    assert_equal 100, usage.contributed
    assert_equal %w[KRW SEK], usage.missing_currencies
  end

  test "does not name a currency that no deposit of the tax year used" do
    record @tfsa_a, 50, label: "Withdrawal", currency: "SEK"
    record @tfsa_a, -50, label: "Dividend", currency: "KRW"
    deposit @tfsa_a, 50, currency: "NOK", date: Date.new(2025, 12, 31)

    assert_empty usage.missing_currencies
  end

  test "a disabled account's deposits count and those of one being deleted do not" do
    deposit @tfsa_a, 4_000
    deposit @tfsa_b, 2_500

    @tfsa_b.update!(status: "disabled")
    assert_equal 6_500, usage.contributed

    @tfsa_b.update!(status: "pending_deletion")
    assert_equal 4_000, usage.contributed
  end

  test "a limit with no accounts has nothing contributed" do
    @limit.accounts.clear

    assert_equal 0, usage.contributed
    assert_equal 7_000, usage.remaining
    assert_equal 0, usage.used_ratio
    assert_empty usage.missing_currencies
  end

  test "near the limit from exactly 90 percent and over it only past 100 percent" do
    @limit.update!(amount: 10_000)

    deposit @tfsa_a, 8_999
    assert_equal [ 0.8999.to_d, false, false ], thresholds

    deposit @tfsa_a, 1
    assert_equal [ 0.9.to_d, true, false ], thresholds

    deposit @tfsa_a, 1_000
    assert_equal [ 1, true, false ], thresholds

    deposit @tfsa_a, 1
    assert_equal [ 1.0001.to_d, true, true ], thresholds
  end

  test "a limit of zero has no ratio and is exceeded by any deposit" do
    @limit.update!(amount: 0)
    assert_equal [ nil, false, false ], thresholds

    deposit @tfsa_a, 1
    assert_equal [ nil, true, true ], thresholds
    assert_equal(-1, usage.remaining)
  end

  private
    def usage(as_of: @as_of)
      ContributionLimit::Usage.new(ContributionLimit.find(@limit.id), as_of: as_of)
    end

    def thresholds
      current = usage
      [ current.used_ratio, current.near_limit?, current.exceeded? ]
    end

    def create_account(name)
      @family.accounts.create!(name: name, balance: 0, currency: "CAD", accountable: Investment.new)
    end

    # A cash row; a negative amount is money in.
    def record(account, amount, label: nil, date: @as_of, currency: "CAD")
      create_transaction(
        account: account, amount: amount, date: date, currency: currency,
        entryable: Transaction.new(investment_activity_label: label)
      )
    end

    def deposit(account, amount, **options)
      record(account, -amount, label: "Contribution", **options)
    end

    def trade(account, qty:, price:)
      create_trade(securities(:aapl), account: account, qty: qty, price: price, date: @as_of, currency: "CAD").entryable
    end

    def transfer(from:, to:, amount:)
      Transfer::Creator.new(
        family: @family, source_account_id: from.id, destination_account_id: to.id, date: @as_of, amount: amount
      ).create
    end
end
