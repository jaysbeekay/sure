require "test_helper"

# The portfolio's holdings with every fund expanded one level by its stored
# weights, so a position held directly and through funds lands on one line.
class InvestmentStatement::ExposureTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = accounts(:investment)
    @statement = InvestmentStatement.new(@family)
    @aapl = securities(:aapl)
  end

  # The direct position is the fixture AAPL; the funds report AAPL on two
  # other venues (blank, and XLON). Keying by [ticker, exchange] would give
  # three Apple rows.
  test "a position held directly and through funds on other exchanges is one line" do
    direct = row_for(@aapl.id).amount.amount
    one = hold_fund("ONE", 1000)
    one.constituents.create!(ticker: "AAPL", name: "Apple", exchange: nil, weight: 30)
    one.constituents.create!(ticker: "OTHER1", weight: 70)
    two = hold_fund("TWO", 2000)
    two.constituents.create!(ticker: "AAPL", name: "Apple", exchange: "XLON", weight: 10)
    two.constituents.create!(ticker: "OTHER2", weight: 90)

    exposure = InvestmentStatement.new(@family).exposure(limit: 100)
    apple = exposure.rows.select { |row| row.name == "Apple" }

    assert_equal 1, apple.size, "Apple split across #{apple.size} rows"
    assert_equal @aapl.id.to_s, apple.first.id
    assert_in_delta (direct + 300 + 200).to_f, apple.first.amount.amount.to_f, 0.001
    assert apple.first.held_directly
    assert apple.first.through_funds
    other = exposure.rows.find { |row| row.id == "OTHER1" }
    assert other.through_funds
    assert_not other.held_directly
  end

  # 50 of an 80-point list is half the fund (/100), not 5/8 of it (/80), and
  # the remaining 20 points are the fund's own row.
  test "a partial list's listed rows use weight over 100 and its remainder is its own row" do
    fund = hold_fund("PART", 1000)
    fund.constituents.create!(ticker: "HALF", name: "Half Co", weight: 50)
    fund.constituents.create!(ticker: "THIRTY", name: "Thirty Co", weight: 30)

    rows = @statement.exposure(limit: 100).rows

    assert_in_delta 500, rows.find { |r| r.name == "Half Co" }.amount.amount.to_f, 0.001
    remainder = rows.find { |r| r.id == "unlisted:#{fund.id}" }
    assert remainder, "the partial list's unlisted part was dropped"
    assert remainder.unlisted
    assert_in_delta 200, remainder.amount.amount.to_f, 0.001
  end

  test "two partial funds give two remainder rows" do
    one = hold_fund("PONE", 1000)
    one.constituents.create!(ticker: "X1", weight: 80)
    two = hold_fund("PTWO", 1000)
    two.constituents.create!(ticker: "X2", weight: 60)

    remainders = @statement.exposure(limit: 100).rows.select(&:unlisted)

    assert_equal [ "unlisted:#{one.id}", "unlisted:#{two.id}" ].sort, remainders.map(&:id).sort
    assert_equal [ 200.0, 400.0 ], remainders.map { |r| r.amount.amount.to_f.round(3) }.sort
  end

  test "a whole-fund list at 99.5 has no remainder" do
    fund = hold_fund("WHOLE", 1000)
    fund.constituents.create!(ticker: "W1", weight: BigDecimal("59.7"))
    fund.constituents.create!(ticker: "W2", weight: BigDecimal("39.8"))

    rows = @statement.exposure(limit: 100).rows

    assert_nil rows.find { |r| r.id == "unlisted:#{fund.id}" }
    assert_in_delta 600, rows.find { |r| r.id == "W1" }.amount.amount.to_f, 0.001
  end

  # Listed + unlisted rows add up to the holdings, so the view never claims
  # less than the portfolio holds.
  test "the rows add up to the holdings' value" do
    before = @statement.exposure(limit: 100).total.amount
    fund = hold_fund("SUM", 1000)
    fund.constituents.create!(ticker: "S1", weight: 45)

    exposure = InvestmentStatement.new(@family).exposure(limit: 100)

    assert_in_delta (before + 1000).to_f, exposure.total.amount.to_f, 0.001
    assert_in_delta exposure.total.amount.to_f, exposure.rows.sum { |r| r.amount.amount }.to_f, 0.001
    assert_in_delta 100, exposure.rows.sum(&:weight).to_f, 0.05
  end

  test "rows beyond the limit are carried as one other row" do
    fund = hold_fund("MANY", 1000)
    5.times { |i| fund.constituents.create!(ticker: "M#{i}", weight: 20) }

    exposure = @statement.exposure(limit: 2)

    assert_equal 2, exposure.rows.size
    assert exposure.other_count.positive?
    assert_in_delta exposure.total.amount.to_f,
                    (exposure.rows.sum { |r| r.amount.amount } + exposure.other_amount.amount).to_f, 0.001
  end

  # Opaque, never empty: the fund keeps its own value as one row and is
  # counted, whether it was never asked or asked and stored nothing.
  test "a fund with no stored holdings stays one row and is counted" do
    never = hold_fund("NEVER", 1000)
    empty = hold_fund("EMPTY", 700)
    empty.update_columns(constituents_fetched_at: Time.current, constituents_fetched_from: "eodhd")

    exposure = @statement.exposure(limit: 100)

    assert_equal 2, exposure.opaque_funds
    assert_in_delta 1000, row_for(never.id, exposure).amount.amount.to_f, 0.001
    assert_in_delta 700, row_for(empty.id, exposure).amount.amount.to_f, 0.001
  end

  test "a non-fund holding is not counted as opaque and keeps its value" do
    direct = @account.holdings.where(security: @aapl).order(:date).last

    exposure = @statement.exposure(limit: 100)

    assert_equal 0, exposure.opaque_funds
    assert_not exposure.expanded?
    assert_equal direct.amount.to_f, row_for(@aapl.id, exposure).amount.amount.to_f
  end

  test "the read date is the oldest fetch among the expanded funds" do
    old = Time.zone.parse("2026-09-01 09:00")
    one = hold_fund("RONE", 1000)
    one.constituents.create!(ticker: "R1", weight: 100)
    one.update_columns(constituents_fetched_at: old)
    two = hold_fund("RTWO", 1000)
    two.constituents.create!(ticker: "R2", weight: 100)
    two.update_columns(constituents_fetched_at: old + 30.days)
    hold_fund("RNONE", 1000).update_columns(constituents_fetched_at: old - 30.days)

    exposure = @statement.exposure(limit: 100)

    assert exposure.expanded?
    assert_equal old, exposure.read_at
  end

  # Visibility is about the whole portfolio, not the rows that fit the limit:
  # a small fund below many large direct holdings is still expanded.
  test "a fund below the row limit still counts as expanded" do
    fund = hold_fund("SMALL", 10)
    fund.constituents.create!(ticker: "TINY", weight: 100)

    exposure = @statement.exposure(limit: 1)

    assert_not exposure.rows.any?(&:through_funds), "the fund's row fits the limit; the test proves nothing"
    assert exposure.expanded?
  end

  # A zero-weight constituent is worth nothing: no $0.00 row, and it does not
  # swell the "more positions" count.
  test "zero-value rows are dropped before the limit" do
    before = @statement.exposure(limit: 1000).rows.size
    fund = hold_fund("ZERO", 1000)
    fund.constituents.create!(ticker: "REAL", weight: 100)
    fund.constituents.create!(ticker: "ZERO1", weight: 0)
    fund.constituents.create!(ticker: "ZERO2", weight: 0)

    statement = InvestmentStatement.new(@family)
    rows = statement.exposure(limit: 1000).rows

    assert_nil rows.find { |row| row.id.start_with?("ZERO") }, "a zero-value constituent got a row"
    assert_equal before + 1, rows.size
    assert_equal before, statement.exposure(limit: 1).other_count
  end

  private
    def row_for(id, exposure = @statement.exposure(limit: 100))
      exposure.rows.find { |row| row.id == id.to_s }
    end

    def hold_fund(ticker, amount)
      fund = Security.create!(ticker: ticker, name: "#{ticker} Fund", exchange_operating_mic: "XNAS",
                              country_code: "US", asset_sub_class: "etf")
      @account.holdings.create!(security: fund, date: Date.current, qty: 1, price: amount,
                                amount: amount, currency: "USD")
      fund
    end
end
