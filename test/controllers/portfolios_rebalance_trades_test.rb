require "test_helper"

class PortfoliosRebalanceTradesTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:empty) # USD
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @account = @user.family.accounts.create!(name: "Broker", balance: 0, currency: "USD", accountable: Investment.new, owner: @user)
    sign_in @user
    ensure_tailwind_build
  end

  # Equity 7,000 of 10,000 against 60%.
  test "the plan lists the shares to trade under the class amounts" do
    hold "VTI", "equity", qty: 70, price: 100
    hold "BND", "fixed_income", qty: 60, price: 50
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path

    assert_equal [ [ "VTI Fund VTI", "Sell 10", "$1,000.00" ], [ "BND Fund BND", "Buy 20", "$1,000.00" ] ], trade_rows
    assert_select "#portfolio-rebalance-notes li", count: 0
  end

  test "whole shares are the default, and parts of a share are offered" do
    hold "VTI", "equity", qty: 10, price: 40
    save_targets equity: 100

    get rebalance_plan_portfolio_path(cash: "100", strategy: "cash_flow")
    assert_equal [ [ "VTI Fund VTI", "Buy 2", "$80.00" ] ], trade_rows
    assert_equal [ note(:left_as_cash, amount: "$20.00") ], notes
    assert_select "input[type=checkbox][name=whole_shares][checked]"

    get rebalance_plan_portfolio_path(cash: "100", strategy: "cash_flow", whole_shares: "0")
    assert_equal [ [ "VTI Fund VTI", "Buy 2.5", "$100.00" ] ], trade_rows
    assert_empty notes
    assert_select "input[type=checkbox][name=whole_shares]:not([checked])"
  end

  test "what cannot be traded is named with the reason" do
    hold "BRK", "equity", qty: 1, price: 5_000
    hold "VTI", "equity", qty: 10, price: 100
    save_targets equity: 80, fixed_income: 20

    get rebalance_plan_portfolio_path

    # 1,200 to sell: 1,000 from BRK, 200 from VTI.
    assert_equal [ [ "VTI Fund VTI", "Sell 2", "$200.00" ] ], trade_rows
    assert_equal [ note(:too_small, name: "BRK", amount: "$1,000.00"), note(:nothing_held, name: "Fixed income", amount: "$200.00"),
                   note(:left_as_cash, amount: "$200.00") ], notes
  end

  test "a trade under the smallest one asked for is left out" do
    hold "VTI", "equity", qty: 70, price: 100
    hold "BND", "fixed_income", qty: 30, price: 100
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path(minimum: "1000")
    assert_equal 2, trade_rows.size
    assert_select "input[name=minimum][value='1000.00']"

    get rebalance_plan_portfolio_path(minimum: "1000.01")
    assert_empty trade_rows
    assert_select "#portfolio-rebalance-trades", text: /#{Regexp.escape(I18n.t("portfolios.rebalance_plan.trades.all_too_small"))}/
  end

  test "a plan that only keeps cash, or buys a class nothing is held in, does not blame the size" do
    hold "VTI", "equity", qty: 60, price: 100
    save_targets equity: 60, liquidity: 40
    get rebalance_plan_portfolio_path(cash: "100", strategy: "cash_flow")
    assert_includes css_select("#portfolio-rebalance-trades").text, I18n.t("portfolios.rebalance_plan.trades.none")

    save_targets fixed_income: 100
    get rebalance_plan_portfolio_path(cash: "100", strategy: "cash_flow")
    assert_includes css_select("#portfolio-rebalance-trades").text, I18n.t("portfolios.rebalance_plan.trades.none")
    assert_equal note(:nothing_held, name: "Fixed income", amount: "$100.00"), notes.first
  end

  # 50 of equity is under one share, but most of the money had nothing to buy.
  test "a class nothing is held in is not blamed on the size beside a trade that is too small" do
    hold "VTI", "equity", qty: 9, price: 100
    save_targets equity: 50, fixed_income: 50

    get rebalance_plan_portfolio_path(cash: "1000", strategy: "cash_flow")

    assert_equal [ note(:too_small, name: "VTI", amount: "$50.00"), note(:nothing_held, name: "Fixed income", amount: "$950.00") ].sort, notes.first(2).sort
    assert_includes css_select("#portfolio-rebalance-trades").text, note(:none)
  end

  test "a smallest trade that is not an amount is refused, and the plan still shows" do
    hold "VTI", "equity", qty: 70, price: 100
    hold "BND", "fixed_income", qty: 30, price: 100
    save_targets equity: 60, fixed_income: 40

    [ "abc", "-1", "1e40000000", [ "1" ] ].each do |minimum|
      get rebalance_plan_portfolio_path(minimum: minimum)

      assert_response :unprocessable_entity
      assert_select "[role=alert]", text: /Smallest trade/, count: 1
      assert_select "#portfolio-rebalance-rows tbody tr", count: 2
      assert_select "#portfolio-rebalance-trades", count: 0
      assert_select "input[name=minimum]:not([value])"
    end
  end

  test "a refused amount of cash is named once" do
    hold "VTI", "equity", qty: 70, price: 100
    save_targets equity: 100

    get rebalance_plan_portfolio_path(cash: "-1")

    assert_equal "Error: New cash must be greater than or equal to 0", css_select("[role=alert]").sole.text.squish
    assert_select "#portfolio-rebalance-trades", count: 0
  end

  test "the CSV has the trades the page shows, with the same choices" do
    hold "VTI", "equity", qty: 10, price: 40
    hold "=EVIL()", "equity", qty: 10, price: 40
    save_targets equity: 100
    choices = { cash: "100", strategy: "cash_flow", whole_shares: "0", minimum: "10" }

    get rebalance_plan_portfolio_path(**choices)
    link = css_select("a[href*='rebalance_plan.csv']").sole["href"]
    assert_equal choices.stringify_keys, Rack::Utils.parse_query(URI(link).query)

    get link
    assert_response :success
    assert_equal "text/csv", response.media_type
    assert_match(/attachment; filename="rebalance_trades_\d{8}\.csv"/, response.headers["Content-Disposition"])
    rows = CSV.parse(response.body)
    assert_equal %w[Action Security Name Shares Price Amount Currency], rows.first
    assert_equal [ [ "Buy", "'=EVIL()", "Fund =EVIL()", "1.25", "40.0", "50.0", "USD" ], [ "Buy", "VTI", "Fund VTI", "1.25", "40.0", "50.0", "USD" ] ], rows.drop(1).sort
  end

  test "there is no CSV of a plan that is not valid" do
    hold "VTI", "equity", qty: 10, price: 40
    save_targets equity: 100

    [ { cash: "abc" }, { minimum: "abc" } ].each do |bad|
      get rebalance_plan_portfolio_path(format: :csv, **bad)

      assert_response :unprocessable_entity
      assert_empty response.body
    end
  end

  test "the CSV is behind preview features too" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get rebalance_plan_portfolio_path(format: :csv)

    assert_redirected_to root_path
  end

  private
    def save_targets(**weights)
      assert Portfolio::AllocationTargets.new(weights: weights).save_for(@user)
    end

    # Each trade's [ security, action and shares, amount ].
    def trade_rows
      css_select("#portfolio-rebalance-trades-table tbody tr").map { |row| row.css("th, td").map { |cell| cell.text.squish } }
    end

    def notes
      css_select("#portfolio-rebalance-notes li").map { |item| item.text.squish }
    end

    def note(key, **options)
      I18n.t("portfolios.rebalance_plan.trades.#{key}", **options)
    end

    def hold(ticker, asset_class, qty:, price:)
      security = Security.create!(ticker: ticker, name: "Fund #{ticker}", exchange_operating_mic: "XNAS", offline: true, asset_class: asset_class)
      @account.holdings.create!(security: security, date: Date.current, qty: qty, price: price, amount: qty * price, currency: "USD")
      @account.update!(balance: @account.balance + qty * price)
    end
end
