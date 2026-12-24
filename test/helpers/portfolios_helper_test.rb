require "test_helper"

class PortfoliosHelperTest < ActionView::TestCase
  include PortfoliosHelper

  test "a holdings header flips its own direction and opens another column on its natural one" do
    active = { active_sort: "value", active_dir: "desc" }

    assert_equal portfolio_path(sort: "value", dir: "asc"), holdings_sort_link("value", **active)
    assert_equal portfolio_path(sort: "value", dir: "desc"), holdings_sort_link("value", active_sort: "value", active_dir: "asc")
    assert_equal portfolio_path(sort: "name", dir: "asc"), holdings_sort_link("name", **active)
    assert_equal portfolio_path(sort: "weight", dir: "desc"), holdings_sort_link("weight", **active)
  end

  # A custom date range lives only in the request, so a header link that
  # dropped it would reload the page on the user's default period.
  test "a holdings header link keeps the page's period" do
    controller.params.merge!(start_date: "2026-01-01", end_date: "2026-06-30", page: "2")

    assert_equal portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30", sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc")
  end

  # A named period is not carried: Periodable saves a `period` param as the
  # user's default, so a sort link would re-save it, overwriting a default
  # changed meanwhile in another tab. The page shows the default anyway.
  test "a holdings header link does not carry a named period" do
    controller.params.merge!(period: "last_year")

    assert_equal portfolio_path(sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc")
  end

  test "only the active holdings column carries an aria-sort value" do
    assert_equal "ascending", holdings_aria_sort("name", active_sort: "name", active_dir: "asc")
    assert_equal "descending", holdings_aria_sort("name", active_sort: "name", active_dir: "desc")
    assert_nil holdings_aria_sort("value", active_sort: "name", active_dir: "asc")
    assert_nil holdings_aria_sort(nil, active_sort: "name", active_dir: "asc")
  end

  # A KPI card's hint. Three branches a regression would break
  # silently: the plain label when nothing was excluded, the singular and
  # plural disclosure, and the concatenation that keeps the label in front
  # of it.
  class KpiHintTest < ActionView::TestCase
    include PortfoliosHelper

    setup { @period = Period.current_month }

    test "no disclosure when everything converted" do
      assert_equal @period.comparison_label, kpi_hint(@period.comparison_label, 0)
      assert_equal @period.comparison_label, kpi_hint(@period.comparison_label, nil)
    end

    test "one excluded account reads in the singular" do
      hint = kpi_hint(@period.comparison_label, 1)

      assert_includes hint, @period.comparison_label, "the comparison label was dropped"
      assert_match(/1 account/, hint)
      assert_no_match(/accounts/, hint, "singular count used the plural string")
    end

    test "more than one reads in the plural, with the count" do
      hint = kpi_hint(@period.comparison_label, 3)

      assert_includes hint, @period.comparison_label
      assert_match(/3 accounts/, hint)
    end

    test "an account left out for an unpriced transfer out is named apart from one with no rate" do
      label = @period.comparison_label

      assert_equal label, kpi_hint(label, 0, 0)
      assert_equal "#{label} · excludes 1 account with an unpriced transfer out", kpi_hint(label, 0, 1)
      assert_equal "#{label} · excludes 1 account with no exchange rate · excludes 2 accounts with an unpriced transfer out",
                   kpi_hint(label, 1, 2)
    end

    test "the unpriced transfer out reason reads in German" do
      I18n.with_locale(:de) do
        assert_equal "Zeitraum · 1 Konto mit unbewertetem ausgehendem Depotübertrag ausgeschlossen", kpi_hint("Zeitraum", 0, 1)
        assert_equal "Zeitraum · 3 Konten mit unbewertetem ausgehendem Depotübertrag ausgeschlossen", kpi_hint("Zeitraum", 0, 3)
      end
    end
  end

  class KpiPartialHintsTest < ActionView::TestCase
    include PortfoliosHelper

    test "the day change hint appears only when a position is left out" do
      assert_nil kpi_day_change_hint([ 3, 3 ])
      assert_nil kpi_day_change_hint([ 0, 0 ])
      assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: 2, total: 3), kpi_day_change_hint([ 2, 3 ])
    end

    test "the unrealised hint appears only when a position has no cost basis" do
      assert_nil kpi_unrealized_hint(0)
      assert_equal "excludes 1 position with no cost basis", kpi_unrealized_hint(1)
      assert_equal "excludes 2 positions with no cost basis", kpi_unrealized_hint(2)
    end

    test "the unrealised hint also counts positions with no exchange rate" do
      assert_nil kpi_unrealized_hint(0, 0)
      assert_equal "excludes 1 position with no exchange rate", kpi_unrealized_hint(0, 1)
      assert_equal "excludes 1 position with no cost basis · excludes 2 positions with no exchange rate", kpi_unrealized_hint(1, 2)
    end
  end
  test "allocation colours come from the shared chart palette and wrap around" do
    assert_equal Category::COLORS.first, allocation_color(0)
    assert_equal Category::COLORS.first, allocation_color(Category::COLORS.size)
    assert_equal Category::COLORS.last, allocation_color(Category::COLORS.size - 1)
  end

  test "allocation segments serialise to the donut chart's contract" do
    segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "USD", name: "USD", amount: Money.new(1234.567, "USD"), weight: 61.234)

    json = JSON.parse(allocation_segments_json([ segment ], currency: "USD"))

    assert_equal [ { "id" => "USD", "name" => "USD", "amount" => 1234.57, "currency" => "USD", "percentage" => 61.2, "color" => Category::COLORS.first } ], json
  end

  # Every key the registry can emit, against both signs: a performance
  # driver takes its direction's colour, a flow or the residue never does.
  test "driver amounts colour performance by direction and leave flows neutral" do
    %i[income fees market revaluations fx_effect].each do |key|
      assert_equal "text-success", portfolio_driver_amount_class(key, BigDecimal(1)), key
      assert_equal "text-destructive", portfolio_driver_amount_class(key, BigDecimal(-1)), key
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(0)), key
    end

    %i[external_net composition unexplained].each do |key|
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(1)), key
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(-1)), key
    end
  end

  test "an income change is signed" do
    assert_equal "+11.1%", income_change_percentage(BigDecimal("0.1111"))
    assert_equal "-25.0%", income_change_percentage(BigDecimal("-0.25"))
    assert_equal "0.0%", income_change_percentage(BigDecimal(0))
  end

  test "a per-share amount keeps up to four decimals and never prints a payment as zero" do
    assert_equal "$0.91", income_per_share(BigDecimal("0.91"), "USD")
    assert_equal "$0.50", income_per_share(BigDecimal("0.5"), "USD")
    assert_equal "$2.00", income_per_share(BigDecimal(2), "USD")
    assert_equal "$0.2778", income_per_share(BigDecimal("0.27777"), "USD")
    assert_nil income_per_share(BigDecimal("0.00004"), "USD")
    assert_nil income_per_share(nil, "USD")
  end
end
