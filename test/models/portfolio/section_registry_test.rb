require "test_helper"

class Portfolio::SectionRegistryTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @period = Period.last_30_days
    @as_of = Date.current
    @statement = InvestmentStatement.new(@family, user: @user)
  end

  test "registers the built-in sections with their partials and locals" do
    sections = registry.sections

    assert_equal %w[kpis performance index_chart comparison drivers value_chart realized_gains income holdings accounts allocation exposure data_quality retirement], sections.map { |s| s[:key] }
    assert_equal %w[portfolios/kpi_row portfolios/performance portfolios/index_chart portfolios/comparison], sections.first(4).map { |s| s[:partial] }
    assert sections.all? { |s| s[:collapsible] }

    # Every partial gets its locals passed in: none of them reaches for
    # Date.current or Current.family on its own.
    sections.each do |section|
      assert_equal({ statement: @statement, period: @period, as_of: @as_of }, section[:locals].slice(:statement, :period, :as_of),
        "#{section[:key]} must receive the shared locals rather than reading them itself")
    end
  end

  # The six return figures come from ONE Portfolio::Performance for the request.
  # Six independently-derived figures could each re-read the period, which is
  # the class of defect the "one as_of, passed down" rule on this class exists
  # to prevent.
  test "the performance section reads every figure from one computation" do
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    @statement.expects(:performance).with(period: @period).returns(perf).once
    # The income section's trailing-twelve-months figure is a different window
    # on purpose; it is the only other caller, and it must not ask for THIS one.
    @statement.stubs(:performance).with { |period:| period != @period }
              .returns(Portfolio::Performance.new(family: @family, account_ids: [], period: @period))

    section = registry.sections.find { |s| s[:key] == "performance" }

    assert_equal "portfolios/performance", section[:partial]
    assert_same perf, section[:locals][:performance]
    assert_equal %i[twr annualized_twr mwr annualized_mwr volatility max_drawdown sharpe sortino].sort,
                 section[:locals][:returns].keys.sort
  end

  # nil is an outcome, not a gap: a figure whose rate is missing is
  # suppressed, as is one for an account with fewer than two balance days, and
  # the money-weighted return is withheld from a valuation-only scope. Passing nil through
  # rather than defaulting is what lets the card say "no data" instead of
  # printing a zero return that nobody earned.
  test "the performance section passes a withheld figure through as nil" do
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:time_weighted_return).returns(BigDecimal("0.21"))
    perf.stubs(:money_weighted_return).returns(nil)
    @statement.stubs(:performance).returns(perf)

    returns = registry.sections.find { |s| s[:key] == "performance" }[:locals][:returns]

    assert_equal BigDecimal("0.21"), returns[:twr]
    assert_nil returns[:mwr], "a withheld figure must not be defaulted to zero"
  end

  # The index is a level, not an amount: 121.34 means the portfolio returned
  # 21.34%. Series passes a non-Money value through untouched, which is what
  # lets the same chart controller draw it -- and is also what would let a
  # Money slip in unnoticed, so the payload is asserted rather than assumed.
  test "the index chart series carries rebased levels, not money" do
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:index_series).returns([
      [ Date.new(2026, 3, 1), BigDecimal("100") ],
      [ Date.new(2026, 3, 2), BigDecimal("110") ],
      [ Date.new(2026, 3, 3), BigDecimal("121.34") ]
    ])
    @statement.stubs(:performance).returns(perf)

    section = registry.sections.find { |s| s[:key] == "index_chart" }

    assert section[:visible]
    values = section[:locals][:series].values
    assert_equal 4, values.size, "the three levels after the base of 100"
    assert_equal BigDecimal("121.34"), values.last.value
    assert_not values.any? { |v| v.value.is_a?(Money) }, "an index level is not money"

    # Rounded before it reaches the wire. A chained level is a division result,
    # and nothing downstream rounds it: the hover would otherwise read
    # 112.30000000000000000000000000000311.
    # Built the way Portfolio::Performance builds it -- chained DIVISION
    # results, not a literal -- because that is what produces the long value.
    # Verified: this is 112.30000000000000000000000000000311, 32 places.
    r1 = (BigDecimal(1037) / BigDecimal(1000)) - 1
    r2 = (BigDecimal(1123) / BigDecimal(1037)) - 1
    chained = BigDecimal(100) * (1 + r1) * (1 + r2)
    assert_operator chained.to_s.split(".").last.length, :>, 4,
                    "the fixture must actually be long, or this test proves nothing"

    long = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    long.stubs(:index_series).returns([
      [ Date.new(2026, 3, 1), BigDecimal("100") ],
      [ Date.new(2026, 3, 2), chained ]
    ])
    @statement.stubs(:performance).returns(long)

    serialised = registry.sections.find { |s| s[:key] == "index_chart" }[:locals][:series].to_json
    assert_no_match(/\d+\.\d{4,}/, serialised,
                    "a level reaches the tooltip with two decimals, not thirty")
  end

  # Performance#index_series starts at the level after the first day's return,
  # 100 * (1 + r1). The chart starts from the base itself, on the day before,
  # so the first day's move is drawn and the tooltip measures it from 100.
  test "the index chart starts from a base of 100 the day before its first return" do
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:index_series).returns([
      [ Date.new(2026, 3, 2), BigDecimal("104.5") ],
      [ Date.new(2026, 3, 3), BigDecimal("102.25") ]
    ])
    @statement.stubs(:performance).returns(perf)

    series = registry.sections.find { |s| s[:key] == "index_chart" }[:locals][:series]

    assert_equal [ Date.new(2026, 3, 1), Date.new(2026, 3, 2), Date.new(2026, 3, 3) ], series.values.map(&:date)
    assert_equal [ 100, BigDecimal("104.5"), BigDecimal("102.25") ], series.values.map(&:value)
    base, first_day = series.values.first(2)
    assert_equal "flat", base.trend.direction, "nothing precedes the base"
    assert_equal 100, base.trend.current, "the tooltip reads the base's level from its trend"
    assert_equal 100, first_day.trend.previous
    assert_in_delta 4.5, first_day.trend.percent, 0.001, "the first day's return is measured from the base"
  end

  # from_raw_values demands two points, and a period with one day or none has
  # no line to draw. An empty chart says nothing the performance cards above
  # have not already said, so the section hides rather than drawing a blank box.
  test "the index chart section hides when there is no line to draw" do
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:index_series).returns([ [ Date.new(2026, 3, 1), BigDecimal("100") ] ])
    @statement.stubs(:performance).returns(perf)

    section = registry.sections.find { |s| s[:key] == "index_chart" }

    assert_not section[:visible]
    assert_nil section[:locals][:series]
  end

  test "the accounts section is visible only when the family has investment accounts" do
    assert registry.sections.find { |s| s[:key] == "accounts" }[:visible]

    empty_statement = InvestmentStatement.new(families(:empty), user: nil)
    empty = Portfolio::SectionRegistry.new(statement: empty_statement, period: @period, as_of: @as_of, user: @user).sections
    assert_not empty.find { |s| s[:key] == "accounts" }[:visible]
  end

  # The KPI row, the performance cards and the value chart speak for
  # themselves when empty: each says there is not enough data rather than
  # disappearing. (The controller shows the whole-page empty state anyway.)
  test "the KPI row, the performance cards and the value chart stay visible for a family with no data" do
    empty_statement = InvestmentStatement.new(families(:empty), user: nil)
    empty = Portfolio::SectionRegistry.new(statement: empty_statement, period: @period, as_of: @as_of, user: @user).sections

    assert_equal %w[kpis performance value_chart realized_gains income retirement], empty.select { |s| s[:visible] }.map { |s| s[:key] }
  end

  # Every period-dependent figure reads the registry's period. A custom range
  # differs from every default, so a figure that fell back to one would show.
  test "the KPI row and the value chart read the registry's period" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: 3.days.ago.to_date)
    accounts(:investment).balances.create!(date: period.start_date, balance: 100, cash_balance: 100, currency: "USD")
    # The fixture's figures are the same for any period, so these three are
    # pinned by the argument they are asked with rather than by their value.
    trend = Trend.new(current: Money.new(110, "USD"), previous: Money.new(100, "USD"))
    totals = @statement.totals(period: period)
    @statement.expects(:period_return_trend).with(period: period).returns(trend)
    @statement.expects(:period_return_unconvertible_count).with(period: period).returns(2)
    @statement.expects(:period_return_unpriced_count).with(period: period).returns(1)
    # net_contributions reads totals for the same period, hence at least once.
    @statement.expects(:totals).with(period: period).at_least_once.returns(totals)

    sections = registry(period: period).sections.index_by { |s| s[:key] }
    kpis = sections["kpis"][:locals][:kpis]

    assert_same trend, kpis[:period_return]
    assert_equal 2, kpis[:period_return_unconvertible]
    assert_equal 1, kpis[:period_return_unpriced]
    assert_equal totals.total_income, kpis[:income]
    assert_equal @statement.net_contributions(period: period), kpis[:net_contributions]
    assert_equal @statement.value_series(period: period).values.size, sections["value_chart"][:locals][:series].values.size
    assert_equal period.end_date, sections["value_chart"][:locals][:series].values.last.date
  end

  test "the KPI row carries the statement's current figures" do
    kpis = registry.sections.find { |s| s[:key] == "kpis" }[:locals][:kpis]

    assert_equal @statement.portfolio_value_money, kpis[:value]
    assert_equal %i[value value_unconvertible day_change day_change_coverage unrealized unrealized_missing_cost_basis
                    unrealized_unconvertible period_return period_return_unconvertible period_return_unpriced
                    net_contributions income], kpis.keys
  end

  # A balance the database holds as NULL (validations keep it out of forms,
  # not out of the column) adds zero to the value rather than failing the page.
  test "the KPI row counts an account with no balance as zero" do
    before = registry.sections.find { |s| s[:key] == "kpis" }[:locals][:kpis][:value]

    empty = @family.accounts.create!(name: "Empty brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    empty.update_column(:balance, nil)
    @statement = InvestmentStatement.new(@family, user: @user)
    assert_includes @statement.investment_accounts, empty, "the premise: the statement reads the account with no balance"

    kpis = registry.sections.find { |s| s[:key] == "kpis" }[:locals][:kpis]

    assert_equal before, kpis[:value]
  end

  # Created in reverse name order, so the cards come back by name only if the
  # query asks for it.
  test "the accounts section lists the cards in name order" do
    zeta = @family.accounts.create!(name: "Zeta brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    alpha = @family.accounts.create!(name: "Alpha brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_includes cards, zeta
    assert_operator cards.index(alpha), :<, cards.index(zeta)
    assert_equal @statement.investment_accounts.to_a.sort_by(&:id), cards.sort_by(&:id),
      "the cards must be exactly the statement's investment accounts"
  end

  # The associations the card logos read are preloaded with the cards, not
  # left to load once per card.
  test "the account cards come with everything their logos read preloaded" do
    logoed = accounts(:investment)
    logoed.logo.attach(io: StringIO.new("logo"), filename: "logo.png", content_type: "image/png")
    provider = LunchflowAccount.create!(lunchflow_item: lunchflow_items(:one), account_id: "lf_registry_logo",
                                        name: logoed.name, currency: "USD")
    AccountProvider.create!(account: logoed, provider: provider)
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_not_empty cards
    cards.each do |account|
      %i[logo_attachment accountable plaid_account simplefin_account account_providers].each do |name|
        assert account.association(name).loaded?, "#{name} is not preloaded on #{account.name}"
      end
    end
    card = cards.find { |account| account.id == logoed.id }
    assert card.logo_attachment.association(:blob).loaded?, "the logo's blob is not preloaded"
    assert_not_empty card.account_providers
    card.account_providers.each do |link|
      assert link.association(:provider).loaded?, "the provider link's provider is not preloaded"
    end
  end

  test "the account cards ignore case when ordering by name" do
    lower = @family.accounts.create!(name: "alpha brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    upper = @family.accounts.create!(name: "Beta brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_operator cards.index(lower), :<, cards.index(upper)
  end

  # The cards read names through NameSortKey, as the sidebar does, so an
  # accented name sits with its letter rather than after "z".
  test "the account cards sort an accented name with its letter, whatever its case" do
    names = [ "Zebra brokerage", "Épargne", "Fidelity", "acme brokerage" ]
    names.each do |name|
      @family.accounts.create!(name: name, balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    end
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_equal [ "acme brokerage", "Épargne", "Fidelity", "Zebra brokerage" ], cards.select { |card| names.include?(card.name) }.map(&:name)
  end

  # Names with no Latin form keep their characters, so two distinct names
  # sort by name, not by id.
  test "the account cards keep non-Latin names apart" do
    ids = { "甲" => "11111111-0000-4000-8000-000000000000", "乙" => "99999999-0000-4000-8000-000000000000" }
    ids.each do |name, id|
      @family.accounts.create!(id: id, name: name, balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    end
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    # 乙 (U+4E59) before 甲 (U+7532) by name, although 甲 has the lower id.
    assert_equal [ "乙", "甲" ], cards.select { |card| ids.key?(card.name) }.map(&:name)
  end

  # The cards follow the viewing user's sidebar order, whichever they chose:
  # names through NameSortKey, balances in the family's currency (Æble's 140
  # EUR is 280 USD, so it sorts above Bravo's 250), manual positions first
  # and the rest after them by name.
  test "the account cards follow the user's account order" do
    ExchangeRate.stubs(:rates_for).returns({ "EUR" => 2 })
    balances = { "Zulu brokerage" => [ 300, "USD" ], "Æble brokerage" => [ 140, "EUR" ],
                 "Bravo brokerage" => [ 250, "USD" ], "écu brokerage" => [ 50, "USD" ] }
    created = balances.to_h do |name, (balance, currency)|
      [ name, @family.accounts.create!(name: name, balance: balance, currency: currency, accountable: Investment.new, owner: @user) ]
    end
    @user.update_manual_account_order("investment", [ created["Zulu brokerage"].id, created["écu brokerage"].id ])

    {
      "name_asc" => [ "Æble brokerage", "Bravo brokerage", "écu brokerage", "Zulu brokerage" ],
      "name_desc" => [ "Zulu brokerage", "écu brokerage", "Bravo brokerage", "Æble brokerage" ],
      "balance_asc" => [ "écu brokerage", "Bravo brokerage", "Æble brokerage", "Zulu brokerage" ],
      "balance_desc" => [ "Zulu brokerage", "Æble brokerage", "Bravo brokerage", "écu brokerage" ],
      "manual" => [ "Zulu brokerage", "écu brokerage", "Æble brokerage", "Bravo brokerage" ]
    }.each do |order, expected|
      @user.update!(default_account_order: order)
      @statement = InvestmentStatement.new(@family, user: @user)

      cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

      assert_equal expected, cards.select { |card| balances.key?(card.name) }.map(&:name), order
    end
  end

  # Manual positions count within an account group, and the cards hold two
  # (Investment and Crypto), so they run group by group as the sidebar lists
  # them, each group's saved positions first, rather than interleaving.
  test "manual card order keeps each account group together" do
    names = [ "Zed brokerage", "Yak brokerage", "Bee coin", "Ant coin" ]
    created = names.to_h do |name|
      accountable = name.end_with?("coin") ? Crypto.new : Investment.new
      [ name, @family.accounts.create!(name: name, balance: 100, currency: "USD", accountable: accountable, owner: @user) ]
    end
    @user.update_manual_account_order("investment", [ created["Zed brokerage"].id, created["Yak brokerage"].id ])
    @user.update_manual_account_order("crypto", [ created["Bee coin"].id, created["Ant coin"].id ])
    @user.update!(default_account_order: "manual")
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_equal names, cards.select { |card| names.include?(card.name) }.map(&:name)
  end

  # A balance the database holds as NULL (validations keep it out of forms,
  # not out of the column) sorts as 0 rather than failing the page.
  test "a card with no balance sorts as zero" do
    empty = @family.accounts.create!(name: "Empty brokerage", balance: 100, currency: "USD", accountable: Investment.new, owner: @user)
    empty.update_column(:balance, nil)
    small = @family.accounts.create!(name: "Small brokerage", balance: 1, currency: "USD", accountable: Investment.new, owner: @user)
    @user.update!(default_account_order: "balance_asc")
    @statement = InvestmentStatement.new(@family, user: @user)

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_operator cards.index(empty), :<, cards.index(small)
  end

  # The cards are the statement's own records, sorted in memory, not a second
  # accounts query: each card is the very record the statement loaded.
  test "the account cards are the statement's own records" do
    loaded = @statement.investment_accounts.to_a

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_not_empty cards
    assert cards.all? { |card| loaded.any? { |account| account.equal?(card) } }, "a card was loaded again rather than taken from the statement"
  end

  # Same-named cards are ordered by id, not by the order rows come back in:
  # they are inserted in descending id and the statement returns them that
  # way too, so neither storage order nor statement order is id order.
  test "account cards with the same name are ordered by id whatever order the statement returns" do
    same = %w[f d b].map do |digit|
      @family.accounts.create!(id: "#{digit * 8}-0000-4000-8000-000000000000", name: "Same brokerage", balance: 100,
                               currency: "USD", accountable: Investment.new, owner: @user)
    end
    @statement.stubs(:investment_accounts).returns(@family.accounts.where(id: same.map(&:id)).order(id: :desc))

    cards = registry.sections.find { |s| s[:key] == "accounts" }[:locals][:accounts]

    assert_equal same.map(&:id).sort, cards.map(&:id)
  end

  test "orders sections by the user's saved order, appending anything it omits" do
    @user.update_section_preferences("portfolio", order: %w[value_chart kpis])

    assert_equal %w[value_chart kpis performance index_chart comparison drivers realized_gains income holdings accounts allocation exposure data_quality retirement],
                 registry.sections.map { |s| s[:key] }
  end

  test "a saved order that repeats a key renders that section once" do
    @user.update_section_preferences("portfolio", order: %w[value_chart kpis value_chart])

    keys = registry.sections.map { |s| s[:key] }

    assert_equal keys.uniq, keys
    assert_equal %w[value_chart kpis], keys.first(2)
  end

  test "ignores keys in the saved order that no longer exist" do
    @user.update_section_preferences("portfolio", order: %w[gone value_chart])

    assert_equal %w[value_chart kpis performance index_chart comparison drivers realized_gains income holdings accounts allocation exposure data_quality retirement],
                 registry.sections.map { |s| s[:key] }
  end

  test "appends extra sections after the built-ins" do
    stub = {
      key: "stub",
      title: "portfolios.sections.kpis",
      partial: "portfolios/kpi_row",
      locals: { statement: @statement, period: @period, as_of: Date.current },
      visible: true,
      collapsible: true
    }

    sections = registry(extra_sections: [ stub ]).sections

    assert_equal "stub", sections.last[:key]
    assert_equal 15, sections.size
  end

  # A family whose investment accounts hold nothing has no rows to list, so
  # the section stays out rather than drawing an empty table.
  test "the holdings section is visible only when the family holds a security" do
    assert registry.sections.find { |s| s[:key] == "holdings" }[:visible]

    Holding.where(account: @statement.investment_accounts).delete_all
    @statement = InvestmentStatement.new(@family, user: @user)
    sections = registry.sections

    assert_not sections.find { |s| s[:key] == "holdings" }[:visible]
    assert sections.find { |s| s[:key] == "accounts" }[:visible], "the accounts still list with nothing held"
  end

  # A fund with nothing stored is not an expansion: the section appears only
  # once some fund is opened into its holdings.
  test "the exposure section is visible only when a held fund has stored holdings" do
    fund = Security.create!(ticker: "EXPV", name: "Fund", exchange_operating_mic: "XNAS", asset_sub_class: "etf")
    accounts(:investment).holdings.create!(security: fund, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
    assert_not registry.sections.find { |s| s[:key] == "exposure" }[:visible]

    fund.constituents.create!(ticker: "EXPC", weight: 40)
    @statement = InvestmentStatement.new(@family, user: @user)
    section = registry.sections.find { |s| s[:key] == "exposure" }

    assert section[:visible]
    assert_kind_of InvestmentStatement::Exposure, section[:locals][:exposure]
  end

  # The statement falls back on its own for an unknown sort, so the view must
  # be told what it fell back to, or no header shows the sort it sees.
  test "passes the effective sort and direction to the holdings locals" do
    holdings = Portfolio::SectionRegistry.new(
      statement: @statement, period: @period, as_of: @as_of, user: @user, sort: "unsupported", dir: "asc"
    ).sections.find { |s| s[:key] == "holdings" }

    assert_equal [ "value", "asc" ], [ holdings[:locals][:sort], holdings[:locals][:dir] ]
    values = holdings[:locals][:rows].map { |row| row.amount.amount }
    assert_equal values.sort, values, "the rows are in the order the locals name"
  end

  test "passes the sort and direction through to the holdings locals" do
    # Ticker order and name order disagree for this one: it sorts last by
    # ticker and first by name, so a name sort that secretly ordered by
    # ticker would put it in the wrong place.
    zebra = Security.create!(ticker: "ZZZA", name: "Aardvark Holdings")
    Holding.create!(
      account: accounts(:investment), security: zebra, date: Date.current,
      qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true
    )

    holdings = Portfolio::SectionRegistry.new(
      statement: @statement, period: @period, as_of: @as_of, user: @user, sort: "name", dir: "asc"
    ).sections.find { |s| s[:key] == "holdings" }

    assert_equal "name", holdings[:locals][:sort]
    assert_equal "asc", holdings[:locals][:dir]
    rows = holdings[:locals][:rows]
    names = rows.map { |row| row.name.downcase }
    assert_equal names.sort, names, "sort: \"name\" must order by security name, not ticker"
    assert_equal "ZZZA", rows.first.ticker, "the name sort must put Aardvark first despite its ticker"
  end

  # R7 reports fees as a POSITIVE magnitude that REDUCES the change, and R12's
  # identity subtracts it:
  #
  #   external_net + composition + income - fees + market + revaluations
  #     + fx_effect == value_close - value_open
  #
  # A table that rendered each component as given would show fees ADDING to the
  # portfolio, and would not sum to the change printed beneath it. The signing
  # is a contract rule, so it lives in the registry, and this is what pins it.
  test "the drivers table signs fees against the change, and reconciles" do
    drivers = stub_drivers(value_open: 1_000, value_close: 1_150,
                           external_net: 100, income: 30, fees: 20, market: 40)
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:drivers).returns(drivers)
    @statement.stubs(:performance).returns(perf)

    contributions = registry.sections.find { |s| s[:key] == "drivers" }[:locals][:contributions]

    assert_equal(-BigDecimal(20), contributions.to_h[:fees], "fees reduce the change, so they render negative")
    assert_equal BigDecimal(100), contributions.to_h[:external_net]

    # The row that matters: what the table shows must add up to what it says
    # the change was.
    assert_equal BigDecimal(150), contributions.sum { |_key, amount| amount }
    assert_equal drivers[:change], contributions.sum { |_key, amount| amount }

    # The local that drives the "these figures do not reconcile" alert. Without
    # asserting it, a broken driver_reconciles? could invert the alert while
    # every assertion above stayed green.
    assert registry.sections.find { |s| s[:key] == "drivers" }[:locals][:reconciles],
           "a decomposition that adds up reports as reconciled"
  end

  # A period with no fees does not need a fees row saying zero, and
  # `unexplained` is expected to be zero -- it is measured rather than defined
  # so, which is why a NON-zero one has to be shown rather than swallowed.
  test "the drivers table drops zero components but keeps a real unexplained" do
    quiet = stub_drivers(value_open: 1_000, value_close: 1_100, market: 100)
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:drivers).returns(quiet)
    @statement.stubs(:performance).returns(perf)

    keys = registry.sections.find { |s| s[:key] == "drivers" }[:locals][:contributions].map(&:first)
    assert_equal [ :market ], keys, "a period with only market movement lists only market"

    noisy = stub_drivers(value_open: 1_000, value_close: 1_100, market: 90, unexplained: 10)
    perf2 = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf2.stubs(:drivers).returns(noisy)
    @statement.stubs(:performance).returns(perf2)

    section = registry.sections.find { |s| s[:key] == "drivers" }
    keys = section[:locals][:contributions].map(&:first)
    assert_includes keys, :unexplained, "a measured gap must be shown, not folded away"
    assert_not section[:locals][:reconciles],
               "and the table says so, rather than leaving the reader to spot the row"
  end

  # R12 defines reconciliation at a CENT, not at exact zero, and a
  # multi-currency scope accumulates sub-cent residue by construction: entry
  # flows convert entry -> family at t-1 while balance-row flows went
  # entry -> account at the entry date and then account -> family.
  #
  # At exact zero a residual of 0.004 would raise the "these figures do not
  # reconcile" banner and print an "Unexplained $0.00" row -- a gap the figure
  # itself denies.
  test "a sub-cent residual reconciles and is not listed" do
    drivers = stub_drivers(value_open: 1_000, value_close: 1_100, market: 100,
                           unexplained: BigDecimal("0.004"))
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:drivers).returns(drivers)
    @statement.stubs(:performance).returns(perf)

    section = registry.sections.find { |s| s[:key] == "drivers" }

    assert section[:locals][:reconciles], "a sub-cent residual is what the contract calls reconciled"
    assert_not_includes section[:locals][:contributions].map(&:first), :unexplained,
                        "and a row that rounds to nothing says nothing"
  end

  # The other side of the boundary: a residual ABOVE the cent is a real gap and
  # must still be shown, so the tolerance cannot quietly swallow a finding.
  test "a residual above the tolerance is still reported" do
    drivers = stub_drivers(value_open: 1_000, value_close: 1_100, market: 90,
                           unexplained: BigDecimal("10"))
    perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    perf.stubs(:drivers).returns(drivers)
    @statement.stubs(:performance).returns(perf)

    section = registry.sections.find { |s| s[:key] == "drivers" }

    assert_not section[:locals][:reconciles]
    assert_includes section[:locals][:contributions].map(&:first), :unexplained
  end

  # The two tests above sit at 0.004 and at 10, so nothing between them is
  # pinned: with those fixtures alone, changing `<=` to `<` passes, and so does
  # widening the tolerance to half a unit. The boundary is the claim the
  # constant makes, so the boundary is what is asserted -- a residual exactly at
  # one cent reconciles, and one a thousandth above it does not.
  test "the reconcile boundary is the cent itself, inclusive" do
    assert_equal BigDecimal("0.01"), Portfolio::Drivers::RECONCILE_TOLERANCE,
                 "the figure itself, not whatever the constant says: it is one minor unit " \
                 "of a two-decimal currency, and a wider one would swallow a real gap"

    [ [ BigDecimal("0.01"), true ],
      [ BigDecimal("0.011"), false ] ].each do |residual, expected|
      drivers = stub_drivers(value_open: 1_000, value_close: 1_100,
                             market: BigDecimal(100) - residual, unexplained: residual)
      perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
      perf.stubs(:drivers).returns(drivers)
      @statement.stubs(:performance).returns(perf)

      section = registry.sections.find { |s| s[:key] == "drivers" }

      assert_equal expected, section[:locals][:reconciles],
                   "a residual of #{residual.to_s('F')} must #{expected ? '' : 'not '}reconcile"
      assert_equal expected, section[:locals][:contributions].map(&:first).exclude?(:unexplained),
                   "and the row must #{expected ? 'not ' : ''}be listed with it"
    end
  end

  # The section and Portfolio::Drivers both decide what "reconciles" means --
  # the section re-derives it from `unexplained` because Performance caches
  # `drivers.to_h` rather than the object -- and the two literals had already
  # drifted once, exact zero here against a cent there, so the table called a
  # period unreconciled while the model called it reconciled. They read one
  # constant now, and this fails if either grows its own again.
  test "the section and the drivers model reconcile at the same figures" do
    [ BigDecimal("0.01"), BigDecimal("0.011") ].each do |residual|
      drivers = stub_drivers(value_open: 1_000, value_close: 1_100,
                             market: BigDecimal(100) - residual, unexplained: residual)
      perf = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
      perf.stubs(:drivers).returns(drivers)
      @statement.stubs(:performance).returns(perf)

      model = Portfolio::Drivers.allocate
      model.stubs(:unexplained).returns(residual)
      model.stubs(:daily_returns).returns(stub(currency: @family.currency))

      assert_equal model.reconciles?, registry.sections.find { |s| s[:key] == "drivers" }[:locals][:reconciles],
                   "the table and the model must agree at a residual of #{residual.to_s('F')}"
    end
  end

  # B2, and it is a GIPS point rather than a preference. Each account's line is
  # computed with ITS OWN id as the scope, not the wider portfolio: money moved
  # from account A to account B is internal to the portfolio and a CONTRIBUTION
  # to B. A line labelled "B" has to answer "what did B return", so B's scope
  # is B. Passing the wider scope would keep the transfer internal and report
  # the arriving money as B's investment return -- the same defect class as
  # #151, one level up.
  test "each comparison line is scoped to its own account, not the portfolio" do
    create_portfolio_account(family: @family, name: "Second")
    built = []

    Portfolio::Performance.stubs(:new).with do |args|
      built << args
      true
    end.returns(stub_index_performance)

    registry.send(:comparison_series)

    lines = built.select { |args| args[:account_ids].size == 1 }
    assert lines.any?, "each line is built from a single account"

    # The assertion is about scope_account_ids, NOT account_ids. Widening the
    # scope is exactly what DailyReturns documents as the way to keep internal
    # transfers internal, so a test that only checked account_ids would pass
    # against the mistake it exists to prevent -- which the first version of
    # this test did.
    lines.each do |args|
      scope = args[:scope_account_ids]
      assert scope.nil? || scope == args[:account_ids],
             "a line named for one account must not be scoped to the whole portfolio: " \
             "money moved from another account is a contribution to this one, not its return"
    end
  end

  # D7's cap, and the reason it exists: each line costs one
  # Portfolio::Performance, so an uncapped comparison would make the page's cost
  # grow with the number of accounts a family holds.
  test "the comparison plots at most five accounts plus the whole portfolio" do
    7.times { |i| create_portfolio_account(family: @family, name: "Acct #{i}") }
    Portfolio::Performance.any_instance.stubs(:index_series).returns(two_points)

    series = registry.send(:comparison_series)

    assert_operator series.size, :<=, Portfolio::SectionRegistry::COMPARISON_LIMIT + 1
    assert_equal I18n.t("portfolios.comparison.whole_portfolio"), series.first[:label],
                 "the portfolio is the baseline the others are read against, so it is drawn first"
  end

  # The comment on the section says it is hidden when there is nothing to
  # compare, and the predicate said `size > 1` -- which one account satisfies,
  # because the baseline is a line too. The whole portfolio and its only account
  # are the same series: the aggregate Performance and the per-account one are
  # built over the same holdings, so the reader gets two identical lines and a
  # legend implying they differ.
  # The comparison keeps the five highest-value accounts. When candidates TIE on
  # every sort key -- which the page reaches easily, because an account with no
  # balance history has no closing value at all and the key then collapses to
  # the name -- the winner was decided by whatever order the accounts arrived
  # in. That order comes from a query with no ORDER BY, so it is not stable, and
  # two identical requests could plot two different sets of five.
  #
  # This is asserted by feeding the SAME accounts in two different orders rather
  # than by re-running and hoping: a tiebreak that depends on input order fails
  # it every time, where a repeat-until-it-flakes test fails only sometimes.
  test "the comparison picks the same accounts however the candidates are ordered" do
    tied = 8.times.map { create_portfolio_account(family: @family, name: "Tied broker") }

    first_pass = comparison_picks_for(tied)
    second_pass = comparison_picks_for(tied.reverse)

    assert_equal Portfolio::SectionRegistry::COMPARISON_LIMIT, first_pass.size,
                 "the fixture must reach the cap, or the ordering question never arises"
    assert_equal first_pass, second_pass,
                 "reversing the candidate order changed which accounts the comparison plots"
  end

  test "a family with a single account gets no comparison section" do
    only = create_portfolio_account(family: @family, name: "Only broker")
    @statement.stubs(:historical_scope).returns(
      stub(accounts: [ only ], account_ids: [ only.id ], active_until_dates: {})
    )
    Portfolio::Performance.any_instance.stubs(:index_series).returns(two_points)

    series = registry.send(:comparison_series)
    assert_equal 2, series.size, "the premise: a baseline and the one account under it"

    comparison = registry.sections.find { |section| section[:key] == "comparison" }
    assert_not comparison[:visible],
               "one account against the portfolio it is the entirety of compares nothing"
  end

  # The levels reach the browser inside a `data-...-series-value` attribute, one
  # per point per line, up to six lines. A chained level is a BigDecimal
  # division result and nothing downstream trims it, so unrounded they are ~35
  # digits each. index_chart_series already rounds for the same reason.
  test "comparison levels are serialised rounded, not at BigDecimal's full width" do
    create_portfolio_account(family: @family, name: "Second broker")
    long = [ [ Date.new(2026, 1, 1), BigDecimal(100) ],
             [ Date.new(2026, 1, 2), BigDecimal(1_000) / BigDecimal(7) ] ]
    Portfolio::Performance.any_instance.stubs(:index_series).returns(long)

    values = registry.send(:comparison_series).flat_map { |line| line[:values].map { |point| point[:value] } }

    assert values.any?, "the fixture has to actually draw lines"
    values.each do |value|
      assert_operator value.to_s("F").split(".").last.length, :<=, 2,
                      "#{value} reaches the attribute with more than two decimal places"
    end
  end

  # Deterministic selection: name breaks a tie, so the plotted set does not
  # depend on whatever order the database returns.
  test "accounts of equal value are chosen by name, not by database order" do
    %w[Zeta Alpha].each { |name| create_portfolio_account(family: @family, name: name) }
    Portfolio::Performance.any_instance.stubs(:index_series).returns(two_points)

    chosen = registry.send(:comparison_accounts).map(&:name)

    # Both new accounts hold nothing, as do the fixture accounts, so every
    # value is zero and NAME is the only thing separating them. Asserted
    # unconditionally: if either ever dropped out of the selection this should
    # fail loudly rather than skip itself.
    assert_includes chosen, "Alpha"
    assert_includes chosen, "Zeta"
    assert_operator chosen.index("Alpha"), :<, chosen.index("Zeta"),
                    "equal value ties break alphabetically, not by insertion order"
  end

  # A closed broker keeps its history in the aggregate -- that is what
  # historical_scope is for -- but it must not spend one of the five comparison
  # slots. It would rank on its large final balance, then lose its line to the
  # two-point guard, and a live account would go undrawn for it.
  test "an account closed before the period end does not take a comparison slot" do
    closed = create_portfolio_account(family: @family, name: "Closed broker")
    @statement.stubs(:historical_scope).returns(
      stub(accounts: [ closed ], account_ids: [ closed.id ],
           active_until_dates: { closed.id => @period.date_range.end - 5 })
    )

    assert_empty registry.send(:comparison_accounts),
                 "an account whose cut-off predates the period end is not a candidate"
  end

  # The palette is written twice -- once in Ruby for the legend, once in JS for
  # the lines -- and a legend that disagrees with its chart mislabels every
  # series. The comment on COMPARISON_COLORS promises this test; it now exists.
  test "the legend palette matches the chart controller's, in order" do
    js = Rails.root.join("app/javascript/controllers/time_series_chart_controller.js").read
    block = js[/static SERIES_COLORS = \[(.*?)\]/m, 1]
    assert block, "SERIES_COLORS not found in the controller"

    from_js = block.scan(/"([^"]+)"/).flatten

    assert_equal PortfoliosHelper::COMPARISON_COLORS, from_js,
                 "the legend and the chart must draw the same colours in the same order"
  end

  # A series colour has to be readable on the surface the chart is drawn on, and
  # in dark mode that surface IS gray-900: `_generated.css` sets
  # `--color-container: var(--color-gray-900)` under `[data-theme="dark"]`, and
  # the section wrapper is `bg-container`. The baseline -- the line every other
  # line is read against -- was `var(--color-gray-900)`, which has no dark
  # override, so it was #171717 drawn on #171717, and its legend dot with it.
  #
  # Read out of the stylesheet rather than hard-coded, so that a later change to
  # what `--color-container` resolves to is caught here instead of going dark
  # again silently.
  test "no series colour is the container's own colour in dark mode" do
    css = Rails.root.join("app/assets/tailwind/sure-design-system/_generated.css").read
    dark = css[/\[data-theme="dark"\]\s*\{(.*?)^  \}/m, 1]
    assert dark, "the dark theme block was not found in the design system"

    container = dark[/--color-container:\s*([^;]+);/, 1]&.strip
    assert_equal "var(--color-gray-900)", container,
                 "the premise: in dark mode a container is painted gray-900"

    assert_not_includes PortfoliosHelper::COMPARISON_COLORS, container,
                        "a line painted the container's own colour is an invisible line"
  end

  test "sections are visible only when the family has data for them" do
    visible = registry.sections.select { |s| s[:visible] }.map { |s| s[:key] }
    assert_includes visible, "holdings"
    assert_includes visible, "accounts"
    assert_includes visible, "allocation"

    # A family with no investment accounts has nothing to list beyond the
    # sections that speak for themselves when empty: the KPI row, the value
    # chart and the realised-P&L timeline, each of which says so rather than
    # disappearing. (The controller shows the whole-page empty state anyway.)
    empty_statement = InvestmentStatement.new(families(:empty), user: nil)
    empty = Portfolio::SectionRegistry.new(statement: empty_statement, period: @period, as_of: @as_of, user: @user).sections
    # `income` is always-on for the reason realized_gains is: a period that paid
    # nothing is a fact, and the section says so.
    # `performance` joins kpis, value_chart and realized_gains as always-on: a
    # period with no computable figure is a fact worth stating, where a
    # vanishing section reads as "this page does not do returns". The same
    # argument #171 made for realised P&L, which is why both are here.
    # `retirement` is the viewer's own FIRE card (#127): it is about their
    # spending and savings, not this family's holdings, and says what is
    # missing when there is no spending to work from.
    assert_equal %w[kpis performance value_chart realized_gains income retirement], empty.select { |s| s[:visible] }.map { |s| s[:key] }
  end

  test "passes the sort, direction and grouping through to the holdings and allocation locals" do
    # Ticker order and name order disagree for this one: it sorts last by
    # ticker and first by name, so a name sort that secretly ordered by
    # ticker would put it in the wrong place.
    zebra = Security.create!(ticker: "ZZZA", name: "Aardvark Holdings")
    Holding.create!(
      account: accounts(:investment), security: zebra, date: Date.current,
      qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true
    )

    sections = Portfolio::SectionRegistry.new(
      statement: @statement, period: @period, as_of: @as_of, user: @user, sort: "name", dir: "asc", by: "kind"
    ).sections.index_by { |s| s[:key] }

    assert_equal "name", sections["holdings"][:locals][:sort]
    assert_equal "asc", sections["holdings"][:locals][:dir]
    assert_equal "kind", sections["allocation"][:locals][:by]
    # Ticker order and name order deliberately disagree, so an assertion that
    # only compared a sorted list against itself would pass either way.
    rows = sections["holdings"][:locals][:rows]
    names = rows.map { |row| row.name.downcase }
    assert_equal names.sort, names, "sort: \"name\" must order by security name, not ticker"
    assert_equal "ZZZA", rows.first.ticker, "the name sort must put Aardvark first despite its ticker"
    assert sections["data_quality"][:locals].key?(:issues)
    assert_equal %i[value value_unconvertible day_change day_change_coverage unrealized unrealized_missing_cost_basis
                    unrealized_unconvertible period_return period_return_unconvertible period_return_unpriced
                    net_contributions income], sections["kpis"][:locals][:kpis].keys
    assert_kind_of Series, sections["value_chart"][:locals][:series]
  end

  test "a saved order can place an extra section among the built-ins" do
    stub = { key: "stub", title: "portfolios.sections.kpis", partial: "portfolios/kpi_row",
             locals: {}, visible: true, collapsible: true }
    @user.update_section_preferences("portfolio", order: %w[stub kpis])

    assert_equal %w[stub kpis performance index_chart comparison drivers value_chart realized_gains income holdings accounts allocation exposure data_quality retirement],
                 registry(extra_sections: [ stub ]).sections.map { |s| s[:key] }
  end

  # The bar chart's axis tick is `short_label`. Bare "%b" prints two identical
  # "Mar" ticks when a range spans more than one calendar year, so the year is
  # carried only when it has to be -- inside one year the bare month is what
  # fits the axis.
  test "axis ticks carry the year only when the buckets span more than one" do
    account = accounts(:investment)
    within_one_year = [ Date.new(2026, 3, 10), Date.new(2026, 5, 12) ]
    across_two = [ Date.new(2025, 3, 10), Date.new(2026, 3, 10) ]

    (within_one_year + across_two).uniq.each do |date|
      Holding.create!(account: account, security: securities(:aapl), date: date, qty: 10,
                      price: 150, amount: 1_500, currency: "USD",
                      cost_basis: 100, cost_basis_locked: true)
    end

    within_one_year.each { |date| sell_on(account, date) }
    @period = Period.custom(start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 12, 31))
    assert_equal %w[Mar May], bars.map { |bar| bar[:short_label] },
                 "one calendar year needs no year on the tick"

    across_two.each { |date| sell_on(account, date) }
    @period = Period.custom(start_date: Date.new(2025, 1, 1), end_date: Date.new(2026, 12, 31))
    assert_equal [ "Mar 25", "Mar 26", "May 26" ], bars.map { |bar| bar[:short_label] },
                 "two Marches in one chart have to be told apart"
  end

  # The accounts section is rendered from the locals the registry builds, so
  # rendering every card -- logo included -- runs no query per card: the count
  # is the same however many provider-linked accounts there are. The accounts
  # load itself happens when the sections are built, before the capture; the
  # controller test's full-request count covers it.
  test "the accounts section's query count does not grow with provider-linked accounts" do
    link_investment_account(0)
    one = accounts_section_queries

    link_investment_account(1)
    link_investment_account(2)
    three = accounts_section_queries

    assert_equal one[:cards] + 2, three[:cards], "the two new linked accounts did not render as cards"
    assert_equal one[:queries], three[:queries],
      "the accounts section's queries grew with the number of linked accounts"
  end

  private
    def stub_section
      { key: "stub", title: "portfolios.sections.accounts", partial: "portfolios/accounts",
        locals: {}, visible: true, collapsible: true }
    end

    def registry(extra_sections: [], period: @period)
      Portfolio::SectionRegistry.new(
        statement: @statement,
        period: period,
        as_of: @as_of,
        user: @user,
        extra_sections: extra_sections
      )
    end

    def link_investment_account(index)
      account = @family.accounts.create!(name: "Linked brokerage #{index}", balance: 1_000, currency: "USD",
                                         accountable: Investment.new, owner: @user)
      provider = LunchflowAccount.create!(lunchflow_item: lunchflow_items(:one), account_id: "lf_registry_#{index}",
                                          name: account.name, currency: "USD")
      AccountProvider.create!(account: account, provider: provider)
    end

    # A fresh statement and registry per measurement, so nothing memoised by
    # an earlier one is carried over. The capture covers the partial's render:
    # an association the registry did not preload is read lazily per card, so
    # that is where a per-card query lands.
    def accounts_section_queries
      @statement = InvestmentStatement.new(@family, user: @user)
      section = registry.sections.find { |s| s[:key] == "accounts" }
      html = nil

      queries = capture_sql_queries do
        html = ApplicationController.render(partial: section[:partial], locals: section[:locals])
      end

      { queries: queries.size, cards: Nokogiri::HTML.fragment(html).css("#portfolio-accounts a").size }
    end

    def bars
      registry.sections.find { |section| section[:key] == "realized_gains" }[:locals][:bars]
    end

    def sell_on(account, date)
      account.entries.create!(
        name: "Sell", date: date, amount: BigDecimal(300), currency: "USD",
        entryable: Trade.new(security: securities(:aapl), qty: -2, price: 150,
                             currency: "USD", investment_activity_label: "Sell")
      )
    end

    # A Portfolio::Drivers whose components are whatever the test names, so a
    # table test does not depend on building balance history that produces
    # exactly the split it wants to assert.
    # The shape Portfolio::Performance#drivers actually returns: the HASH from
    # Portfolio::Drivers#to_h, not the object. It caches its metrics, so the
    # object cannot survive the round trip -- which is also why `reconciles?`
    # is absent and the registry re-derives it from `unexplained`.
    def stub_drivers(value_open:, value_close:, external_net: 0, composition: 0,
                     income: 0, fees: 0, market: 0, revaluations: 0,
                     fx_effect: 0, unexplained: 0)
      {
        value_open: value_open, value_close: value_close,
        change: value_close - value_open, external_net: external_net,
        composition: composition, income: income, fees: fees, market: market,
        revaluations: revaluations, fx_effect: fx_effect, unexplained: unexplained
      }.transform_values { |value| BigDecimal(value.to_s) }
    end

    def two_points
      [ [ Date.new(2026, 3, 1), BigDecimal("100") ], [ Date.new(2026, 3, 2), BigDecimal("110") ] ]
    end

    def stub_index_performance
      perf = Portfolio::Performance.allocate
      perf.stubs(:index_series).returns(two_points)
      perf
    end

    # A fresh registry per call: comparison_accounts is memoised, so reusing one
    # would answer the second ordering from the first one's cache and the test
    # would pass against any tiebreak at all.
    def comparison_picks_for(accounts)
      statement = InvestmentStatement.new(@family, user: @user)
      statement.stubs(:historical_scope).returns(
        stub(accounts: accounts, account_ids: accounts.map(&:id), active_until_dates: {})
      )
      Portfolio::SectionRegistry.new(
        statement: statement, period: @period, as_of: Date.current, user: @user
      ).send(:comparison_accounts).map(&:id)
    end
end
