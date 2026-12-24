# frozen_string_literal: true

class Assistant::Function::GetPortfolioPerformance < Assistant::Function
  include Assistant::Function::PortfolioSupport

  class << self
    def name
      "get_portfolio_performance"
    end

    def description
      <<~INSTRUCTIONS
        Returns how the user's investment and crypto accounts performed over a period,
        as the portfolio page shows it: time-weighted return (the investments' own
        performance, with deposits and withdrawals removed), money-weighted return,
        volatility, maximum drawdown, and what drove the change in value
        (contributions, income, fees, market movement, revaluations and currency
        effects).

        The money-weighted return, in the portfolio page's words: #{I18n.t("portfolios.performance.mwr_hint", locale: :en)}

        sharpe and sortino are risk-adjusted ratios, plain numbers rather than
        percentages: the return above the family's risk_free_rate per unit of
        volatility (sortino counts only falls below that rate).
        Days with nothing held are left out of both, though volatility counts
        them as zero returns. They are annualised from 365 days held and
        stated over the days held below that.
        risk_free_rate_set is false when the family has set no risk-free rate;
        both are then null, and the user can set one in Preferences.
        risk_adjusted_withheld_because says why both are null when a rate is
        set but an account in scope is valued by valuations.

        money_weighted_ambiguous is true when the deposits and withdrawals may fit
        more than one rate, so the money-weighted figures may be one of several
        that solve the same flows. Report the figure, and say it may not be the
        only one. It is false whenever the money-weighted return is null.

        A figure is null when it is withheld, never when it is zero:
        - annualised returns need at least a year of history;
        - rate_missing means a currency had no exchange rate in the period, so no
          return is reported rather than one converted at a guessed rate;
        - return_scopes lists each account with history in the period, the return
          methods its records support, and withheld_because when one is not. One
          account that cannot support the money-weighted method withholds that
          figure for the whole portfolio; the time-weighted figures are withheld
          only when no account holds a balance on two days of the period.
        Say why a figure is missing instead of treating it as 0.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: [], properties: period_properties)
  end

  def call(params = {})
    period = resolve_period(params)
    return period if period.is_a?(Hash)

    performance = investment_statement.performance(period: period)

    return unavailable(period) unless performance.any? && history_in?(period)

    {
      period: period_summary(period),
      currency: family.currency,
      available: true,
      rate_missing: performance.rate_missing?,
      time_weighted_return: percent(performance.time_weighted_return),
      annualized_time_weighted_return: percent(performance.annualized_time_weighted_return),
      money_weighted_return: percent(performance.money_weighted_return),
      annualized_money_weighted_return: percent(performance.annualized_money_weighted_return),
      money_weighted_ambiguous: performance.money_weighted_return_ambiguous?,
      volatility: percent(performance.volatility),
      max_drawdown: percent(performance.max_drawdown),
      risk_free_rate_set: !performance.risk_free_rate.nil?,
      risk_free_rate: percent(performance.risk_free_rate),
      sharpe: performance.sharpe&.round(4)&.to_f,
      sortino: performance.sortino&.round(4)&.to_f,
      risk_adjusted_withheld_because: risk_adjusted_withheld_because(performance),
      suppressed_days: Array(performance.suppressed_dates).size,
      return_scopes: return_scope_rows(period),
      drivers: drivers(performance.drivers)
    }
  end

  private
    # What each account's records support (contract rows R15 and R16), so a
    # withheld return comes with its reason. Only accounts with balance rows in
    # the period: one with none neither contributes nor withholds, which is how
    # Portfolio::Performance treats it.
    def return_scope_rows(period)
      return_scopes(period).values
        .select { |scope| scope.balance_days.positive? }
        .sort_by { |scope| scope.account.name.to_s }
        .map do |scope|
          {
            account_id: scope.account.id,
            account: scope.account.name,
            tracking: scope.kind.to_s,
            time_weighted_return: scope.supports_time_weighted_return?,
            money_weighted_return: scope.supports_money_weighted_return?,
            withheld_because: withheld_because(scope)
          }
        end
    end

    def withheld_because(scope)
      if scope.insufficient?
        "Fewer than two days of balance history in the period, so the account has no return of its own; " \
          "it withholds the portfolio's money-weighted figure. The portfolio's time-weighted figure still counts it from the day it appears."
      elsif scope.valuation_tracked?
        "Valued by valuations, with no record of money paid in or out, so its time-weighted figure " \
          "is a value return and it has no money-weighted return; it withholds the portfolio's money-weighted figure."
      end
    end

    def risk_adjusted_withheld_because(performance)
      return nil if performance.risk_free_rate.nil? || !performance.valuation_tracked_in_scope?

      "An account is valued by valuations, with no record of money paid in or out, so the daily " \
        "returns include that money and do not measure return for risk."
    end

    def drivers(values)
      return nil if values.blank?

      # Every driver is an amount except suppressed_days, a count of days left
      # out of the series, which is passed through as a number.
      values = values.to_h
      values.except(:suppressed_days).transform_values { |amount| money(amount) }
        .merge(values.slice(:suppressed_days))
    end
end
