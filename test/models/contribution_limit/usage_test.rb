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

  test "names currencies in order whatever order the database returns" do
    ActiveRecord::Base.connection.stubs(:select_value).returns("SEK,KRW")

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

  # Deleting A resets the kind of B's leg, which leaves it an unlabelled row.
  test "a transfer out of an account being deleted stays internal, before and after it goes" do
    deposit @tfsa_b, 500
    transfer from: @tfsa_a, to: @tfsa_b, amount: 1_000

    @tfsa_a.update!(status: "pending_deletion")
    assert_equal 500, usage.contributed

    @tfsa_a.destroy!
    assert_equal 500, usage.contributed
  end

  # With the other leg gone, the label is all that says what the row was.
  test "a labelled leg counts once the account it came from is deleted" do
    out_leg = record(@tfsa_a, 1_000, label: "Withdrawal")
    in_leg = record(@tfsa_b, -1_000, label: "Contribution")
    Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")
    assert_equal 0, usage.contributed

    @tfsa_a.update!(status: "pending_deletion")
    assert_equal 0, usage.contributed

    @tfsa_a.destroy!
    assert_equal 1_000, usage.contributed
  end

  test "shares moved between two accounts on the limit count only when the two sides post on different days" do
    move_shares @tfsa_a, qty: -10
    arrival = move_shares(@tfsa_b, qty: 10)
    assert_equal 0, usage.contributed

    arrival.update!(date: @as_of + 1.day)
    assert_equal 1_500, usage.contributed
  end

  test "names the entries of shares moved in with no value" do
    unvalued = move_shares(@tfsa_a, qty: 10, amount: 0)
    move_shares @tfsa_a, qty: 4
    move_shares @tfsa_a, qty: -3, amount: 0
    move_shares @tfsa_b, qty: 7, amount: 0, date: Date.new(2025, 12, 31)
    move_shares @taxable, qty: 8, amount: 0
    trade(@tfsa_a, qty: 2, price: 0)
    deposit @tfsa_a, 0

    assert_equal 600, usage.contributed
    assert_equal [ unvalued.id ], usage.possibly_uncounted_entry_ids
  end

  # The two rows differ only in their label. With a value signed like its
  # quantity, the classifier reads a Contribution as a purchase.
  test "shares arriving with a value count when labelled Transfer and are named when labelled Contribution" do
    arrival = move_shares(@tfsa_a, qty: 10, amount: 1_500)
    assert_equal 1_500, usage.contributed
    assert_empty usage.possibly_uncounted_entry_ids

    arrival.entryable.update!(investment_activity_label: "Contribution")
    assert_equal 0, usage.contributed
    assert_equal [ arrival.id ], usage.possibly_uncounted_entry_ids
  end

  # Its shares left the account, so it cannot be a deposit of shares.
  test "a sale labelled Contribution is neither counted nor named" do
    move_shares(@tfsa_a, qty: -4, amount: -600).entryable.update!(investment_activity_label: "Contribution")

    assert_equal 0, usage.contributed
    assert_empty usage.possibly_uncounted_entry_ids
  end

  test "an ordinary purchase, and a Contribution trade that counts, are not named as uncounted" do
    trade @tfsa_a, qty: 10, price: 150
    move_shares(@tfsa_a, qty: 4, amount: -600).entryable.update!(investment_activity_label: "Contribution")

    assert_equal 600, usage.contributed
    assert_empty usage.possibly_uncounted_entry_ids
  end

  # The sign decides the direction, not the label, so the figure reads high.
  test "a withdrawal sent back counts as money in" do
    record @tfsa_a, 300, label: "Withdrawal"
    assert_equal 0, usage.contributed

    record @tfsa_a, -300, label: "Withdrawal"
    assert_equal 300, usage.contributed
  end

  # The kind records it as a deposit whatever the label says, as on the
  # portfolio page, so the figure reads high.
  test "a provider deposit still counts after its label is changed to Other or cleared" do
    entry = deposit(@tfsa_a, 400)
    entry.entryable.update!(kind: "investment_contribution")

    assert_no_difference -> { usage.contributed } do
      entry.entryable.update!(investment_activity_label: "Other")
    end
    assert_no_difference -> { usage.contributed } do
      entry.entryable.update!(investment_activity_label: nil)
    end
    assert_equal 400, usage.contributed
  end

  # A Questrade journal swaps one listing of a fund for another. Its two sides
  # share no reference, so it looks like shares arriving and others leaving.
  test "a journal between two listings in one account is named as possibly uncounted" do
    move_shares @tfsa_a, qty: -10, amount: 0
    arrival = move_shares(@tfsa_a, qty: 10, amount: 0, security: securities(:msft))

    assert_equal 0, usage.contributed
    assert_equal [ arrival.id ], usage.possibly_uncounted_entry_ids
  end

  test "shares moved with no value between two accounts on the limit are not unvalued deposits" do
    move_shares @tfsa_a, qty: -10, amount: 0
    move_shares @tfsa_b, qty: 10, amount: 0

    assert_empty usage.possibly_uncounted_entry_ids
  end

  # Its cash is in another account, so a sale's proceeds leave the limit and the
  # next buy brings them back. The figure reads high rather than low.
  test "every buy on a Trade Republic portfolio account counts" do
    portfolio, cash = connect_trade_republic
    @limit.update!(currency: "EUR", accounts: [ portfolio ])

    # 800 bought, sold and bought again.
    assert_equal 1_600, usage.contributed

    bank = @family.accounts.create!(name: "Bank", balance: 0, currency: "EUR", accountable: Depository.new)
    assert_no_difference -> { usage.contributed } do
      transfer from: bank, to: cash, amount: 2_000
    end
  end

  test "a limit with no accounts has nothing contributed" do
    @limit.accounts.clear

    assert_equal 0, usage.contributed
    assert_equal 7_000, usage.remaining
    assert_equal 0, usage.used_ratio
    assert_empty usage.missing_currencies
    assert_empty usage.possibly_uncounted_entry_ids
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

    # One side of a move of shares: in when qty is positive.
    def move_shares(account, qty:, amount: -qty * 150, date: @as_of, security: securities(:aapl))
      account.entries.create!(
        name: "Share transfer", date: date, amount: amount, currency: "CAD",
        entryable: Trade.new(security: security, qty: qty, price: 150, currency: "CAD", investment_activity_label: "Transfer")
      )
    end

    # A Trade Republic connection that bought, sold and bought again, as its
    # sync books it. Returns the securities account and its cash account.
    def connect_trade_republic
      item = TradeRepublicItem.create!(family: @family, name: "Trade Republic", currency: "EUR", phone_number: "+49170000000")
      orders = [ [ "2.0", -800 ], [ "-2.0", 800 ], [ "2.0", -800 ] ].map.with_index do |(quantity, amount), n|
        {
          id: "evt_#{n}", timestamp: "#{@as_of + n}T09:30:00Z", category: "orderExecution", title: "World fund",
          detail: { isin: "IE00B5BMR087", name: "World fund", quantity: quantity, amount: amount.abs.to_s, signed_amount: amount, currency: "EUR" }
        }
      end

      { "portfolio" => orders, "cash" => [] }.map do |kind, events|
        provider_account = item.trade_republic_accounts.create!(
          name: kind, kind: kind, trade_republic_account_id: "#{kind}:TEST", currency: "EUR", raw_timeline_payload: events
        )
        provider_account.ensure_account_provider!(Account.create_from_trade_republic_account(provider_account))
        provider_account
      end.map do |provider_account|
        TradeRepublicAccount::ActivitiesProcessor.new(provider_account.reload).process
        provider_account.current_account
      end
    end

    def transfer(from:, to:, amount:)
      Transfer::Creator.new(
        family: @family, source_account_id: from.id, destination_account_id: to.id, date: @as_of, amount: amount
      ).create
    end
end
