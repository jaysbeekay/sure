require "test_helper"

# The next payment inferred from a security's payment dates, and every case in
# which nothing may be inferred.
class Portfolio::IncomeCalendarTest < ActiveSupport::TestCase
  setup do
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @as_of = Date.new(2026, 9, 15)
  end

  test "three years of quarterly payments name the next date and the last amount" do
    entry = upcoming(quarterly(12, last: Date.new(2026, 7, 15))).sole

    assert_equal @aapl, entry.security
    assert_equal Date.new(2026, 10, 15), entry.date
    assert_equal BigDecimal(12), entry.amount, "the last payment's, not an average"
    assert_equal :quarterly, entry.cadence
    assert_equal 12, entry.payments
  end

  test "monthly and annual payers are inferred on their own step" do
    monthly = upcoming(paid(*(0..5).map { |i| Date.new(2026, 9, 10) << i })).sole
    annual = upcoming(paid(Date.new(2024, 3, 20), Date.new(2025, 3, 12), Date.new(2026, 3, 18))).sole

    assert_equal [ :monthly, Date.new(2026, 10, 10) ], [ monthly.cadence, monthly.date ]
    assert_equal [ :annual, Date.new(2027, 3, 18), 3 ], [ annual.cadence, annual.date, annual.payments ]
  end

  test "payment dates that wander within the tolerance keep the cadence" do
    dates = [ Date.new(2025, 9, 28), Date.new(2025, 12, 18), Date.new(2026, 3, 30), Date.new(2026, 6, 20) ]

    assert_equal Date.new(2026, 9, 20), upcoming(paid(*dates)).sole.date
  end

  test "an irregular payer has no entry" do
    dates = [ 900, 700, 610, 420, 300, 75, 20 ].map { |days| @as_of - days }

    assert_empty upcoming(paid(*dates))
  end

  # Two of every three months, and twice a year: neither is a cadence this
  # knows, and each contains one that it does.
  test "payments between the steps of a cadence are not that cadence" do
    twice_a_month = (0..11).flat_map { |i| [ Date.new(2026, 9, 3) << i, Date.new(2026, 8, 18) << i ] }
    twice_a_year = (0..5).map { |i| Date.new(2026, 7, 1) << (6 * i) }

    assert_empty upcoming(paid(*twice_a_month))
    assert_empty upcoming(paid(*twice_a_year))
  end

  test "one payment short of the minimum is not a cadence" do
    assert_empty upcoming(quarterly(3, last: Date.new(2026, 7, 15)))
    assert_equal 1, upcoming(quarterly(4, last: Date.new(2026, 7, 15))).size
    assert_empty upcoming(paid(Date.new(2025, 3, 12), Date.new(2026, 3, 18)))
  end

  test "a one-off special neither breaks the cadence nor becomes the last payment" do
    payments = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 8, 20), 500) ]

    entry = upcoming(payments).sole

    assert_equal Date.new(2026, 10, 15), entry.date
    assert_equal BigDecimal(4), entry.amount
    assert_equal 4, entry.payments
  end

  # Ten days off is within the quarterly tolerance, so both dates could end
  # the run. The one on the step does.
  test "a special close to the last payment is told apart by the run's own dates" do
    payments = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 7, 25), 500) ]

    entry = upcoming(payments).sole

    assert_equal Date.new(2026, 10, 15), entry.date
    assert_equal BigDecimal(4), entry.amount
  end

  test "a second special in four payments is no longer a one-off" do
    payments = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 8, 20), 5), event(Date.new(2026, 3, 1), 5) ]

    assert_empty upcoming(payments)
  end

  test "a payment that is late stays listed until the tolerance runs out" do
    due = Date.new(2026, 9, 1)
    payments = quarterly(4, last: Date.new(2026, 6, 1))

    assert_equal due, upcoming(payments, as_of: due + 14).sole.date
    assert_empty upcoming(payments, as_of: due + 15), "it has stopped paying"
  end

  test "two accounts paid a few days apart are one payment of both amounts" do
    first = quarterly(4, last: Date.new(2026, 7, 15))
    second = first.map { |payment| event(payment.date + 5, 10) }

    entry = upcoming(first + second).sole

    assert_equal 4, entry.payments
    assert_equal BigDecimal(14), entry.amount
    assert_nil entry.entry_id, "two entries, so neither one's per-share figure is the payment's"
    assert_equal first.last.entry_id, upcoming(first).sole.entry_id
  end

  test "tax withheld nets off its payment, and a reversed payment does not count" do
    taxed = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 7, 15), -1) ]
    assert_equal BigDecimal(3), upcoming(taxed).sole.amount

    reversed = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 7, 17), -4) ]
    assert_empty upcoming(reversed), "three payments are left"
  end

  test "a security no longer held has no entry" do
    assert_empty upcoming(quarterly(12, last: Date.new(2026, 7, 15)), held: [ @msft.id ])
  end

  test "entries are sorted by date" do
    rows = [ row(@aapl, quarterly(4, last: Date.new(2026, 8, 20))), row(@msft, quarterly(4, last: Date.new(2026, 7, 15))) ]
    calendar = Portfolio::IncomeCalendar.new(rows: rows, held_security_ids: [ @aapl.id, @msft.id ], as_of: @as_of)

    assert_equal [ @msft, @aapl ], calendar.upcoming.map(&:security)
  end

  private
    # `count` payments a quarter apart, oldest first, of 1, 2, 3 ... each.
    def quarterly(count, last:)
      count.times.map { |i| event(last << (3 * (count - 1 - i)), i + 1) }
    end

    def paid(*dates)
      dates.map { |date| event(date, 10) }
    end

    def event(date, amount)
      Portfolio::IncomeBySecurity::Event.new(entry_id: SecureRandom.uuid, account_id: "account", date: date, amount: BigDecimal(amount))
    end

    def row(security, events)
      Portfolio::IncomeBySecurity::Row.new(kind: :security, security: security, amount: events.sum(&:amount), events: events, reinvested: BigDecimal(0))
    end

    def upcoming(events, held: [ @aapl.id ], as_of: @as_of)
      Portfolio::IncomeCalendar.new(rows: [ row(@aapl, events) ], held_security_ids: held, as_of: as_of).upcoming
    end
end
