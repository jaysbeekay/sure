module PortfoliosHelper
  # Where a holdings column header links: the same column flips direction,
  # another column opens on its natural direction (names ascending, figures
  # descending). A custom range, the account filter and the allocation
  # grouping go with it, since they live only in the request. A named period
  # does not: Periodable saves a `period` param as the user's default, and the
  # page shows that default anyway.
  def holdings_sort_link(key, active_sort:, active_dir:)
    next_dir = if active_sort == key
      active_dir == "asc" ? "desc" : "asc"
    else
      key == "name" ? "asc" : "desc"
    end
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :account_id, :by, :look_through), sort: key, dir: next_dir)
  end

  # Where an account filter option links: the custom range, the holdings sort
  # and the allocation grouping stay, the account changes. A nil account shows
  # every account.
  def portfolio_account_filter_path(account)
    portfolio_path(**portfolio_request_params(:start_date, :end_date, :sort, :dir, :by, :look_through), account_id: account&.id)
  end

  def portfolio_request_params(*keys)
    params.slice(*keys).permit(*keys).to_h.compact_blank.symbolize_keys
  end

  # The aria-sort value for a column header, or nil when it is not the
  # active sort (the attribute is omitted rather than set to "none").
  def holdings_aria_sort(key, active_sort:, active_dir:)
    return nil unless key && active_sort == key

    active_dir == "asc" ? "ascending" : "descending"
  end

  # A sortable holdings column's header: a link to its next sort, with the
  # direction's chevron on the active column.
  def holdings_sort_header(label, key, active_sort:, active_dir:)
    active = active_sort == key

    link_to holdings_sort_link(key, active_sort: active_sort, active_dir: active_dir),
            class: class_names("inline-flex items-center gap-1 hover:text-primary focus-ring rounded", "text-primary" => active) do
      safe_join([ label, (icon(active_dir == "asc" ? "chevron-up" : "chevron-down", size: "xs") if active) ].compact)
    end
  end

  # A KPI card's hint. Ordinarily just `label`; when an account has been
  # withheld for want of an exchange rate, or because units it transferred out
  # had no price, it also says so, because a partial figure that does not
  # announce itself reads as a whole one.
  def kpi_hint(label, unconvertible_count, unpriced_count = 0)
    parts = [ label ]
    parts << t("portfolios.kpi_row.unconvertible_accounts", count: unconvertible_count) unless unconvertible_count.to_i.zero?
    parts << t("portfolios.kpi_row.unpriced_journal_accounts", count: unpriced_count) unless unpriced_count.to_i.zero?
    parts.join(" · ")
  end

  # The day change card's hint, only when some positions are left out of it.
  def kpi_day_change_hint((covered, total))
    t("portfolios.kpi_row.day_change_partial", covered: covered, total: total) if covered < total
  end

  # The unrealised P&L card's hint, only when a position is left out of it:
  # for want of a cost basis, or of an exchange rate.
  def kpi_unrealized_hint(missing_cost_basis_count, unconvertible_count = 0)
    parts = []
    parts << t("portfolios.kpi_row.unrealized_missing_cost_basis", count: missing_cost_basis_count) if missing_cost_basis_count.positive?
    parts << t("portfolios.kpi_row.unrealized_unconvertible", count: unconvertible_count) if unconvertible_count.positive?
    parts.join(" · ").presence
  end

  # An income row's change on the previous year, signed: "+11.1%".
  def income_change_percentage(fraction)
    percentage = number_to_percentage(fraction * 100, precision: 1)
    fraction.positive? ? "+#{percentage}" : percentage
  end

  # A per-share amount, with up to four decimals because most dividends run to
  # a fraction of a cent. nil when there is none, or when four decimals would
  # print a payment as zero.
  def income_per_share(amount, currency)
    rounded = amount&.round(4)
    return nil if rounded.nil? || rounded.zero?

    decimals = rounded.to_s("F").split(".").last.sub(/0+\z/, "").length
    money = Money.new(rounded, currency)
    money.format(precision: [ decimals, money.currency.default_precision ].max)
  end

  # Deterministic segment colours for the allocation donut (D5): the chart
  # palette the app already uses for categories, indexed by the segment's
  # position, so a grouping renders the same colours on every reload.
  def allocation_color(index)
    Category::COLORS[index % Category::COLORS.size]
  end

  # The donut-chart controller's segment contract, as the dashboard's
  # outflows donut builds it (id, name, amount, currency, percentage, color).
  def allocation_segments_json(segments, currency:)
    segments.each_with_index.map do |segment, index|
      {
        id: segment.id,
        name: segment.name,
        amount: segment.amount.amount.to_f.round(2),
        currency: currency,
        percentage: segment.weight.to_f.round(1),
        color: allocation_color(index)
      }
    end.to_json
  end

  # Segment names arrive as stored keys, not display text -- `equity`,
  # `north_america`, `unclassified` -- because that is what the taxonomy stores
  # so the label can be translated. Anything without a key of its own (a
  # security, an account, a currency, and the provider free text in `sector`)
  # is shown as it comes.
  ALLOCATION_TRANSLATED_GROUPINGS = {
    "kind" => "kinds",
    "asset_class" => "asset_classes",
    "asset_sub_class" => "asset_sub_classes",
    "region" => "regions"
  }.freeze

  # The grouping one level down, so a child row's label is translated in its own
  # vocabulary rather than its parent's.
  def allocation_child_grouping(by)
    by.to_s == "asset_class" ? "asset_sub_class" : "security"
  end

  def allocation_segment_name(segment, by)
    # By id, not by name: a real security actually called "unclassified" would
    # otherwise have its name replaced with the translated bucket label.
    return t("portfolios.allocation.unclassified") if segment.id == InvestmentStatement::UNCLASSIFIED

    scope = ALLOCATION_TRANSLATED_GROUPINGS[by.to_s]
    return segment.name if scope.nil?

    # `default:` rather than a bare lookup: `sector` is provider free text and
    # `region` could carry a value the config named before this list did, and a
    # missing label should show the value rather than "translation missing".
    t("portfolios.allocation.#{scope}.#{segment.name}", default: segment.name)
  end

  # The same palette, in the same order, as
  # time_series_chart_controller's SERIES_COLORS. Two copies of a list is a
  # cost; the alternative is the legend guessing what the chart drew, which is
  # worse -- a legend that disagrees with its chart is actively misleading.
  # A test asserts the two stay the same length and order.
  #
  # The first entry is `currentColor`: both the legend dot and the chart mount
  # carry `text-primary`, so the baseline follows the theme (gray-900 on light,
  # white on dark) instead of being painted the container's own colour.
  COMPARISON_COLORS = [
    "currentColor",
    "var(--color-blue-500)",
    "var(--color-green-600)",
    "var(--color-yellow-600)",
    "var(--color-destructive)",
    "var(--color-gray-400)"
  ].freeze

  def portfolio_comparison_color(index)
    COMPARISON_COLORS[index % COMPARISON_COLORS.length]
  end

  # The drivers that measure how the holdings performed. These read green or
  # red by direction, as the KPI cards' Trend does. The rest are cash or scope
  # moving in and out (external_net, composition) or the reconciliation residue
  # (unexplained): a withdrawal is not a loss and an account added is not a
  # gain, so those stay neutral and the sign alone says which way they went.
  PERFORMANCE_DRIVERS = %i[income fees market revaluations fx_effect].freeze

  def portfolio_driver_amount_class(key, amount)
    return "text-primary" unless PERFORMANCE_DRIVERS.include?(key.to_sym)

    if amount.positive?
      "text-success"
    elsif amount.negative?
      "text-destructive"
    else
      "text-primary"
    end
  end
end
