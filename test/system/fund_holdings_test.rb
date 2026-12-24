require "application_system_test_case"

class FundHoldingsTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false,
                  preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user

    @account = accounts(:investment)
    @broad = hold_fund("VTOP", "Broad Market ETF", 6000,
                       [ [ "AAPL", "Apple", 7 ], [ "MSFT", "Microsoft", 6 ], [ "NVDA", "Nvidia", 5 ], [ "AMZN", "Amazon", 4 ] ])
    @tech = hold_fund("QTOP", "Tech 100 ETF", 4000,
                      [ [ "AAPL", "Apple", 9 ], [ "MSFT", "Microsoft", 8 ], [ "NVDA", "Nvidia", 8 ] ])
    hold_fund("OPAQ", "Opaque Income Fund", 1500, [])
  end

  test "a fund's drawer opens its stored holdings with the unlisted remainder" do
    holding = @account.holdings.find_by!(security: @broad)
    visit holding_path(holding)

    find("summary", text: /#{I18n.t("holdings.show.fund_holdings")}/i).click

    within "#holding-fund-constituents" do
      assert_selector "[data-constituent=AAPL]", text: "7.00%"
      assert_selector "[data-constituent=unlisted]", text: "78.00%"
    end
    page.save_screenshot(screenshot_path("fund-holdings-drawer.png"))
  end

  test "the portfolio's actual exposure puts a company held directly and through funds on one line" do
    visit portfolio_path

    section = find("section[data-section-key='exposure']")
    section.scroll_to(:top)
    within "#portfolio-exposure" do
      assert_selector "[data-exposure-row='#{securities(:aapl).id}']", text: I18n.t("portfolios.exposure.held.direct_funds")
      assert_selector "[data-exposure-row='unlisted:#{@broad.id}']"
      assert_selector "[data-exposure-row='unlisted:#{@tech.id}']"
      assert_text I18n.t("portfolios.exposure.opaque_funds", count: 1)
    end
    section.native.save_screenshot(screenshot_path("fund-holdings-exposure.png"))
  end

  private
    def screenshot_path(name)
      Rails.root.join("tmp/screenshots").tap(&:mkpath).join(name).to_s
    end

    def hold_fund(ticker, name, amount, constituents)
      fund = Security.create!(ticker: ticker, name: name, exchange_operating_mic: "XNAS", country_code: "US",
                              asset_sub_class: "etf", constituents_fetched_at: Time.zone.parse("2026-12-20 08:00"),
                              constituents_fetched_from: "eodhd")
      constituents.each { |t, n, w| fund.constituents.create!(ticker: t, name: n, exchange: "XNAS", weight: w) }
      @account.holdings.create!(security: fund, date: Date.current, qty: 10, price: amount / 10,
                                amount: amount, currency: "USD")
      fund
    end
end
