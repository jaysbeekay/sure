# How much of a contribution limit the deposits of one tax year have used, in
# the limit's currency.
#
# InvestmentStatement::Totals decides what a contribution is, with the limit's
# own accounts as its scope: a confirmed transfer between two of them is
# internal, and one from any other account, the family's own included, is a
# deposit. A withdrawal gives no room back, since that rule differs by account
# type.
#
# It reads every account on the limit whoever is asking, so a caller showing
# it to a user finds the limit through ContributionLimit.visible_to.
class ContributionLimit::Usage
  NEAR_LIMIT_RATIO = "0.9".to_d

  def initialize(limit, as_of:)
    @limit = limit
    @as_of = as_of
  end

  def contributed
    @contributed ||= totals.call[:contributions]
  end

  # Negative once the limit is exceeded.
  def remaining
    limit.amount - contributed
  end

  # Nil for a limit of zero, which has no ratio.
  def used_ratio
    contributed / limit.amount unless limit.amount.zero?
  end

  # Compared as amounts, so a limit of zero is near and exceeded once anything
  # is deposited, and neither before.
  def near_limit?
    contributed.positive? && contributed >= limit.amount * NEAR_LIMIT_RATIO
  end

  def exceeded?
    contributed > limit.amount
  end

  # Currencies of deposits left out of #contributed because no exchange rate
  # into the limit's currency is stored.
  def missing_currencies
    @missing_currencies ||= totals.unconverted_contribution_currencies
  end

  private
    attr_reader :limit, :as_of

    # Historical accounts: a deposit made this year before its account was
    # disabled still used the room.
    def totals
      @totals ||= InvestmentStatement::Totals.new(
        limit.family,
        account_ids: limit.accounts.historical.ids,
        date_range: limit.tax_year_range(as_of),
        currency: limit.currency
      )
    end
end
