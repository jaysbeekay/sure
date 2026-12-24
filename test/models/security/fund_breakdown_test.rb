require "test_helper"

class Security::FundBreakdownTest < ActiveSupport::TestCase
  setup do
    @fund = Security.create!(ticker: "TOPX", name: "Top Ten ETF", exchange_operating_mic: "XNAS",
                             country_code: "US", asset_sub_class: "etf")
  end

  # A partial list keeps each name's reported share: 50 is half the fund, not
  # 50/80 of it. Dividing by the list's own sum would pass a list that sums to
  # 100, so the fixture sums to 80.
  test "a partial list divides by 100 and reports the rest as unlisted" do
    @fund.constituents.create!(ticker: "AAA", name: "Alpha", weight: 50)
    @fund.constituents.create!(ticker: "BBB", name: "Beta", weight: 30)

    breakdown = @fund.fund_breakdown

    assert_equal [ "AAA", "BBB" ], breakdown.rows.map(&:ticker)
    assert_equal BigDecimal("0.5"), breakdown.rows.first.share
    assert_equal BigDecimal("0.3"), breakdown.rows.second.share
    assert_equal BigDecimal("0.2"), breakdown.unlisted
  end

  test "a whole-fund list at 99.5 is normalised against its sum and has no remainder" do
    @fund.constituents.create!(ticker: "AAA", weight: BigDecimal("59.7"))
    @fund.constituents.create!(ticker: "BBB", weight: BigDecimal("39.8"))

    breakdown = @fund.fund_breakdown

    assert_equal BigDecimal("59.7") / BigDecimal("99.5"), breakdown.rows.first.share
    assert_equal 0, breakdown.unlisted
    assert_in_delta 1, breakdown.rows.sum(&:share), 1e-12
  end

  test "rows come largest first and carry the name, ticker and exchange" do
    @fund.constituents.create!(ticker: "SMALL", name: "Small Co", exchange: "XLON", weight: 10)
    @fund.constituents.create!(ticker: "BIG", name: "Big Co", weight: 70)

    rows = @fund.fund_breakdown.rows

    assert_equal [ "BIG", "SMALL" ], rows.map(&:ticker)
    assert_equal "Small Co", rows.last.name
    assert_equal "XLON", rows.last.exchange
  end

  test "the read date and source come from the fund's fetch stamp" do
    fetched = Time.zone.parse("2026-11-03 10:00")
    @fund.update_columns(constituents_fetched_at: fetched, constituents_fetched_from: "eodhd")
    @fund.constituents.create!(ticker: "AAA", weight: 100)

    breakdown = @fund.fund_breakdown

    assert_equal fetched, breakdown.fetched_at
    assert_equal "eodhd", breakdown.fetched_from
  end

  # Opaque, not empty: nil tells the drawer to show nothing rather than a
  # fund that holds nothing.
  test "a fund never asked has no breakdown" do
    assert_nil @fund.fund_breakdown
  end

  test "a fund fetched with zero stored rows has no breakdown" do
    @fund.update_columns(constituents_fetched_at: Time.current, constituents_fetched_from: "eodhd")

    assert_nil @fund.fund_breakdown
  end

  test "a fund whose rows carry no usable weight has no breakdown" do
    @fund.constituents.create!(ticker: "AAA", weight: nil)
    @fund.constituents.create!(ticker: "BBB", weight: 0)

    assert_nil @fund.fund_breakdown
  end

  # A row with no weight says nothing about the split: it is not listed,
  # not even as 0%.
  test "a row with no weight beside weighted rows is left out" do
    @fund.constituents.create!(ticker: "AAA", weight: 60)
    @fund.constituents.create!(ticker: "NOWT", weight: nil)

    breakdown = @fund.fund_breakdown

    assert_equal [ "AAA" ], breakdown.rows.map(&:ticker)
    assert_equal BigDecimal("0.4"), breakdown.unlisted
  end

  # A zero weight is a valid stored row (rounding), but it holds nothing, so
  # it is not listed at 0% nor counted among the folded rows.
  test "a zero-weight row beside weighted rows is left out" do
    @fund.constituents.create!(ticker: "AAA", weight: 60)
    @fund.constituents.create!(ticker: "ZERO", weight: 0)

    breakdown = @fund.fund_breakdown

    assert_equal [ "AAA" ], breakdown.rows.map(&:ticker)
    assert_equal 0, breakdown.more_count
    assert_equal BigDecimal("0.4"), breakdown.unlisted
  end

  test "the smallest stored weight stays listed" do
    @fund.constituents.create!(ticker: "AAA", weight: 60)
    @fund.constituents.create!(ticker: "TINY", weight: BigDecimal("0.01"))

    assert_equal [ "AAA", "TINY" ], @fund.fund_breakdown.rows.map(&:ticker)
  end

  test "a long list stops at the cap and carries the rest as one listed share" do
    limit = Security::FUND_BREAKDOWN_ROWS
    (limit + 2).times { |i| @fund.constituents.create!(ticker: "T#{i}", weight: 1) }

    breakdown = @fund.fund_breakdown

    assert_equal limit, breakdown.rows.size
    assert_equal 2, breakdown.more_count
    assert_equal BigDecimal("0.02"), breakdown.more_share
    assert_in_delta 1, breakdown.rows.sum(&:share) + breakdown.more_share + breakdown.unlisted, 1e-12
  end

  test "a list within the cap has nothing more" do
    @fund.constituents.create!(ticker: "AAA", weight: 100)

    breakdown = @fund.fund_breakdown

    assert_equal 0, breakdown.more_count
    assert_equal 0, breakdown.more_share
  end
end
